@root = private constant [2 x i8] c"/\00"
@tmpfs = private constant [6 x i8] c"tmpfs\00"
@scratch = private constant [8 x i8] c"scratch\00"
@opts = private constant [20 x i8] c"mode=0700,size=128m\00"
@upper = private constant [14 x i8] c"scratch/upper\00"
@work = private constant [13 x i8] c"scratch/work\00"
@target = private constant [13 x i8] c"scratch/root\00"
@overlay = private constant [8 x i8] c"overlay\00"

; The image lowerdir is shared, while the overlay and its backing tmpfs are
; private to the launcher and crun. Mountpoint creation cannot race siblings.
define i1 @mount_root(ptr %options, ptr %pins) {
  %flag = call i32 @c_CLONE_NEWNS()
  %rc = call i32 @c_unshare(i32 %flag)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %isolate, label %fail
isolate:
  %private = call i32 @c_MS_PRIVATE()
  %rec = call i32 @c_MS_REC()
  %both = or i32 %private, %rec
  %flags = zext i32 %both to i64
  %isolate_rc = call i32 @c_mount(ptr null, ptr @root, ptr null, i64 %flags, ptr null)
  %isolated = icmp eq i32 %isolate_rc, 0
  br i1 %isolated, label %tmp, label %fail
tmp:
  %nodev = call i32 @c_MS_NODEV()
  %nosuid = call i32 @c_MS_NOSUID()
  %bits = or i32 %nodev, %nosuid
  %safe = zext i32 %bits to i64
  %tmp_rc = call i32 @c_mount(ptr @tmpfs, ptr @scratch, ptr @tmpfs, i64 %safe, ptr @opts)
  %made = icmp eq i32 %tmp_rc, 0
  br i1 %made, label %dirs, label %fail
dirs:
  %a = call i32 @c_mkdir(ptr @upper, i32 493)
  %b = call i32 @c_mkdir(ptr @work, i32 448)
  %c = call i32 @c_mkdir(ptr @target, i32 493)
  %ab = or i32 %a, %b
  %abc = or i32 %ab, %c
  %valid = icmp eq i32 %abc, 0
  br i1 %valid, label %mount, label %fail
mount:
  %result = call i32 @c_mount(ptr @overlay, ptr @target, ptr @overlay, i64 %safe, ptr %options)
  %mounted = icmp eq i32 %result, 0
  %empty = icmp eq ptr %pins, null
  br i1 %empty, label %done, label %bind
bind:
  br i1 %mounted, label %pin, label %fail
pin:
  %okpins = call i1 @bind_subpaths(ptr %pins)
  ret i1 %okpins
done:
  ret i1 %mounted
fail:
  ret i1 false
}

@fd_fmt = private constant [17 x i8] c"/proc/self/fd/%d\00"
@pin_fmt = private constant [15 x i8] c"scratch/pin-%d\00"

; crun manages its own descriptors. Before exec, pin each verified
; directory as a local mount on this launcher's private scratch tmpfs.
declare i32 @walk_directory(ptr, ptr, i1)

define internal i1 @bind_subpaths(ptr %pins) {
entry:
  %len = call i64 @c_strlen(ptr %pins)
  %array = call ptr @c_json_loadb(ptr %pins, i64 %len, i64 0, ptr null)
  %count = call i64 @c_json_array_size(ptr %array)
  %has = icmp ne i64 %count, 0
  %src = alloca [64 x i8]
  %dst = alloca [64 x i8]
  %bind = call i32 @c_MS_BIND()
  %flags = zext i32 %bind to i64
  br i1 %has, label %loop, label %fail
loop:
  %i = phi i64 [0, %entry], [%next, %advance]
  %item = call ptr @c_json_array_get(ptr %array, i64 %i)
  %a = call ptr @c_json_array_get(ptr %item, i64 0)
  %b = call ptr @c_json_array_get(ptr %item, i64 1)
  %c = call ptr @c_json_array_get(ptr %item, i64 2)
  %index = call ptr @c_json_string_value(ptr %a)
  %base = call ptr @c_json_string_value(ptr %b)
  %path = call ptr @c_json_string_value(ptr %c)
  %safe = icmp ne ptr %path, null
  br i1 %safe, label %resolve, label %fail
resolve:
  %idx = call i32 @c_atoi(ptr %index)
  %fd = call i32 @walk_directory(ptr %base, ptr %path, i1 false)
  %valid = icmp sge i32 %fd, 0
  br i1 %valid, label %stage, label %fail
stage:
  call i32 @c_snprintf(ptr %src, i64 64, ptr @fd_fmt, i32 %fd, i32 0, i32 0)
  call i32 @c_snprintf(ptr %dst, i64 64, ptr @pin_fmt, i32 %idx, i32 0, i32 0)
  %mk = call i32 @c_mkdir(ptr %dst, i32 448)
  %rc = call i32 @c_mount(ptr %src, ptr %dst, ptr null, i64 %flags, ptr null)
  call i32 @c_close(i32 %fd)
  %combined = or i32 %mk, %rc
  %ok = icmp eq i32 %combined, 0
  br i1 %ok, label %advance, label %fail
advance:
  %next = add i64 %i, 1
  %more = icmp ult i64 %next, %count
  br i1 %more, label %loop, label %done
done:
  ret i1 true
fail:
  ret i1 false
}
