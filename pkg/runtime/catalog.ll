@filename = private constant [13 x i8] c"catalog.json\00"
@log = private constant [8 x i8] c"pod-log\00"
@here = private constant [2 x i8] c".\00"
@config = private constant [9 x i8] c"oci-spec\00"
@crun_root = private constant [7 x i8] c"--root\00"
@state = private constant [6 x i8] c"state\00"
@manager = private constant [26 x i8] c"--cgroup-manager=disabled\00"
@run = private constant [4 x i8] c"run\00"
@config_opt = private constant [25 x i8] c"--config=/proc/self/fd/3\00"
@pidfile = private constant [11 x i8] c"--pid-file\00"
@open_log_name = private constant [9 x i8] c"open_log\00"
@read_log_name = private constant [9 x i8] c"read_log\00"
@close_fd_name = private constant [9 x i8] c"close_fd\00"
@started_name = private constant [8 x i8] c"started\00"
@decode64_name = private constant [9 x i8] c"decode64\00"
@remove_pid_name = private constant [11 x i8] c"remove_pid\00"

@capacity = external constant i8
declare i1 @volume_functions(ptr)
declare void @expand_vars(ptr, i32, ptr)
@expand_name = private constant [12 x i8] c"expand_vars\00"
@load_images = external constant i8
declare i1 @run_running(ptr, ptr)
@crun = external constant i8
declare void @publish_changes(ptr)
declare void @refresh_services(ptr)

; Bound even long-lived writers without putting the server in the data path.
; Pre-size a sparse memfd and use the shared file offset as the high-water mark.
define i32 @log_fd() {
  %cloexec = call i32 @c_MFD_CLOEXEC()
  %allow = call i32 @c_MFD_ALLOW_SEALING()
  %flags = or i32 %cloexec, %allow
  %fd = call i32 @c_memfd_create(ptr @log, i32 %flags)
  %rc = call i32 @c_ftruncate(i32 %fd, i64 4194304)
  %cmd = call i32 @c_F_ADD_SEALS()
  %grow = call i32 @c_F_SEAL_GROW()
  %shrink = call i32 @c_F_SEAL_SHRINK()
  %seal = call i32 @c_F_SEAL_SEAL()
  %both = or i32 %grow, %shrink
  %bits = or i32 %both, %seal
  %locked = call i32 @c_fcntl(i32 %fd, i32 %cmd, i32 %bits)
  %all = or i32 %rc, %locked
  %ok = icmp eq i32 %all, 0
  br i1 %ok, label %ready, label %fail
ready:
  ret i32 %fd
fail:
  call i32 @c_close(i32 %fd)
  ret i32 -1
}

define i64 @log_read(i32 %fd, ptr %buf) {
  %cur = call i32 @c_SEEK_CUR()
  %len = call i64 @c_lseek(i32 %fd, i64 0, i32 %cur)
  %large = icmp ugt i64 %len, 4194304
  %size = select i1 %large, i64 4194304, i64 %len
  %n = call i64 @c_pread(i32 %fd, ptr %buf, i64 %size, i64 0)
  ret i64 %n
}

define internal void @open_log(ptr %ctx, i32 %argc, ptr %args) {
  %fd = call i32 @log_fd()
  call void @c_sqlite3_result_int(ptr %ctx, i32 %fd)
  ret void
}

define internal void @release(ptr %p) {
  call void @c_free(ptr %p)
  ret void
}

define internal void @read_log(ptr %ctx, i32 %argc, ptr %args) {
  %arg = load ptr, ptr %args
  %fd = call i32 @c_sqlite3_value_int(ptr %arg)
  %buf = call ptr @c_calloc(i64 1, i64 4194304)
  %n = call i64 @log_read(i32 %fd, ptr %buf)
  %ok = icmp sge i64 %n, 0
  br i1 %ok, label %result, label %fail
result:
  %size = trunc i64 %n to i32
  call void @c_sqlite3_result_text(ptr %ctx, ptr %buf, i32 %size, ptr @release)
  ret void
fail:
  call void @c_free(ptr %buf)
  ret void
}

define internal void @close_fd(ptr %ctx, i32 %argc, ptr %args) {
  %arg = load ptr, ptr %args
  %fd = call i32 @c_sqlite3_value_int(ptr %arg)
  call i32 @c_close(i32 %fd)
  ret void
}

; Decode the standard base64 form used by Secret.data.
define internal void @decode64(ptr %ctx, i32 %argc, ptr %args) {
  %arg = load ptr, ptr %args
  %text = call ptr @c_sqlite3_value_text(ptr %arg)
  %n = call i32 @c_sqlite3_value_bytes(ptr %arg)
  %present = icmp ne ptr %text, null
  br i1 %present, label %alloc, label %done
alloc:
  %len = zext i32 %n to i64
  %cap = add i64 %len, 1
  %buf = call ptr @c_calloc(i64 %cap, i64 1)
  %ok = icmp ne ptr %buf, null
  br i1 %ok, label %decode, label %done
decode:
  %raw = call i32 @c_EVP_DecodeBlock(ptr %buf, ptr %text, i32 %n)
  %bad = icmp slt i32 %raw, 0
  br i1 %bad, label %fail, label %trim
trim:
  %size = phi i32 [%raw, %decode], [%dec, %padding]
  %end = phi i32 [%n, %decode], [%prev, %padding]
  %nonzero = icmp sgt i32 %size, 0
  br i1 %nonzero, label %check, label %result
check:
  %prev = sub i32 %end, 1
  %p = getelementptr i8, ptr %text, i32 %prev
  %ch = load i8, ptr %p
  %eq = icmp eq i8 %ch, 61
  br i1 %eq, label %padding, label %result
padding:
  %dec = sub i32 %size, 1
  br label %trim
result:
  call void @c_sqlite3_result_text(ptr %ctx, ptr %buf, i32 %size, ptr @release)
  ret void
fail:
  call void @c_free(ptr %buf)
  br label %done
done:
  ret void
}

; Only use server-generated UIDs from the process table as filenames.
define internal void @started(ptr %ctx, i32 %argc, ptr %args) {
  %arg = load ptr, ptr %args
  %uid = call ptr @c_sqlite3_value_text(ptr %arg)
  %rc = call i32 @c_access(ptr %uid, i32 0)
  %found = icmp eq i32 %rc, 0
  %ready = zext i1 %found to i32
  call void @c_sqlite3_result_int(ptr %ctx, i32 %ready)
  ret void
}

define internal void @remove_pid(ptr %ctx, i32 %argc, ptr %args) {
  %arg = load ptr, ptr %args
  %uid = call ptr @c_sqlite3_value_text(ptr %arg)
  call i32 @c_unlink(ptr %uid)
  ret void
}

define internal void @pidfiles(i32 %fd, i16 %events, ptr %db) {
  %buf = alloca [4096 x i8], align 8
  %read = call i64 @c_read(i32 %fd, ptr %buf, i64 4096)
  %valid = icmp sgt i64 %read, 0
  br i1 %valid, label %update, label %done
update:
  %committed = call i1 @run_running(ptr %db, ptr null)
  br i1 %committed, label %publish, label %done
publish:
  call void @refresh_services(ptr %db)
  call void @publish_changes(ptr %db)
  br label %done
done:
  ret void
}

define i1 @catalog_functions(ptr %db) {
  %rc0 = call i32 @c_sqlite3_create_function(ptr %db, ptr @open_log_name, i32 0, i32 1, ptr null, ptr @open_log, ptr null, ptr null)
  %res0 = or i32 %rc0, 0
  %rc1 = call i32 @c_sqlite3_create_function(ptr %db, ptr @read_log_name, i32 1, i32 1, ptr null, ptr @read_log, ptr null, ptr null)
  %res1 = or i32 %rc1, %res0
  %rc2 = call i32 @c_sqlite3_create_function(ptr %db, ptr @close_fd_name, i32 1, i32 1, ptr null, ptr @close_fd, ptr null, ptr null)
  %res2 = or i32 %rc2, %res1
  %rc3 = call i32 @c_sqlite3_create_function(ptr %db, ptr @started_name, i32 1, i32 1, ptr null, ptr @started, ptr null, ptr null)
  %res3 = or i32 %rc3, %res2
  %rc4 = call i32 @c_sqlite3_create_function(ptr %db, ptr @decode64_name, i32 1, i32 1, ptr null, ptr @decode64, ptr null, ptr null)
  %res4 = or i32 %rc4, %res3
  %rc5 = call i32 @c_sqlite3_create_function(ptr %db, ptr @remove_pid_name, i32 1, i32 1, ptr null, ptr @remove_pid, ptr null, ptr null)
  %res5 = or i32 %rc5, %res4
  %rc6 = call i32 @c_sqlite3_create_function(ptr %db, ptr @expand_name, i32 2, i32 1, ptr null, ptr @expand_vars, ptr null, ptr null)
  %res6 = or i32 %rc6, %res5
  %rc7 = call i32 @c_sqlite3_create_function(ptr %db, ptr @expand_name, i32 3, i32 1, ptr null, ptr @expand_vars, ptr null, ptr null)
  %res7 = or i32 %rc7, %res6
  %basic = icmp eq i32 %res7, 0
  %volumes = call i1 @volume_functions(ptr %db)
  %ok = and i1 %basic, %volumes
  ret i1 %ok
}

@dir_error = private constant [31 x i8] c"Cannot enter K8S_IR_IMAGES=%s\0A\00"
@read_error = private constant [57 x i8] c"Cannot read %s/catalog.json (expected 1 to 65535 bytes)\0A\00"
@parse_error = private constant [30 x i8] c"Cannot load catalog.json: %s\0A\00"
@watch_error = private constant [44 x i8] c"Cannot watch K8S_IR_IMAGES=%s with inotify\0A\00"

define i1 @catalog_open(ptr %db, ptr %base, ptr %dir) {
entry:
  %stp = alloca ptr
  %cd = call i32 @c_chdir(ptr %dir)
  %valid = icmp eq i32 %cd, 0
  br i1 %valid, label %load, label %fail
load:
  %ce = call i32 @c_O_CLOEXEC()
  %fd = call i32 @c_open(ptr @filename, i32 %ce)
  %buf = alloca [65536 x i8]
  %n = call i64 @c_read(i32 %fd, ptr %buf, i64 65536)
  call i32 @c_close(i32 %fd)
  %last = sub i64 %n, 1
  %fits = icmp ult i64 %last, 65535
  br i1 %fits, label %prepare, label %fail
prepare:
  %rc = call i32 @c_sqlite3_prepare_v2(ptr %db, ptr @load_images, i32 -1, ptr %stp, ptr null)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %parse, label %sql_error
parse:
  %st = load ptr, ptr %stp
  %len = trunc i64 %n to i32
  call i32 @c_sqlite3_bind_text(ptr %st, i32 1, ptr %buf, i32 %len, ptr null)
  %row = call i32 @c_sqlite3_step(ptr %st)
  call i32 @c_sqlite3_finalize(ptr %st)
  %loaded = icmp eq i32 %row, 101
  br i1 %loaded, label %watch, label %sql_error
watch:
  %nb = call i32 @c_IN_NONBLOCK()
  %clo = call i32 @c_IN_CLOEXEC()
  %flags = or i32 %nb, %clo
  %in = call i32 @c_inotify_init1(i32 %flags)
  %close = call i32 @c_IN_CLOSE_WRITE()
  %move = call i32 @c_IN_MOVED_TO()
  %mask = or i32 %close, %move
  %wd = call i32 @c_inotify_add_watch(i32 %in, ptr @here, i32 %mask)
  %active = icmp sge i32 %wd, 0
  br i1 %active, label %listen, label %fail
listen:
  %read = call i32 @c_EV_READ()
  %persist = call i32 @c_EV_PERSIST()
  %both = or i32 %read, %persist
  %bits = trunc i32 %both to i16
  %ev = call ptr @c_event_new(ptr %base, i32 %in, i16 %bits, ptr @pidfiles, ptr %db)
  %allocated = icmp ne ptr %ev, null
  br i1 %allocated, label %add, label %fail
add:
  %result = call i32 @c_event_add(ptr %ev, ptr null)
  %registered = icmp eq i32 %result, 0
  br i1 %registered, label %done, label %fail
done:
  ret i1 true
sql_error:
  %why = call ptr @c_sqlite3_errmsg(ptr %db)
  call i32 @c_dprintf(i32 2, ptr @parse_error, ptr %why)
  ret i1 false
fail:
  %message = phi ptr [@dir_error, %entry], [@read_error, %load], [@watch_error, %watch], [@watch_error, %listen], [@watch_error, %add]
  call i32 @c_dprintf(i32 2, ptr %message, ptr %dir)
  ret i1 false
}

; The JSON contains the trusted image root and runtime options. Deliver it
; to crun via an inherited descriptor, without a per-Pod config on disk.
define void @run_oci(ptr %uid, ptr %spec, i32 %output) noreturn {
  %fd = call i32 @c_memfd_create(ptr @config, i32 0)
  %len = call i64 @c_strlen(ptr %spec)
  %written = call i64 @c_write(i32 %fd, ptr %spec, i64 %len)
  %ok = icmp eq i64 %written, %len
  br i1 %ok, label %redirect, label %fail
redirect:
  %one = call i32 @c_dup2(i32 %output, i32 1)
  %two = call i32 @c_dup2(i32 %output, i32 2)
  %three = call i32 @c_dup2(i32 %fd, i32 3)
  %or = or i32 %one, %two
  %all = or i32 %or, %three
  %ready = icmp sge i32 %all, 0
  br i1 %ready, label %exec, label %fail
exec:
  %argv = alloca [10 x ptr]
  store [10 x ptr] [ptr @crun, ptr @crun_root, ptr @state, ptr @manager, ptr @run, ptr @config_opt, ptr @pidfile, ptr null, ptr null, ptr null], ptr %argv
  %file = getelementptr ptr, ptr %argv, i32 7
  %id = getelementptr ptr, ptr %argv, i32 8
  store ptr %uid, ptr %file
  store ptr %uid, ptr %id
  call i32 @c_execv(ptr @crun, ptr %argv)
  br label %fail
fail:
  call void @c__exit(i32 127)
  unreachable
}

define i1 @node_capacity(ptr %db) {
  %stp = alloca ptr
  %cpu = call i32 @c__SC_NPROCESSORS_ONLN()
  %pages = call i32 @c__SC_PHYS_PAGES()
  %size = call i32 @c__SC_PAGESIZE()
  %cores = call i64 @c_sysconf(i32 %cpu)
  %count = call i64 @c_sysconf(i32 %pages)
  %bytes = call i64 @c_sysconf(i32 %size)
  %ram = mul i64 %count, %bytes
  %rc = call i32 @c_sqlite3_prepare_v2(ptr %db, ptr @capacity, i32 -1, ptr %stp, ptr null)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %execute, label %fail
execute:
  %st = load ptr, ptr %stp
  call i32 @c_sqlite3_bind_int64(ptr %st, i32 1, i64 %cores)
  call i32 @c_sqlite3_bind_int64(ptr %st, i32 2, i64 %ram)
  %row = call i32 @c_sqlite3_step(ptr %st)
  call i32 @c_sqlite3_finalize(ptr %st)
  %done = icmp eq i32 %row, 101
  ret i1 %done
fail:
  ret i1 false
}
