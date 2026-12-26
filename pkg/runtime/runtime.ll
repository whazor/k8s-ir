; The operator selects a fixed Nix bundle or a catalog of pinned OCI images.
; Only the catalog supports command overrides inside the image.
@crun = external constant i8
@finish = external constant i8
@finish_slot = internal global ptr null
@bundle_env = private constant [14 x i8] c"K8S_IR_BUNDLE\00"
@images_env = private constant [14 x i8] c"K8S_IR_IMAGES\00"
@catalog = global i1 false
declare i1 @catalog_open(ptr, ptr, ptr)
declare i1 @catalog_functions(ptr)
declare void @run_oci(ptr, ptr, i32) noreturn
declare i1 @mount_root(ptr, ptr)
@filename = private constant [6 x i8] c"image\00"
@null = private constant [10 x i8] c"/dev/null\00"
@root = private constant [7 x i8] c"--root\00"
@state = private constant [6 x i8] c"state\00"
@nocgroup = private constant [26 x i8] c"--cgroup-manager=disabled\00"
@run = private constant [4 x i8] c"run\00"
declare void @exec_hook(ptr, i32, ptr)
@hook_name = private constant [10 x i8] c"exec_hook\00"
@launch_name = private constant [7 x i8] c"launch\00"
@force_name = private constant [11 x i8] c"force_stop\00"
@kill_cmd = private constant [5 x i8] c"kill\00"
@hard_signal = private constant [5 x i8] c"KILL\00"
@stop_name = private constant [5 x i8] c"stop\00"
@image = internal global [4096 x i8] zeroinitializer
@config = private constant [22 x i8] c"--config=network.json\00"
declare i1 @pod_network(i32)
declare i1 @enter_network(i32)
declare i32 @shared_network(i32)
@launch_error = private constant [31 x i8] c"Pod launcher failed during %s\0A\00"
@stage_net = private constant [14 x i8] c"network setup\00"
@stage_root = private constant [13 x i8] c"rootfs mount\00"
@stage_exec = private constant [10 x i8] c"crun exec\00"
@net_name = private constant [15 x i8] c"shared_network\00"

define internal void @share(ptr %ctx, i32 %argc, ptr %args) {
  %value = load ptr, ptr %args
  %slot = call i32 @c_sqlite3_value_int(ptr %value)
  %fd = call i32 @shared_network(i32 %slot)
  call void @c_sqlite3_result_int(ptr %ctx, i32 %fd)
  ret void
}
declare void @refresh_services(ptr)

declare void @publish_changes(ptr)
declare i1 @exec_finished(i32, i32)

define internal void @launch(ptr %ctx, i32 %argc, ptr %args) {
  %val = load ptr, ptr %args
  %requested = call ptr @c_sqlite3_value_text(ptr %val)
  %has = icmp ne ptr %requested, null
  br i1 %has, label %check, label %reject
check:
  %specptr = getelementptr ptr, ptr %args, i64 3
  %specval = load ptr, ptr %specptr
  %spec = call ptr @c_sqlite3_value_text(ptr %specval)
  %logptr = getelementptr ptr, ptr %args, i64 4
  %logval = load ptr, ptr %logptr
  %log = call i32 @c_sqlite3_value_int(ptr %logval)
  %known = icmp ne ptr %spec, null
  %logs = icmp sgt i32 %log, 2
  %oci = and i1 %known, %logs
  %first = load i8, ptr @image
  %enabled = icmp ne i8 %first, 0
  %diff = call i32 @c_strcmp(ptr @image, ptr %requested)
  %same = icmp eq i32 %diff, 0
  %nix = and i1 %enabled, %same
  %allowed = or i1 %nix, %oci
  br i1 %allowed, label %spawn, label %reject
spawn:
  %idptr = getelementptr ptr, ptr %args, i64 1
  %idval = load ptr, ptr %idptr
  %uid = call ptr @c_sqlite3_value_text(ptr %idval)
  %sp = getelementptr ptr, ptr %args, i64 2
  %sv = load ptr, ptr %sp
  %slot = call i32 @c_sqlite3_value_int(ptr %sv)
  %fdptr = getelementptr ptr, ptr %args, i64 5
  %fdval = load ptr, ptr %fdptr
  %netfd = call i32 @c_sqlite3_value_int(ptr %fdval)
  %optptr = getelementptr ptr, ptr %args, i64 6
  %optval = load ptr, ptr %optptr
  %options = call ptr @c_sqlite3_value_text(ptr %optval)
  %pinptr = getelementptr ptr, ptr %args, i64 7
  %pinval = load ptr, ptr %pinptr
  %pins = call ptr @c_sqlite3_value_text(ptr %pinval)
  %allocated = icmp ne i32 %slot, 0
  br i1 %allocated, label %fork, label %reject
fork:
  %pid = call i32 @c_fork()
  %child = icmp eq i32 %pid, 0
  br i1 %child, label %exec, label %parent
exec:
  ; Ask crun to terminate if this server exits. Keep stdout for the API URL.
  %pdeath = call i32 @c_PR_SET_PDEATHSIG()
  %term = call i32 @c_SIGTERM()
  %signum = zext i32 %term to i64
  call i32 @c_prctl(i32 %pdeath, i64 %signum, i64 0, i64 0, i64 0)
  call i32 @c_dup2(i32 2, i32 1)
  %readonly = call i32 @c_O_RDONLY()
  %stdin = call i32 @c_open(ptr @null, i32 %readonly)
  call i32 @c_dup2(i32 %stdin, i32 0)
  %own = icmp eq i32 %netfd, 0
  br i1 %own, label %single, label %shared
shared:
  %entered = call i1 @enter_network(i32 %netfd)
  br i1 %entered, label %choose, label %fail
single:
  %network = call i1 @pod_network(i32 %slot)
  br i1 %network, label %choose, label %fail
choose:
  br i1 %oci, label %catalog, label %connected
catalog:
  %mounted = call i1 @mount_root(ptr %options, ptr %pins)
  br i1 %mounted, label %start_oci, label %fail
start_oci:
  call void @run_oci(ptr %uid, ptr %spec, i32 %log)
  unreachable
connected:
  %argsv = alloca [8 x ptr]
  store [8 x ptr] [ptr @crun, ptr @root, ptr @state, ptr @nocgroup, ptr @run, ptr @config, ptr null, ptr null], ptr %argsv
  %id = getelementptr ptr, ptr %argsv, i64 6
  store ptr %uid, ptr %id
  call i32 @c_execv(ptr @crun, ptr %argsv)
  br label %fail
fail:
  %stage = phi ptr [@stage_net, %shared], [@stage_net, %single], [@stage_root, %catalog], [@stage_exec, %connected]
  call i32 @c_dprintf(i32 2, ptr @launch_error, ptr %stage)
  call void @c__exit(i32 127)
  unreachable
parent:
  call void @c_sqlite3_result_int(ptr %ctx, i32 %pid)
  ret void
reject:
  call void @c_sqlite3_result_int(ptr %ctx, i32 0)
  ret void
}

define internal void @stop(ptr %ctx, i32 %argc, ptr %args) {
  %val = load ptr, ptr %args
  %pid = call i32 @c_sqlite3_value_int(ptr %val)
  %valid = icmp sgt i32 %pid, 1
  br i1 %valid, label %signal, label %done
signal:
  %term = call i32 @c_SIGTERM()
  call i32 @c_kill(i32 %pid, i32 %term)
  br label %done
done:
  ret void
}

; libevent runs this callback on the main thread, outside the signal handler.
define internal void @reap(i32 %sig, i16 %events, ptr %db) {
  %status = alloca i32
  br label %next
next:
  %nowait = call i32 @c_WNOHANG()
  %pid = call i32 @c_waitpid(i32 -1, ptr %status, i32 %nowait)
  %found = icmp sgt i32 %pid, 0
  br i1 %found, label %record, label %done
record:
  %raw = load i32, ptr %status
  %signal = call i32 @c_WTERMSIG(i32 %raw)
  %exited = call i32 @c_WIFEXITED(i32 %raw)
  %normal = icmp ne i32 %exited, 0
  %result = call i32 @c_WEXITSTATUS(i32 %raw)
  %killed = add i32 %signal, 128
  %exit = select i1 %normal, i32 %result, i32 %killed
  %handled = call i1 @exec_finished(i32 %pid, i32 %exit)
  br i1 %handled, label %next, label %container_exit
container_exit:
  %cached = load ptr, ptr @finish_slot
  %cold = icmp eq ptr %cached, null
  br i1 %cold, label %prepare_finish, label %update
prepare_finish:
  %rc = call i32 @c_sqlite3_prepare_v2(ptr %db, ptr @finish, i32 -1, ptr @finish_slot, ptr null)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %update, label %next
update:
  %st = load ptr, ptr @finish_slot
  call i32 @c_sqlite3_bind_int(ptr %st, i32 1, i32 %exit)
  call i32 @c_sqlite3_bind_int(ptr %st, i32 2, i32 %pid)
  call i32 @c_sqlite3_step(ptr %st)
  call i32 @c_sqlite3_reset(ptr %st)
  call void @refresh_services(ptr %db)
  call void @publish_changes(ptr %db)
  br label %next
done:
  ret void
}

define i1 @runtime(ptr %db, ptr %base, i1 %checking) {
  %a = call i32 @c_sqlite3_create_function(ptr %db, ptr @launch_name, i32 8, i32 1, ptr null, ptr @launch, ptr null, ptr null)
  %b = call i32 @c_sqlite3_create_function(ptr %db, ptr @stop_name, i32 1, i32 1, ptr null, ptr @stop, ptr null, ptr null)
  %ab = or i32 %a, %b
  %c = call i32 @c_sqlite3_create_function(ptr %db, ptr @net_name, i32 1, i32 1, ptr null, ptr @share, ptr null, ptr null)
  %d = call i32 @c_sqlite3_create_function(ptr %db, ptr @hook_name, i32 2, i32 1, ptr null, ptr @exec_hook, ptr null, ptr null)
  %hook_rc = or i32 %c, %d
  %e = call i32 @c_sqlite3_create_function(ptr %db, ptr @force_name, i32 1, i32 1, ptr null, ptr @force_stop, ptr null, ptr null)
  %signals = or i32 %e, %hook_rc
  %all = or i32 %ab, %signals
  %ok = icmp eq i32 %all, 0
  %registered = call i1 @catalog_functions(ptr %db)
  %setup_ok = and i1 %ok, %registered
  br i1 %setup_ok, label %configured, label %fail
configured:
  br i1 %checking, label %done, label %configure
configure:
  %configured_ok = call i1 @runtime_configure(ptr %db, ptr %base)
  ret i1 %configured_ok
done:
  ret i1 true
fail:
  ret i1 false
}

@conflict = private constant [56 x i8] c"K8S_IR_IMAGES and K8S_IR_BUNDLE are mutually exclusive\0A\00"
@bundle_error = private constant [39 x i8] c"Cannot read image in K8S_IR_BUNDLE=%s\0A\00"

; A restored test server has its SQL functions already. Open only the
; branch's catalog, pidfile watcher and child reaper after restore.
define i1 @runtime_configure(ptr %db, ptr %base) {
  %path = call ptr @c_getenv(ptr @bundle_env)
  %unset = icmp eq ptr %path, null
  %dir = call ptr @c_getenv(ptr @images_env)
  %images = icmp ne ptr %dir, null
  br i1 %images, label %check, label %legacy
check:
  br i1 %unset, label %open, label %conflict
conflict:
  call i32 @c_dprintf(i32 2, ptr @conflict, ptr null)
  ret i1 false
open:
  %loaded = call i1 @catalog_open(ptr %db, ptr %base, ptr %dir)
  store i1 %loaded, ptr @catalog
  br i1 %loaded, label %watch, label %invalid
invalid:
  ret i1 false
legacy:
  br i1 %unset, label %done, label %cd
cd:
  %rc = call i32 @c_chdir(ptr %path)
  %changed = icmp eq i32 %rc, 0
  br i1 %changed, label %load, label %fail
load:
  %readonly = call i32 @c_O_RDONLY()
  %fd = call i32 @c_open(ptr @filename, i32 %readonly)
  %n = call i64 @c_read(i32 %fd, ptr @image, i64 4096)
  call i32 @c_close(i32 %fd)
  %len = sub i64 %n, 1
  %valid = icmp ult i64 %len, 4095
  br i1 %valid, label %watch, label %fail
watch:
  %sigchld = call i32 @c_SIGCHLD()
  %signal = call i32 @c_EV_SIGNAL()
  %persist = call i32 @c_EV_PERSIST()
  %flags = or i32 %signal, %persist
  %events = trunc i32 %flags to i16
  %ev = call ptr @c_event_new(ptr %base, i32 %sigchld, i16 %events, ptr @reap, ptr %db)
  %active = call i32 @c_event_add(ptr %ev, ptr null)
  %success = icmp eq i32 %active, 0
  ret i1 %success
done:
  ret i1 true
fail:
  call i32 @c_dprintf(i32 2, ptr @bundle_error, ptr %path)
  ret i1 false
}

; A namespace's PID 1 may ignore SIGTERM. After the grace period target
; the same runtime-generated container ID through crun, never a reused PID.
define internal void @force_stop(ptr %ctx, i32 %argc, ptr %args) {
  %val = load ptr, ptr %args
  %cid = call ptr @c_sqlite3_value_text(ptr %val)
  %pid = call i32 @c_fork()
  %child = icmp eq i32 %pid, 0
  br i1 %child, label %exec, label %done
exec:
  %argv = alloca [8 x ptr]
  store [8 x ptr] [ptr @crun, ptr @root, ptr @state, ptr @nocgroup, ptr @kill_cmd, ptr null, ptr @hard_signal, ptr null], ptr %argv
  %arg = getelementptr ptr, ptr %argv, i64 5
  store ptr %cid, ptr %arg
  call i32 @c_execv(ptr @crun, ptr %argv)
  call void @c__exit(i32 127)
  unreachable
done:
  ret void
}
