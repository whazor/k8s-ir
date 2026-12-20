declare i1 @policy_attach(ptr, i32)
declare i1 @policy_identity(i32)
@mode = private constant [15 x i8] c"K8S_IR_NETWORK\00"
@isolated = private constant [9 x i8] c"isolated\00"
@rootless = private constant [9 x i8] c"rootless\00"
@ebpf = private constant [5 x i8] c"ebpf\00"
@cg = private constant [14 x i8] c"K8S_IR_CGROUP\00"
@procs = private constant [13 x i8] c"cgroup.procs\00"
@events = private constant [14 x i8] c"cgroup.events\00"
@vacant = private constant [13 x i8] c"populated 0\0A\00"
@map = private constant [9 x i8] c"services\00"
@prog = private constant [9 x i8] c"connect4\00"
@batch = private constant [7 x i8] c"-batch\00"
@dash = private constant [2 x i8] c"-\00"
@config = private constant [13 x i8] c"network.json\00"
@bundle_env = private constant [14 x i8] c"K8S_IR_BUNDLE\00"
@netns = private constant [18 x i8] c"/proc/self/ns/net\00"
@first_port = private constant [46 x i8] c"/proc/sys/net/ipv4/ip_unprivileged_port_start\00"
@uid = private constant [19 x i8] c"/proc/self/uid_map\00"
@gid = private constant [19 x i8] c"/proc/self/gid_map\00"
@groups = private constant [21 x i8] c"/proc/self/setgroups\00"
@deny = private constant [5 x i8] c"deny\00"
@mapping = private constant [8 x i8] c"0 %d 1\0A\00"
@join = private constant [2 x i8] c"0\00"
; Keep neighbor entries valid when a Pod IP is reused and when a bridge
; peer is removed. The final byte is the allocated Pod address slot.
@bridge = private constant [216 x i8] c"link set lo up\0Alink add ir0 address 02:00:0a:2a:00:01 type bridge\0Aaddr add 10.42.0.1/24 dev ir0\0Alink set ir0 up\0Aroute add local 10.43.0.0/16 dev lo\0Aaddr add fd42::1/64 dev ir0 nodad\0Aroute add local fd43::/64 dev lo\0A\00"
@pod = private constant [265 x i8] c"link set lo up\0Alink add eth0 address 02:00:0a:2a:00:%3$02x type veth peer name ir%1$d netns %2$d\0Aaddr add 10.42.0.%3$d/24 dev eth0\0Alink set eth0 up\0Aroute add 10.43.0.0/16 via 10.42.0.1\0Aaddr add fd42::%3$x/64 dev eth0 nodad\0Aroute add fd43::/64 via fd42::1 dev eth0\0A\00"
@peer = private constant [29 x i8] c"link set ir%d master ir0 up\0A\00"
@errmsg = private constant [44 x i8] c"network setup failed for K8S_IR_NETWORK=%s\0A\00"

@ip = external constant i8
@connect4_elf = external constant i8
@connect4_len = external constant i64
@network_mode = global i32 0
@catalog = external global i1
declare i1 @catalog_writable()
@catalog_error = private constant [150 x i8] c"K8S_IR_IMAGES is not writable in the runtime namespace. Prepare the catalog and run the server as the same user. Check parent directory permissions.\0A\00"
@mode_error = private constant [56 x i8] c"K8S_IR_IMAGES requires K8S_IR_NETWORK=rootless or ebpf\0A\00"

@service_fd = global i32 -1
@cgroup = internal global i32 -1
@cluster_pid = internal global i32 0
@ip_args = private constant [4 x ptr] [ptr @ip, ptr @batch, ptr @dash, ptr null]

; No shell or input from the API. Only slot IDs and kernel PIDs are formatted.
define internal i1 @batch_ip(ptr %fmt, i32 %a, i32 %b, i32 %c) {
  %pipe = alloca [2 x i32]
  %status = alloca i32
  %buf = alloca [512 x i8]
  %flags = call i32 @c_O_CLOEXEC()
  %rc = call i32 @c_pipe2(ptr %pipe, i32 %flags)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %spawn, label %fail
spawn:
  %end = getelementptr i32, ptr %pipe, i32 1
  %rd = load i32, ptr %pipe
  %wr = load i32, ptr %end
  %pid = call i32 @c_fork()
  %child = icmp eq i32 %pid, 0
  br i1 %child, label %exec, label %send
exec:
  call i32 @c_dup2(i32 %rd, i32 0)
  call i32 @c_execv(ptr @ip, ptr @ip_args)
  call void @c__exit(i32 127)
  unreachable
send:
  call i32 @c_close(i32 %rd)
  %len = call i32 @c_snprintf(ptr %buf, i64 512, ptr %fmt, i32 %a, i32 %b, i32 %c)
  %n = zext i32 %len to i64
  %written = call i64 @c_write(i32 %wr, ptr %buf, i64 %n)
  call i32 @c_close(i32 %wr)
  %valid = icmp sgt i32 %pid, 0
  br i1 %valid, label %wait, label %fail
wait:
  %result = call i32 @c_waitpid(i32 %pid, ptr %status, i32 0)
  %done = icmp eq i32 %result, %pid
  br i1 %done, label %exit, label %fail
exit:
  %code = load i32, ptr %status
  %success = icmp eq i32 %code, 0
  %full = icmp eq i64 %written, %n
  %good = and i1 %success, %full
  ret i1 %good
fail:
  ret i1 false
}

define internal i1 @write_file(i32 %dir, ptr %path, ptr %text) {
  %wo = call i32 @c_O_WRONLY()
  %fd = call i32 @c_openat(i32 %dir, ptr %path, i32 %wo, i32 0)
  %len = call i64 @c_strlen(ptr %text)
  %written = call i64 @c_write(i32 %fd, ptr %text, i64 %len)
  call i32 @c_close(i32 %fd)
  %ok = icmp eq i64 %len, %written
  ret i1 %ok
}

define internal i1 @userns() {
  %buf = alloca [64 x i8]
  %u = call i32 @c_getuid()
  %g = call i32 @c_getgid()
  %flag = call i32 @c_CLONE_NEWUSER()
  %rc = call i32 @c_unshare(i32 %flag)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %setup, label %fail
setup:
  call i32 @c_snprintf(ptr %buf, i64 64, ptr @mapping, i32 %u, i32 0, i32 0)
  %a = call i1 @write_file(i32 -1, ptr @uid, ptr %buf)
  %b = call i1 @write_file(i32 -1, ptr @groups, ptr @deny)
  call i32 @c_snprintf(ptr %buf, i64 64, ptr @mapping, i32 %g, i32 0, i32 0)
  %c = call i1 @write_file(i32 -1, ptr @gid, ptr %buf)
  %ab = and i1 %a, %b
  %result = and i1 %ab, %c
  ret i1 %result
fail:
  ret i1 false
}

; Require an explicitly delegated empty cgroup v2 subtree. A BPF link is
; held only by this process and detached automatically on exit.
define internal i1 @attach() {
  %path = call ptr @c_getenv(ptr @cg)
  %given = icmp ne ptr %path, null
  br i1 %given, label %open, label %fail
open:
  %d = call i32 @c_O_DIRECTORY()
  %ce = call i32 @c_O_CLOEXEC()
  %flags = or i32 %d, %ce
  %dir = call i32 @c_open(ptr %path, i32 %flags)
  %file = call i32 @c_openat(i32 %dir, ptr @events, i32 %ce, i32 0)
  %buf = alloca [128 x i8]
  %n = call i64 @c_read(i32 %file, ptr %buf, i64 128)
  call i32 @c_close(i32 %file)
  %read = icmp sge i64 %n, 12
  br i1 %read, label %check, label %fail
check:
  %cmp = call i32 @c_strncmp(ptr %buf, ptr @vacant, i64 12)
  %empty = icmp eq i32 %cmp, 0
  br i1 %empty, label %parse, label %fail
parse:
  %len = load i64, ptr @connect4_len
  %object = call ptr @c_bpf_object__open_mem(ptr @connect4_elf, i64 %len, ptr null)
  %parsed = icmp ne ptr %object, null
  br i1 %parsed, label %load, label %fail
load:
  %rc = call i32 @c_bpf_object__load(ptr %object)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %find, label %fail
find:
  %fd = call i32 @c_bpf_object__find_map_fd_by_name(ptr %object, ptr @map)
  %p = call ptr @c_bpf_object__find_program_by_name(ptr %object, ptr @prog)
  %found = icmp ne ptr %p, null
  %valid = icmp sge i32 %fd, 0
  %both = and i1 %found, %valid
  br i1 %both, label %hook, label %fail
hook:
  %link = call ptr @c_bpf_program__attach_cgroup(ptr %p, i32 %dir)
  %ready = icmp ne ptr %link, null
  store i32 %fd, ptr @service_fd
  store i32 %dir, ptr @cgroup
  %protected = call i1 @policy_attach(ptr %object, i32 %dir)
  %complete = and i1 %ready, %protected
  ret i1 %complete
fail:
  ret i1 false
}

; The API listener already exists in the caller's namespace. New sockets
; and Pod veths are confined to a fresh, disconnected cluster network.
define i1 @network_start() {
  %env = call ptr @c_getenv(ptr @mode)
  %unset = icmp eq ptr %env, null
  br i1 %unset, label %disabled, label %choose
choose:
  %cmp = call i32 @c_strcmp(ptr %env, ptr @isolated)
  %off = icmp eq i32 %cmp, 0
  br i1 %off, label %disabled, label %which
disabled:
  %images = load i1, ptr @catalog
  br i1 %images, label %incompatible, label %done
incompatible:
  call i32 @c_dprintf(i32 2, ptr @mode_error, ptr null)
  ret i1 false
which:
  %bundle = call ptr @c_getenv(ptr @bundle_env)
  %none = icmp eq ptr %bundle, null
  br i1 %none, label %select, label %check
check:
  %rd = call i32 @c_R_OK()
  %exists = call i32 @c_access(ptr @config, i32 %rd)
  %config_ok = icmp eq i32 %exists, 0
  br i1 %config_ok, label %select, label %fail
select:
  %r = call i32 @c_strcmp(ptr %env, ptr @rootless)
  %user = icmp eq i32 %r, 0
  br i1 %user, label %local, label %test
test:
  %e = call i32 @c_strcmp(ptr %env, ptr @ebpf)
  %kernel = icmp eq i32 %e, 0
  br i1 %kernel, label %bpf, label %fail
local:
  %mapped = call i1 @userns()
  store i32 1, ptr @network_mode
  br i1 %mapped, label %create, label %fail
bpf:
  %attached = call i1 @attach()
  store i32 2, ptr @network_mode
  br i1 %attached, label %create, label %fail
create:
  %catalog = load i1, ptr @catalog
  br i1 %catalog, label %probe, label %netns
probe:
  %writable = call i1 @catalog_writable()
  br i1 %writable, label %netns, label %readonly
readonly:
  call i32 @c_dprintf(i32 2, ptr @catalog_error, ptr null)
  ret i1 false
netns:
  %pid = call i32 @c_getpid()
  store i32 %pid, ptr @cluster_pid
  %net = call i32 @c_CLONE_NEWNET()
  %rc = call i32 @c_unshare(i32 %net)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %init, label %fail
init:
  %ready = call i1 @batch_ip(ptr @bridge, i32 0, i32 0, i32 0)
  br i1 %ready, label %done, label %fail
done:
  ret i1 true
fail:
  call i32 @c_dprintf(i32 2, ptr @errmsg, ptr %env)
  ret i1 false
}

define internal i32 @save_netns() {
  %flags = call i32 @c_O_CLOEXEC()
  %fd = call i32 @c_open(ptr @netns, i32 %flags)
  ret i32 %fd
}

; Runs only in the forked launcher. The Pod namespace owns eth0, so its
; destruction removes both ends of the veth even on failed exec.
define i1 @pod_network(i32 %slot) {
  %lo = icmp uge i32 %slot, 2
  %hi = icmp ule i32 %slot, 254
  %valid = and i1 %lo, %hi
  br i1 %valid, label %new, label %fail
new:
  %cluster = call i32 @save_netns()
  %flag = call i32 @c_CLONE_NEWNET()
  %rc = call i32 @c_unshare(i32 %flag)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %ports, label %fail
ports:
  ; This sysctl belongs to the new Pod network namespace. Containers can
  ; serve low ports without inheriting capabilities from the launcher.
  %configured = call i1 @write_file(i32 -1, ptr @first_port, ptr @join)
  br i1 %configured, label %link, label %fail
link:
  %ns = call i32 @save_netns()
  %parent = load i32, ptr @cluster_pid
  %pid = call i32 @c_getpid()
  %a = call i1 @batch_ip(ptr @pod, i32 %pid, i32 %parent, i32 %slot)
  br i1 %a, label %back, label %fail
back:
  %sw = call i32 @c_setns(i32 %cluster, i32 %flag)
  %in = icmp eq i32 %sw, 0
  br i1 %in, label %connect, label %fail
connect:
  %c = call i1 @batch_ip(ptr @peer, i32 %pid, i32 0, i32 0)
  %restore = call i32 @c_setns(i32 %ns, i32 %flag)
  %restored = icmp eq i32 %restore, 0
  %complete = and i1 %restored, %c
  br i1 %complete, label %join, label %fail
join:
  %dir = load i32, ptr @cgroup
  %attached = icmp sge i32 %dir, 0
  br i1 %attached, label %move, label %done
move:
  %registered = call i1 @policy_identity(i32 %slot)
  br i1 %registered, label %enroll, label %fail
enroll:
  %moved = call i1 @write_file(i32 %dir, ptr @procs, ptr @join)
  ret i1 %moved
done:
  ret i1 true
fail:
  ret i1 false
}

; Multi-container Pods pin one network namespace until all sibling
; launchers have inherited the descriptor. Never move the API thread.
@task_netns = private constant [16 x i8] c"/proc/%d/ns/net\00"
define i32 @shared_network(i32 %slot) {
  %pair = alloca [2 x i32]
  %buf = alloca [64 x i8]
  %domain = call i32 @c_AF_UNIX()
  %stream = call i32 @c_SOCK_STREAM()
  %cloexec = call i32 @c_SOCK_CLOEXEC()
  %kind = or i32 %stream, %cloexec
  %rc = call i32 @c_socketpair(i32 %domain, i32 %kind, i32 0, ptr %pair)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %fork, label %fail
fork:
  %other = getelementptr i32, ptr %pair, i32 1
  %a = load i32, ptr %pair
  %b = load i32, ptr %other
  %pid = call i32 @c_fork()
  %child = icmp eq i32 %pid, 0
  br i1 %child, label %create, label %wait
create:
  call i32 @c_close(i32 %a)
  %net = call i1 @pod_network(i32 %slot)
  br i1 %net, label %ready, label %exit
ready:
  call i64 @c_write(i32 %b, ptr @join, i64 1)
  call i64 @c_read(i32 %b, ptr %buf, i64 1)
  br label %exit
exit:
  call void @c__exit(i32 0)
  unreachable
wait:
  call i32 @c_close(i32 %b)
  %count = call i64 @c_read(i32 %a, ptr %buf, i64 1)
  %sent = icmp eq i64 %count, 1
  br i1 %sent, label %open, label %cleanup
open:
  call i32 @c_snprintf(ptr %buf, i64 64, ptr @task_netns, i32 %pid, i32 0, i32 0)
  %flags = call i32 @c_O_CLOEXEC()
  %fd = call i32 @c_open(ptr %buf, i32 %flags)
  br label %cleanup
cleanup:
  %result = phi i32 [-1, %wait], [%fd, %open]
  call i32 @c_close(i32 %a)
  %valid = icmp sgt i32 %pid, 0
  br i1 %valid, label %reap, label %fail
reap:
  call i32 @c_waitpid(i32 %pid, ptr null, i32 0)
  ret i32 %result
fail:
  ret i32 -1
}

define i1 @enter_network(i32 %fd) {
  %flag = call i32 @c_CLONE_NEWNET()
  %rc = call i32 @c_setns(i32 %fd, i32 %flag)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %join, label %fail
join:
  %dir = load i32, ptr @cgroup
  %attached = icmp sge i32 %dir, 0
  br i1 %attached, label %move, label %done
move:
  %moved = call i1 @write_file(i32 %dir, ptr @procs, ptr @join)
  ret i1 %moved
done:
  ret i1 true
fail:
  ret i1 false
}
