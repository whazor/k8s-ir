; A single-threaded libfuse loop per test serializes page promotion and
; truncate. Each PVC has a separate backing overlay of sparse stand-ins.
; Its namespace owns renames, unlinks, permissions and open-file lifetimes.
; A private xattr follows each stand-in through rename and copy-up. Clients
; cannot set xattrs, create symlinks or introduce other file types.
@dot = private constant [2 x i8] c".\00"
@slash = private constant [2 x i8] c"/\00"
@base = private constant [17 x i8] c"user.k8s-ir.base\00"
@files = internal global ptr null
@backing = private constant [19 x i8] c"K8S_IR_COW_BACKING\00"

; One entry per opened seed per claim: scoped path, visible prefix,
; one byte per 4 KiB page. Entries live until the mount process exits.
%file = type { ptr, i64, ptr }
; Per open: shadow fd, immutable source fd (-1 for new files), shared state.
%handle = type { i32, i32, ptr }

define i32 @main(i32 %argc, ptr %argv) {
  ; A cancelled runner must not leave the mount namespace alive.
  %death = call i32 @c_PR_SET_PDEATHSIG()
  %kill = call i32 @c_SIGKILL()
  %signal = zext i32 %kill to i64
  %rc = call i32 @c_prctl(i32 %death, i64 %signal, i64 0, i64 0, i64 0)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %setup, label %fail
fail:
  ret i32 1
setup:
  %size = call i64 @c_size_fuse_operations()
  %ops = alloca i8, i64 %size, align 16
  call void @llvm.memset.p0.i64(ptr %ops, i8 0, i64 %size, i1 false)
  %init = call ptr @c_fuse_operations_init(ptr %ops)
  store ptr @init, ptr %init
  %getattr = call ptr @c_fuse_operations_getattr(ptr %ops)
  store ptr @getattr, ptr %getattr
  %mkdir = call ptr @c_fuse_operations_mkdir(ptr %ops)
  store ptr @mkdir, ptr %mkdir
  %unlink = call ptr @c_fuse_operations_unlink(ptr %ops)
  store ptr @unlink, ptr %unlink
  %rmdir = call ptr @c_fuse_operations_rmdir(ptr %ops)
  store ptr @rmdir, ptr %rmdir
  %rename = call ptr @c_fuse_operations_rename(ptr %ops)
  store ptr @rename, ptr %rename
  %link = call ptr @c_fuse_operations_link(ptr %ops)
  store ptr @link, ptr %link
  %chmod = call ptr @c_fuse_operations_chmod(ptr %ops)
  store ptr @chmod, ptr %chmod
  %chown = call ptr @c_fuse_operations_chown(ptr %ops)
  store ptr @chown, ptr %chown
  %truncate = call ptr @c_fuse_operations_truncate(ptr %ops)
  store ptr @truncate, ptr %truncate
  %open = call ptr @c_fuse_operations_open(ptr %ops)
  store ptr @open, ptr %open
  %read = call ptr @c_fuse_operations_read(ptr %ops)
  store ptr @read, ptr %read
  %write = call ptr @c_fuse_operations_write(ptr %ops)
  store ptr @write, ptr %write
  %statfs = call ptr @c_fuse_operations_statfs(ptr %ops)
  store ptr @statfs, ptr %statfs
  %release = call ptr @c_fuse_operations_release(ptr %ops)
  store ptr @release, ptr %release
  %fsync = call ptr @c_fuse_operations_fsync(ptr %ops)
  store ptr @fsync, ptr %fsync
  %readdir = call ptr @c_fuse_operations_readdir(ptr %ops)
  store ptr @readdir, ptr %readdir
  %create = call ptr @c_fuse_operations_create(ptr %ops)
  store ptr @create, ptr %create
  %utimens = call ptr @c_fuse_operations_utimens(ptr %ops)
  store ptr @utimens, ptr %utimens
  %result = call i32 @c_fuse_main_fn(i32 %argc, ptr %argv, ptr %ops, ptr null)
  ret i32 %result
}

declare void @llvm.memset.p0.i64(ptr, i8, i64, i1 immarg)
declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1 immarg)
declare i64 @llvm.umin.i64(i64, i64)

; libfuse changes to / even in foreground mode. Fail closed before any
; pathname requests if we cannot enter the private backing directory.
define internal ptr @init(ptr %conn, ptr %config) {
  %path = call ptr @c_getenv(ptr @backing)
  %missing = icmp eq ptr %path, null
  br i1 %missing, label %fail, label %enter
enter:
  %rc = call i32 @c_chdir(ptr %path)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %ready, label %fail
ready:
  call i32 @c_umask(i32 0)
  ret ptr null
fail:
  call void @c__exit(i32 1)
  unreachable
}

define internal i32 @error() {
  %p = call ptr @c___errno_location()
  %e = load i32, ptr %p
  %result = sub i32 0, %e
  ret i32 %result
}

define internal i32 @status(i32 %result) {
  %failed = icmp slt i32 %result, 0
  %err = call i32 @error()
  %rc = select i1 %failed, i32 %err, i32 %result
  ret i32 %rc
}

; libfuse supplies canonical absolute paths. The foreground helper's cwd
; is the private backing mount, never the public FUSE mount.
define internal ptr @relative(ptr %path) {
  %tail = getelementptr i8, ptr %path, i64 1
  %first = load i8, ptr %tail
  %empty = icmp eq i8 %first, 0
  %name = select i1 %empty, ptr @dot, ptr %tail
  ret ptr %name
}

define internal i32 @getattr(ptr %path, ptr %info, ptr %fi) {
  %name = call ptr @relative(ptr %path)
  %rc = call i32 @c_stat(ptr %name, ptr %info)
  %result = call i32 @status(i32 %rc)
  ret i32 %result
}

define internal i32 @mkdir(ptr %path, i32 %mode) {
  %name = call ptr @relative(ptr %path)
  %rc = call i32 @c_mkdir(ptr %name, i32 %mode)
  %result = call i32 @status(i32 %rc)
  ret i32 %result
}

define internal i32 @unlink(ptr %path) {
  %name = call ptr @relative(ptr %path)
  %rc = call i32 @c_unlink(ptr %name)
  %result = call i32 @status(i32 %rc)
  ret i32 %result
}

define internal i32 @rmdir(ptr %path) {
  %name = call ptr @relative(ptr %path)
  %rc = call i32 @c_rmdir(ptr %name)
  %result = call i32 @status(i32 %rc)
  ret i32 %result
}

define internal i32 @chmod(ptr %path, i32 %mode, ptr %fi) {
  %name = call ptr @relative(ptr %path)
  %rc = call i32 @c_chmod(ptr %name, i32 %mode)
  %result = call i32 @status(i32 %rc)
  ret i32 %result
}

define internal i32 @chown(ptr %path, i32 %uid, i32 %gid, ptr %fi) {
  %name = call ptr @relative(ptr %path)
  %rc = call i32 @c_chown(ptr %name, i32 %uid, i32 %gid)
  %result = call i32 @status(i32 %rc)
  ret i32 %result
}

define internal i32 @statfs(ptr %path, ptr %buf) {
  %name = call ptr @relative(ptr %path)
  %rc = call i32 @c_statvfs(ptr %name, ptr %buf)
  %result = call i32 @status(i32 %rc)
  ret i32 %result
}

define internal i32 @utimens(ptr %path, ptr %tv, ptr %fi) {
  %name = call ptr @relative(ptr %path)
  %cwd = call i32 @c_AT_FDCWD()
  %rc = call i32 @c_utimensat(i32 %cwd, ptr %name, ptr %tv, i32 0)
  %result = call i32 @status(i32 %rc)
  ret i32 %result
}

define internal i32 @rename(ptr %from, ptr %to, i32 %flags) {
  %a = call ptr @relative(ptr %from)
  %b = call ptr @relative(ptr %to)
  %cwd = call i32 @c_AT_FDCWD()
  %id = call i32 @c_SYS_renameat2()
  %nr = zext i32 %id to i64
  %renamed = call i64 @c_syscall(i64 %nr, i32 %cwd, ptr %a, i32 %cwd, ptr %b, i32 %flags)
  %rc = trunc i64 %renamed to i32
  %result = call i32 @status(i32 %rc)
  ret i32 %result
}

define internal i32 @link(ptr %from, ptr %to) {
  %a = call ptr @relative(ptr %from)
  %b = call ptr @relative(ptr %to)
  %rc = call i32 @c_link(ptr %a, ptr %b)
  %result = call i32 @status(i32 %rc)
  ret i32 %result
}

; Offset zero asks libfuse to buffer the complete listing for this handle.
define internal i32 @readdir(ptr %path, ptr %buf, ptr %fill, i64 %off, ptr %fi, i32 %flags) {
  %name = call ptr @relative(ptr %path)
  %dir = call ptr @c_opendir(ptr %name)
  %bad = icmp eq ptr %dir, null
  br i1 %bad, label %fail, label %loop
loop:
  %ep = call ptr @c___errno_location()
  store i32 0, ptr %ep
  %entry = call ptr @c_readdir(ptr %dir)
  %end = icmp eq ptr %entry, null
  br i1 %end, label %done, label %emit
emit:
  %item = call ptr @c_dirent_d_name(ptr %entry)
  %rc = call i32 %fill(ptr %buf, ptr %item, ptr null, i64 0, i32 0)
  %full = icmp ne i32 %rc, 0
  br i1 %full, label %done, label %loop
done:
  %result = call i32 @error()
  call i32 @c_closedir(ptr %dir)
  ret i32 %result
fail:
  %err = call i32 @error()
  ret i32 %err
}

define internal i32 @compare(ptr %left, ptr %right) {
  %a = load ptr, ptr %left
  %b = load ptr, ptr %right
  %rc = call i32 @c_strcmp(ptr %a, ptr %b)
  ret i32 %rc
}

define internal ptr @lookup(ptr %path, i32 %src) {
  %end = call i32 @c_SEEK_END()
  %size = call i64 @c_lseek(i32 %src, i64 0, i32 %end)
  %bad = icmp slt i64 %size, 0
  br i1 %bad, label %fail, label %allocate
allocate:
  %bytes = ptrtoint ptr getelementptr (%file, ptr null, i32 1) to i64
  %item = call ptr @c_calloc(i64 1, i64 %bytes)
  %oom = icmp eq ptr %item, null
  br i1 %oom, label %fail, label %key
key:
  %name = call ptr @c_strdup(ptr %path)
  store ptr %name, ptr %item
  %missing = icmp eq ptr %name, null
  br i1 %missing, label %discard, label %find
find:
  %slot = call ptr @c_tsearch(ptr %item, ptr @files, ptr @compare)
  %failed = icmp eq ptr %slot, null
  br i1 %failed, label %discard, label %check
check:
  %file = load ptr, ptr %slot
  %new = icmp eq ptr %item, %file
  br i1 %new, label %init, label %existing
existing:
  call void @c_free(ptr %name)
  call void @c_free(ptr %item)
  br label %bitmap
init:
  %limit = getelementptr %file, ptr %file, i32 0, i32 1
  store i64 %size, ptr %limit
  br label %bitmap
bitmap:
  %map = getelementptr %file, ptr %file, i32 0, i32 2
  %old = load ptr, ptr %map
  %empty = icmp eq ptr %old, null
  br i1 %empty, label %reserve, label %ready
reserve:
  %whole = lshr i64 %size, 12
  %count = add i64 %whole, 1
  %dirty = call ptr @c_calloc(i64 %count, i64 1)
  store ptr %dirty, ptr %map
  %null = icmp eq ptr %dirty, null
  br i1 %null, label %fail, label %ready
ready:
  ret ptr %file
discard:
  call void @c_free(ptr %name)
  call void @c_free(ptr %item)
  br label %fail
fail:
  ret ptr null
}

define internal ptr @handle(ptr %fi) {
  %field = call ptr @c_fuse_file_info_fh(ptr %fi)
  %h = load ptr, ptr %field
  ret ptr %h
}

define internal i32 @acquire(ptr %path, i32 %flags, i32 %mode, ptr %fi) {
entry:
  %name = call ptr @relative(ptr %path)
  %fd = call i32 @c_open(ptr %name, i32 %flags, i32 %mode)
  %bad = icmp slt i32 %fd, 0
  br i1 %bad, label %fail, label %attr
attr:
  ; Siblings can share the same absolute seed path. Prefix the lookup key
  ; with the top-level claim name, which survives all in-claim renames.
  %prefix = call i64 @c_strcspn(ptr %name, ptr @slash)
  %capacity = add i64 %prefix, 4097
  %key = alloca i8, i64 %capacity
  %source = getelementptr i8, ptr %key, i64 %prefix
  %n = call i64 @c_fgetxattr(i32 %fd, ptr @base, ptr %source, i64 4096)
  %missing = icmp slt i64 %n, 0
  br i1 %missing, label %noattr, label %parent
noattr:
  %errno = call i32 @error()
  %no = call i32 @c_ENODATA()
  %negative = sub i32 0, %no
  %fresh = icmp eq i32 %errno, %negative
  br i1 %fresh, label %make, label %close
parent:
  call void @llvm.memcpy.p0.p0.i64(ptr %key, ptr %name, i64 %prefix, i1 false)
  %end = getelementptr i8, ptr %source, i64 %n
  store i8 0, ptr %end
  %basefd = call i32 @c_open(ptr %source, i32 0, i32 0)
  %absent = icmp slt i32 %basefd, 0
  br i1 %absent, label %close, label %state
state:
  %shared = call ptr @lookup(ptr %key, i32 %basefd)
  %failed = icmp eq ptr %shared, null
  br i1 %failed, label %drop, label %make
make:
  %src = phi i32 [ -1, %noattr ], [ %basefd, %state ]
  %file = phi ptr [ null, %noattr ], [ %shared, %state ]
  %bytes = ptrtoint ptr getelementptr (%handle, ptr null, i32 1) to i64
  %h = call ptr @c_calloc(i64 1, i64 %bytes)
  %oom = icmp eq ptr %h, null
  br i1 %oom, label %drop, label %save
save:
  %original = getelementptr %handle, ptr %h, i32 0, i32 1
  %data = getelementptr %handle, ptr %h, i32 0, i32 2
  store i32 %fd, ptr %h
  store i32 %src, ptr %original
  store ptr %file, ptr %data
  %field = call ptr @c_fuse_file_info_fh(ptr %fi)
  store ptr %h, ptr %field
  ret i32 0
drop:
  %other = phi i32 [ %basefd, %state ], [ %src, %make ]
  call i32 @c_close(i32 %other)
  call i32 @c_close(i32 %fd)
  %mem = call i32 @c_ENOMEM()
  %error = sub i32 0, %mem
  ret i32 %error
close:
  %why = call i32 @error()
  call i32 @c_close(i32 %fd)
  ret i32 %why
fail:
  %err = call i32 @error()
  ret i32 %err
}

define internal i32 @open(ptr %path, ptr %fi) {
  ; FUSE supplies explicit offsets, including for append. Kernels with
  ; atomic O_TRUNC pass it here instead of a separate truncate request.
  %field = call ptr @c_fuse_file_info_flags(ptr %fi)
  %flags = load i32, ptr %field
  %mask = call i32 @c_O_ACCMODE()
  %mode = and i32 %flags, %mask
  %read = icmp eq i32 %mode, 0
  %rw = call i32 @c_O_RDWR()
  %access = select i1 %read, i32 0, i32 %rw
  %rc = call i32 @acquire(ptr %path, i32 %access, i32 0, ptr %fi)
  %trunc = call i32 @c_O_TRUNC()
  %clear = and i32 %flags, %trunc
  %requested = icmp ne i32 %clear, 0
  %opened = icmp eq i32 %rc, 0
  %reset = and i1 %requested, %opened
  br i1 %reset, label %shrink, label %done
shrink:
  %result = call i32 @resize(ptr %fi, i64 0)
  %failed = icmp ne i32 %result, 0
  br i1 %failed, label %cleanup, label %done
cleanup:
  call i32 @release(ptr %path, ptr %fi)
  ret i32 %result
done:
  ret i32 %rc
}

define internal i32 @create(ptr %path, i32 %mode, ptr %fi) {
  %rw = call i32 @c_O_RDWR()
  %new = call i32 @c_O_CREAT()
  %excl = call i32 @c_O_EXCL()
  %a = or i32 %rw, %new
  %flags = or i32 %a, %excl
  %rc = call i32 @acquire(ptr %path, i32 %flags, i32 %mode, ptr %fi)
  ret i32 %rc
}

define internal i32 @release(ptr %path, ptr %fi) {
  %h = call ptr @handle(ptr %fi)
  %fd = load i32, ptr %h
  %srcp = getelementptr %handle, ptr %h, i32 0, i32 1
  %src = load i32, ptr %srcp
  %seeded = icmp sge i32 %src, 0
  br i1 %seeded, label %parent, label %close
parent:
  call i32 @c_close(i32 %src)
  br label %close
close:
  %rc = call i32 @c_close(i32 %fd)
  %result = call i32 @status(i32 %rc)
  call void @c_free(ptr %h)
  ret i32 %result
}

define internal i32 @fsync(ptr %path, i32 %dataonly, ptr %fi) {
  %h = call ptr @handle(ptr %fi)
  %fd = load i32, ptr %h
  %rc = call i32 @c_fsync(i32 %fd)
  %result = call i32 @status(i32 %rc)
  ret i32 %result
}

; Shrink the visible prefix permanently so a later extension reads zeros.
define internal i32 @resize(ptr %fi, i64 %length) {
  %h = call ptr @handle(ptr %fi)
  %fd = load i32, ptr %h
  %rc = call i32 @c_ftruncate(i32 %fd, i64 %length)
  %failed = icmp slt i32 %rc, 0
  br i1 %failed, label %fail, label %check
check:
  %slot = getelementptr %handle, ptr %h, i32 0, i32 2
  %file = load ptr, ptr %slot
  %new = icmp eq ptr %file, null
  br i1 %new, label %done, label %cut
cut:
  %p = getelementptr %file, ptr %file, i32 0, i32 1
  %old = load i64, ptr %p
  %limit = call i64 @llvm.umin.i64(i64 %old, i64 %length)
  store i64 %limit, ptr %p
  br label %done
done:
  ret i32 0
fail:
  %err = call i32 @error()
  ret i32 %err
}

define internal i32 @truncate(ptr %path, i64 %length, ptr %fi) {
  %missing = icmp eq ptr %fi, null
  br i1 %missing, label %temporary, label %existing
existing:
  %result = call i32 @resize(ptr %fi, i64 %length)
  ret i32 %result
temporary:
  %size = call i64 @c_size_fuse_file_info()
  %info = alloca i8, i64 %size, align 16
  %rw = call i32 @c_O_RDWR()
  %rc = call i32 @acquire(ptr %path, i32 %rw, i32 0, ptr %info)
  %failed = icmp slt i32 %rc, 0
  br i1 %failed, label %fail, label %apply
apply:
  %resized = call i32 @resize(ptr %info, i64 %length)
  call i32 @release(ptr %path, ptr %info)
  ret i32 %resized
fail:
  ret i32 %rc
}

define internal i32 @read(ptr %path, ptr %buf, i64 %count, i64 %off, ptr %fi) {
  %rc = call i32 @transfer(ptr %fi, ptr %buf, i64 %count, i64 %off, i1 false)
  ret i32 %rc
}

define internal i32 @write(ptr %path, ptr %buf, i64 %count, i64 %off, ptr %fi) {
  %rc = call i32 @transfer(ptr %fi, ptr %buf, i64 %count, i64 %off, i1 true)
  ret i32 %rc
}

; Direct all I/O past the inherited prefix to the normal sparse file.
; Inside the prefix, first writes promote only the overlapping pages.
define internal i32 @transfer(ptr %fi, ptr %buf, i64 %count, i64 %off, i1 %writing) {
entry:
  %scratch = alloca [4096 x i8], align 16
  %h = call ptr @handle(ptr %fi)
  %fd = load i32, ptr %h
  %srcp = getelementptr %handle, ptr %h, i32 0, i32 1
  %src = load i32, ptr %srcp
  %slot = getelementptr %handle, ptr %h, i32 0, i32 2
  %file = load ptr, ptr %slot
  %new = icmp eq ptr %file, null
  br i1 %new, label %loop, label %inherited
inherited:
  %p = getelementptr %file, ptr %file, i32 0, i32 1
  %limit = load i64, ptr %p
  %q = getelementptr %file, ptr %file, i32 0, i32 2
  %dirty = load ptr, ptr %q
  br label %loop
loop:
  %end = phi i64 [ 0, %entry ], [ %limit, %inherited ], [ %end, %advance ]
  %map = phi ptr [ null, %entry ], [ %dirty, %inherited ], [ %map, %advance ]
  %done = phi i64 [ 0, %entry ], [ 0, %inherited ], [ %next, %advance ]
  %pos = add i64 %off, %done
  %data = getelementptr i8, ptr %buf, i64 %done
  %left = sub i64 %count, %done
  %tail = icmp uge i64 %pos, %end
  br i1 %tail, label %io, label %page
page:
  %number = lshr i64 %pos, 12
  %bit = getelementptr i8, ptr %map, i64 %number
  %flag = load i8, ptr %bit
  %clean = icmp eq i8 %flag, 0
  %start = and i64 %pos, -4096
  %available = sub i64 %end, %start
  %valid = call i64 @llvm.umin.i64(i64 %available, i64 4096)
  %offset = and i64 %pos, 4095
  %remain = sub i64 %valid, %offset
  %chunk = call i64 @llvm.umin.i64(i64 %remain, i64 %left)
  %partial = icmp ne i64 %chunk, %valid
  %first = and i1 %clean, %writing
  %copy = and i1 %first, %partial
  %from = select i1 %clean, i32 %src, i32 %fd
  br i1 %copy, label %fetch, label %io
fetch:
  %got = call i64 @c_pread(i32 %src, ptr %scratch, i64 %valid, i64 %start)
  %ok = icmp eq i64 %got, %valid
  br i1 %ok, label %promote, label %short
promote:
  %saved = call i64 @c_pwrite(i32 %fd, ptr %scratch, i64 %valid, i64 %start)
  %full = icmp eq i64 %saved, %valid
  br i1 %full, label %io, label %short
io:
  %size = phi i64 [ %left, %loop ], [ %chunk, %page ], [ %chunk, %promote ]
  %source = phi i32 [ %fd, %loop ], [ %from, %page ], [ %fd, %promote ]
  %mark = phi ptr [ null, %loop ], [ %bit, %page ], [ %bit, %promote ]
  br i1 %writing, label %store, label %load
load:
  %n = call i64 @c_pread(i32 %source, ptr %data, i64 %size, i64 %pos)
  %bad = icmp slt i64 %n, 0
  br i1 %bad, label %fail, label %advance
store:
  %written = call i64 @c_pwrite(i32 %fd, ptr %data, i64 %size, i64 %pos)
  %failed = icmp slt i64 %written, 0
  br i1 %failed, label %fail, label %check
check:
  %complete = icmp eq i64 %written, %size
  br i1 %complete, label %commit, label %short
commit:
  br i1 %tail, label %advance, label %publish
publish:
  store i8 1, ptr %mark
  br label %advance
advance:
  %amount = phi i64 [ %n, %load ], [ %written, %commit ], [ %written, %publish ]
  %next = add i64 %done, %amount
  %more = icmp ult i64 %next, %count
  %all = icmp eq i64 %amount, %size
  %again = and i1 %more, %all
  br i1 %again, label %loop, label %finish
finish:
  %total = trunc i64 %next to i32
  ret i32 %total
fail:
  %err = call i32 @error()
  ret i32 %err
short:
  %eio = call i32 @c_EIO()
  %error = sub i32 0, %eio
  ret i32 %error
}
