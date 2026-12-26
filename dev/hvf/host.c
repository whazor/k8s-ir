#include <Hypervisor/Hypervisor.h>
#include <assert.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <pthread.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/mach_vm.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>
#ifdef NDEBUG
#error "This experimental monitor requires assertions."
#endif
#define C(op)                                                                                                \
    do {                                                                                                     \
        unsigned int error = (op);                                                                           \
        if (error) {                                                                                         \
            fprintf(stderr, "%s: %x\n", #op, error);                                                         \
            exit(1);                                                                                         \
        }                                                                                                    \
    } while (0)
typedef uint64_t U;
#define BASE 0x40000000
#define SIZE (5ULL << 30)
static _Thread_local hv_vcpu_t cpu;
static _Thread_local hv_vcpu_exit_t *reason;
#define MAX_CPUS 4
static unsigned online_limit = 1;
static U timer_offset;
static pthread_mutex_t devices = PTHREAD_MUTEX_INITIALIZER;
static struct secondary {
    unsigned id;
    pthread_t thread;
    dispatch_semaphore_t created, power;
    U entry, context;
} secondaries[MAX_CPUS];
static U reg(hv_reg_t r) {
    U x;
    C(hv_vcpu_get_reg(cpu, r, &x));
    return x;
}
static double now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }
static void load(char *name, void *mem, size_t max) {
    FILE *f = fopen(name, "rb");
    assert(f);
    size_t n = fread(mem, 1, max, f);
    assert(n && feof(f));
    fclose(f);
}
#define R(name) HV_SYS_REG_##name
static hv_sys_reg_t sysregs[] = {
    R(MPIDR_EL1),     R(CPACR_EL1),     R(TTBR0_EL1),     R(TTBR1_EL1),     R(TCR_EL1),
    R(APIAKEYLO_EL1), R(APIAKEYHI_EL1), R(APIBKEYLO_EL1), R(APIBKEYHI_EL1), R(APDAKEYLO_EL1),
    R(APDAKEYHI_EL1), R(APDBKEYLO_EL1), R(APDBKEYHI_EL1), R(APGAKEYLO_EL1), R(APGAKEYHI_EL1),
    R(SPSR_EL1),      R(ELR_EL1),       R(SP_EL0),        R(SP_EL1),        R(ESR_EL1),
    R(FAR_EL1),       R(PAR_EL1),       R(MAIR_EL1),      R(VBAR_EL1),      R(CONTEXTIDR_EL1),
    R(TPIDR_EL1),     R(TPIDR_EL0),     R(TPIDRRO_EL0),   R(CNTKCTL_EL1),   R(CNTV_CVAL_EL0),
    R(CNTV_CTL_EL0),  R(MDSCR_EL1),     R(SCTLR_EL1)};
#define ICC(name) HV_GIC_ICC_REG_##name##_EL1
static hv_gic_icc_reg_t icc[] = {ICC(PMR), ICC(BPR0), ICC(BPR1), ICC(CTLR), ICC(IGRPEN0), ICC(IGRPEN1)};
#define N(a) (sizeof(a) / sizeof((a)[0]))
static char *ram, *disk;
static U disk_size;
struct vdisk {
    uint32_t featuresel, queue, status, ready, irq, num, read_ops, write_ops;
    U desc, avail, used;
    uint16_t last;
};
struct descriptor {
    U addr;
    uint32_t len;
    uint16_t flags, next;
};
static void *gpa(U addr, U len) {
    assert(addr >= BASE && addr < BASE + SIZE && len <= BASE + SIZE - addr);
    return ram + addr - BASE;
}
// A single synchronous virtio queue keeps the checkpoint free of pending host I/O.
static void notify(struct vdisk *b) {
    assert(b->ready && b->num > 0 && b->num <= 128);
    struct descriptor *desc = gpa(b->desc, b->num * 16);
    uint16_t *avail = gpa(b->avail, 6 + b->num * 2);
    uint16_t *used = gpa(b->used, 6 + b->num * 8);
    while (b->last != avail[1]) {
        uint16_t head = avail[2 + b->last % b->num];
        assert(head < b->num);
        struct descriptor d = desc[head];
        assert(d.len >= 16 && d.flags == 1);
        struct header {
            uint32_t op, res;
            U sector;
        };
        struct header request = *(struct header *)gpa(d.addr, 16);
        U offset = request.sector * 512;
        uint32_t n = 1;
        int links = 0;
        while (1) {
            assert(++links <= 128 && d.next < b->num);
            d = desc[d.next];
            if (!(d.flags & 1))
                break;
            void *data = gpa(d.addr, d.len);
            assert(request.sector <= disk_size / 512 && offset <= disk_size && d.len <= disk_size - offset);
            if (request.op == 0) {
                assert(d.flags == 3);
                memcpy(data, disk + offset, d.len);
                n += d.len;
                b->read_ops++;
            } else if (request.op == 1) {
                assert(d.flags == 1);
                memcpy(disk + offset, data, d.len);
                b->write_ops++;
            } else if (request.op == 8) {
                assert(d.flags == 3);
                memset(data, 0, d.len);
                n += d.len;
            } else {
                fprintf(stderr, "unsupported disk op %u\n", request.op);
                exit(1);
            }
            offset += d.len;
        }
        assert(d.len == 1 && d.flags == 2);
        *(unsigned char *)gpa(d.addr, 1) = 0;
        uint32_t *slot = (void *)&used[2 + (b->last % b->num) * 4];
        slot[0] = head;
        slot[1] = n;
        __sync_synchronize();
        used[1] = ++b->last;
    }
    b->irq = 1;
    C(hv_gic_set_spi(34, true));
}
static uint32_t block(struct vdisk *b, unsigned off, int wr, uint32_t x) {
    if (wr) {
        switch (off) {
        case 0x14:
            b->featuresel = x;
            break;
        case 0x30:
            b->queue = x;
            break;
        case 0x38:
            b->num = x;
            break;
        case 0x44:
            b->ready = x;
            break;
        case 0x50:
            assert(x == 0);
            notify(b);
            break;
        case 0x64:
            b->irq &= ~x;
            C(hv_gic_set_spi(34, b->irq != 0));
            break;
        case 0x70:
            if (!x)
                memset(b, 0, sizeof *b);
            b->status = x;
            break;
        case 0x80:
            b->desc = x;
            break;
        case 0x84:
            b->desc |= (U)x << 32;
            break;
        case 0x90:
            b->avail = x;
            break;
        case 0x94:
            b->avail |= (U)x << 32;
            break;
        case 0xa0:
            b->used = x;
            break;
        case 0xa4:
            b->used |= (U)x << 32;
            break;
        }
        return 0;
    }
    switch (off) {
    case 0:
        return 0x74726976;
    case 4:
        return 2;
    case 8:
        return 2;
    case 12:
        return 0x1234;
    case 0x10:
        return b->featuresel == 1 ? 1 : 0;
    case 0x34:
        return b->queue == 0 ? 128 : 0;
    case 0x44:
        return b->ready;
    case 0x60:
        return b->irq;
    case 0x70:
        return b->status;
    case 0x100:
        return disk_size / 512;
    default:
        return 0;
    }
}
static struct {
    struct vdisk disk;
    U regs[HV_REG_CPSR + 1], sys[N(sysregs)], icc[N(icc)], clock;
    hv_simd_fp_uchar16_t q[32];
    size_t giclen;
    uint32_t uart[1024];
} state;
// Only CPU 0 has run when we take the checkpoint.
static void checkpoint(int save) {
    FILE *f = fopen("state", save ? "wb" : "rb");
    assert(f);
    if (save) {
        state.clock = mach_absolute_time();
        hv_gic_state_t g = hv_gic_state_create();
        assert(g);
        C(hv_gic_state_get_size(g, &state.giclen));
        void *buf = malloc(state.giclen);
        C(hv_gic_state_get_data(g, buf));
        for (int i = 0; i < N(state.regs); i++)
            state.regs[i] = reg(i);
        for (int i = 0; i < N(sysregs); i++)
            C(hv_vcpu_get_sys_reg(cpu, sysregs[i], &state.sys[i]));
        for (int i = 0; i < N(icc); i++)
            C(hv_gic_get_icc_reg(cpu, icc[i], &state.icc[i]));
        for (int i = 0; i < 32; i++)
            C(hv_vcpu_get_simd_fp_reg(cpu, i, &state.q[i]));
        assert(fwrite(&state, sizeof state, 1, f) == 1 && fwrite(buf, state.giclen, 1, f) == 1);
        free(buf);
        os_release(g);
    } else {
        assert(fread(&state, sizeof state, 1, f) == 1);
        void *buf = malloc(state.giclen);
        assert(fread(buf, state.giclen, 1, f) == 1);
        for (int i = 0; i < N(state.regs); i++)
            C(hv_vcpu_set_reg(cpu, i, state.regs[i]));
        for (int i = 0; i < N(sysregs); i++)
            C(hv_vcpu_set_sys_reg(cpu, sysregs[i], state.sys[i]));
        for (int i = 0; i < 32; i++)
            C(hv_vcpu_set_simd_fp_reg(cpu, i, state.q[i]));
        C(hv_gic_set_state(buf, state.giclen));
        free(buf);
        for (int i = 0; i < N(icc); i++)
            C(hv_gic_set_icc_reg(cpu, icc[i], state.icc[i]));
        timer_offset = mach_absolute_time() - state.clock;
        C(hv_vcpu_set_vtimer_offset(cpu, timer_offset));
    }
    fclose(f);
}
static U serial(unsigned off, int wr, U data) {
    static unsigned char id[] = {0x11, 0x10, 0x14, 0, 0x0d, 0xf0, 5, 0xb1};
    if (wr) {
        if (!off)
            fputc(data & 255, stderr);
        else
            state.uart[off / 4] = data;
        return 0;
    }
    if (off >= 0xfe0)
        return id[(off - 0xfe0) / 4];
    if (off == 0x18)
        return 0x90;
    if (off == 0x40 || off == 0x3c)
        return 0;
    return state.uart[off / 4];
}
// Expose one local TCP listener to a restored VM. Only the host accepts
// connections. Each command names a slot and a length. Zero means EOF.
#define CLIENTS 128
#define CHUNK 16384
#define CONNECT 65535
static char *window;
static struct pollfd sockets[CLIENTS + 1];
static unsigned next_slot;
static unsigned receive(void) {
    int ready = poll(sockets, CLIENTS + 1, 0);
    if (ready <= 0)
        return 0;
    for (int n = 0; n < CLIENTS; n++) {
        int id = 1 + next_slot++ % CLIENTS;
        struct pollfd *s = &sockets[id];
        if (s->fd < 0 && (sockets[0].revents & POLLIN)) {
            s->fd = accept(sockets[0].fd, NULL, NULL);
            if (s->fd < 0)
                continue;
            int one = 1;
            C(setsockopt(s->fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one));
            return (id << 16) | CONNECT;
        }
        if (s->fd >= 0 && s->revents) {
            ssize_t len = recv(s->fd, window, CHUNK, MSG_DONTWAIT);
            if (len < 0 && (errno == EAGAIN || errno == EINTR))
                continue;
            if (len <= 0) {
                close(s->fd);
                s->fd = -1;
                len = 0;
            }
            return (id << 16) | len;
        }
    }
    return 0;
}
static unsigned transmit(unsigned packet) {
    unsigned id = packet >> 16, len = packet & 65535;
    assert(id && id <= CLIENTS && len <= CHUNK);
    struct pollfd *s = &sockets[id];
    if (s->fd < 0)
        return len;
    if (len) {
        ssize_t n = send(s->fd, window, len, MSG_DONTWAIT);
        if (n >= 0)
            return n;
        if (errno == EAGAIN || errno == EINTR)
            return 0;
        // Let receive() deliver EOF before this slot is available for reuse.
        shutdown(s->fd, SHUT_RDWR);
        return len;
    }
    close(s->fd);
    s->fd = -1;
    return len;
}
static int run_cpu(void);
static void create_cpu(unsigned id) {
    C(hv_vcpu_create(&cpu, &reason, NULL));
    C(hv_vcpu_set_sys_reg(cpu, R(MPIDR_EL1), 0x80000000 | id));
}

// Hypervisor.framework fixes the interrupt topology at first run. Park each
// secondary on its owning thread until Linux calls PSCI CPU_ON after restore.
static void *secondary_main(void *arg) {
    struct secondary *s = arg;
    create_cpu(s->id);
    dispatch_semaphore_signal(s->created);
    dispatch_semaphore_wait(s->power, DISPATCH_TIME_FOREVER);
    if (s->entry) {
        C(hv_vcpu_set_vtimer_offset(cpu, timer_offset));
        C(hv_vcpu_set_reg(cpu, HV_REG_PC, s->entry));
        C(hv_vcpu_set_reg(cpu, HV_REG_CPSR, 0x3c5));
        C(hv_vcpu_set_reg(cpu, HV_REG_X0, s->context));
        exit(run_cpu());
    }
    C(hv_vcpu_destroy(cpu));
    return NULL;
}

static U power_on(U target, U entry, U context) {
    if (target >= online_limit || !entry)
        return -2; // PSCI_INVALID_PARAMS
    C(pthread_mutex_lock(&devices));
    struct secondary *s = &secondaries[target];
    U result = -4; // PSCI_ALREADY_ON
    if (target && !s->entry) {
        s->entry = entry;
        s->context = context;
        dispatch_semaphore_signal(s->power);
        result = 0;
    }
    C(pthread_mutex_unlock(&devices));
    return result;
}

static int pack, seed, live;
static double start;
static unsigned sent;
int main(int argc, char **argv) {
    struct rlimit core = {0, 0};
    setrlimit(RLIMIT_CORE, &core);
    setbuf(stdout, NULL);
    signal(SIGPIPE, SIG_IGN);
    assert(argc >= 2);
    pack = !strcmp(argv[1], "pack");
    seed = !strcmp(argv[1], "seed");
    int restore = !strcmp(argv[1], "restore");
    assert((restore && (argc == 3 || argc == 4)) || ((pack || seed) && argc == 2));
    if (argc == 4) {
        online_limit = atoi(argv[3]);
        assert(online_limit >= 1 && online_limit <= MAX_CPUS);
    }
    start = now();
    if (restore) {
        for (int i = 0; i <= CLIENTS; i++)
            sockets[i] = (struct pollfd){.fd = -1, .events = POLLIN};
        sockets[0].fd = atoi(argv[2]);
    }
    int fd = pack ? -1 : open("ram", seed ? O_CREAT | O_RDWR | O_EXCL : O_RDONLY, 0600);
    assert(pack || fd >= 0);
    if (seed)
        assert(!ftruncate(fd, SIZE));
    char *mem = mmap(NULL, SIZE, PROT_READ | PROT_WRITE,
                     pack   ? (MAP_ANON | MAP_PRIVATE)
                     : seed ? MAP_SHARED
                            : MAP_PRIVATE,
                     fd, 0);
    assert(mem != MAP_FAILED);
    if (!pack)
        close(fd);
    ram = mem;
    int blockfd = open(pack ? "base" : "disk", restore ? O_RDONLY : O_RDWR);
    assert(blockfd >= 0);
    off_t capacity = lseek(blockfd, 0, SEEK_END);
    assert(capacity > 0 && capacity % 512 == 0);
    disk_size = capacity;
    disk = mmap(NULL, disk_size, PROT_READ | PROT_WRITE, restore ? MAP_PRIVATE : MAP_SHARED, blockfd, 0);
    assert(disk != MAP_FAILED);
    close(blockfd);
    if (!restore) {
        load("Image", mem + 0x200000, 0x8000000);
        load("dtb", mem + 0x80000, 0x100000);
        load("initrd", mem + 0xc000000, 0x2000000);
    }
    window = mmap(NULL, CHUNK, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    assert(window != MAP_FAILED);
    C(hv_vm_create(NULL));
    C(hv_vm_map(window, 0x20000000, CHUNK, HV_MEMORY_READ | HV_MEMORY_WRITE));
    hv_gic_config_t cfg = hv_gic_config_create();
    C(hv_gic_config_set_distributor_base(cfg, 0x08000000));
    C(hv_gic_config_set_redistributor_base(cfg, 0x0a000000));
    C(hv_gic_create(cfg));
    os_release(cfg);
    C(hv_vm_map(mem, BASE, SIZE, HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC));
    create_cpu(0);
    for (unsigned i = 1; i < MAX_CPUS; i++) {
        struct secondary *s = &secondaries[i];
        s->id = i;
        s->created = dispatch_semaphore_create(0);
        s->power = dispatch_semaphore_create(0);
        C(pthread_create(&s->thread, NULL, secondary_main, s));
        dispatch_semaphore_wait(s->created, DISPATCH_TIME_FOREVER);
    }
    if (!restore) {
        C(hv_vcpu_set_reg(cpu, HV_REG_PC, BASE + 0x200000));
        C(hv_vcpu_set_reg(cpu, HV_REG_CPSR, 0x3c5));
        C(hv_vcpu_set_reg(cpu, HV_REG_X0, BASE + 0x80000));
        for (int i = 1; i <= 3; i++)
            C(hv_vcpu_set_reg(cpu, i, 0));
    } else
        checkpoint(0);
    int code = run_cpu();
    if (restore)
        return code;
    for (unsigned i = 1; i < MAX_CPUS; i++) {
        struct secondary *s = &secondaries[i];
        dispatch_semaphore_signal(s->power);
        C(pthread_join(s->thread, NULL));
        dispatch_release(s->created);
        dispatch_release(s->power);
    }
    C(hv_vcpu_destroy(cpu));
    C(hv_vm_destroy());
    return code;
}

static int run_cpu(void) {
    for (;;) {
        C(hv_vcpu_run(cpu));
        U esr = reason->exception.syndrome, addr = reason->exception.physical_address, ec = esr >> 26;
        if (reason->reason != HV_EXIT_REASON_EXCEPTION) {
            fprintf(stderr, "exit reason %d\n", reason->reason);
            return 1;
        }
        if (ec == 0x16) {
            unsigned call = reg(0);
            U ret = -1;
            if (call == 0x84000000)
                ret = 0x10000;
            if (call == 0x80000000)
                ret = 0x10000;
            if (call == 0xc4000003)
                ret = power_on(reg(1), reg(2), reg(3));
            if (call == 0x84000008 || call == 0x84000009) {
                fprintf(stderr, "Linux shutdown\n");
                return 2;
            }
            C(hv_vcpu_set_reg(cpu, 0, ret));
            continue;
        }
        if (ec == 0x18) {
            unsigned op0 = (esr >> 20) & 3, op1 = (esr >> 14) & 7, crn = (esr >> 10) & 15,
                     crm = (esr >> 1) & 15, op2 = (esr >> 17) & 7, rt = (esr >> 5) & 31;
            if (op0 == 2 && !op1 && crn == 1 && op2 == 4 && crm <= 4) {
                if ((esr & 1) && rt != 31)
                    C(hv_vcpu_set_reg(cpu, rt, 0));
                C(hv_vcpu_set_reg(cpu, HV_REG_PC, reg(HV_REG_PC) + 4));
                continue;
            }
            fprintf(stderr, "sysreg %d %d %d %d %d read %d\n", op0, op1, crn, crm, op2, (int)(esr & 1));
        }
        if (ec == 1) {
            C(hv_vcpu_set_reg(cpu, HV_REG_PC, reg(HV_REG_PC) + 4));
            usleep(50);
            continue;
        }
        if (ec != 0x24 || !(esr & (1 << 24))) {
            fprintf(stderr, "unknown esr %llx addr %llx pc %llx\n", esr, addr, reg(HV_REG_PC));
            return 1;
        }
        int rt = (esr >> 16) & 31, wr = (esr >> 6) & 1;
        U data = rt == 31 ? 0 : reg(rt);
        // CPU threads share one block queue and the guest relay.
        C(pthread_mutex_lock(&devices));
        if (addr >= 0x9000000 && addr < 0x9001000)
            data = serial(addr & 4095, wr, data);
        else if (addr >= 0xb000000 && addr < 0xb001000)
            data = block(&state.disk, addr & 4095, wr, data);
        else if (addr == 0x10000000 && !wr && !live) {
            if (pack || seed) {
                if (seed)
                    checkpoint(1);
                printf("checkpoint %s %.3f ms\n", pack ? "pack" : "seed", now() - start);
                C(pthread_mutex_unlock(&devices));
                break;
            }
            arc4random_buf(window, 64);
            live = 1;
            data = 1;
        } else if (addr == 0x10000004 && live) {
            if (wr)
                sent = transmit((uint32_t)data);
            else
                data = receive();
        } else if (addr == 0x10000008 && live && !wr)
            data = sent;
        else if (addr == 0x1000000c && !wr)
            data = time(NULL);
        else if (addr == 0x10000014 && !wr && live)
            data = online_limit;
        else if (addr == 0x10000010 && wr && live)
            printf("branch ready %.3f ms\n", now() - start);
        else {
            fprintf(stderr, "unknown mmio %llx pc %llx\n", addr, reg(HV_REG_PC));
            C(pthread_mutex_unlock(&devices));
            return 1;
        }
        C(pthread_mutex_unlock(&devices));
        if (!wr && rt != 31)
            C(hv_vcpu_set_reg(cpu, rt, data));
        C(hv_vcpu_set_reg(cpu, HV_REG_PC, reg(HV_REG_PC) + 4));
    }
    return 0;
}
