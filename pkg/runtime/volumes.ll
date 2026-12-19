@pin_name = private constant [15 x i8] c"prepare_subdir\00"
@make_name = private constant [11 x i8] c"new_volume\00"
@write_name = private constant [13 x i8] c"project_file\00"
@delete_name = private constant [12 x i8] c"drop_volume\00"
@err = private constant [39 x i8] c"failed to materialize projected volume\00"
@suffix = private constant [12 x i8] c"/vol-XXXXXX\00"
@slash = private constant [2 x i8] c"/\00"
@single = private constant [2 x i8] c".\00"
@parent = private constant [3 x i8] c"..\00"
@staging = private constant [10 x i8] c"..staging\00"

declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1 immarg)

define i1 @volume_functions(ptr %db) {
  %a = call i32 @c_sqlite3_create_function(ptr %db, ptr @make_name, i32 1, i32 1, ptr null, ptr @new_volume, ptr null, ptr null)
  %b = call i32 @c_sqlite3_create_function(ptr %db, ptr @write_name, i32 4, i32 1, ptr null, ptr @project_file, ptr null, ptr null)
  %c = call i32 @c_sqlite3_create_function(ptr %db, ptr @delete_name, i32 1, i32 1, ptr null, ptr @drop_volume, ptr null, ptr null)
  %ab = or i32 %a, %b
  %d = call i32 @c_sqlite3_create_function(ptr %db, ptr @pin_name, i32 2, i32 1, ptr null, ptr @prepare_subdir, ptr null, ptr null)
  %cd = or i32 %c, %d
  %rc = or i32 %ab, %cd
  %ok = icmp eq i32 %rc, 0
  ret i1 %ok
}

define internal void @free_path(ptr %base) {
  call void @c_free(ptr %base)
  ret void
}

; Every bind source originates under the operator's private catalog. The
; Pod only specifies the destination in its own mount namespace.
define internal ptr @make_volume(ptr %buf) {
  %cwd = call ptr @c_getcwd(ptr %buf, i64 4080)
  %ok = icmp ne ptr %cwd, null
  br i1 %ok, label %create, label %fail
create:
  %len = call i64 @c_strlen(ptr %buf)
  %append = getelementptr i8, ptr %buf, i64 %len
  call void @llvm.memcpy.p0.p0.i64(ptr %append, ptr @suffix, i64 12, i1 false)
  %base = call ptr @c_mkdtemp(ptr %buf)
  ret ptr %base
fail:
  ret ptr null
}

; Root may have read the catalog before losing access in the user namespace.
; Probe the same absolute path used for generated files, including its parents.
define i1 @catalog_writable() {
  %buf = alloca [4096 x i8]
  %base = call ptr @make_volume(ptr %buf)
  %ready = icmp ne ptr %base, null
  br i1 %ready, label %remove, label %fail
remove:
  %rc = call i32 @c_remove(ptr %base)
  %ok = icmp eq i32 %rc, 0
  ret i1 %ok
fail:
  ret i1 false
}

define internal void @new_volume(ptr %ctx, i32 %argc, ptr %args) {
  %buf = call ptr @c_calloc(i64 1, i64 4096)
  %base = call ptr @make_volume(ptr %buf)
  %ready = icmp ne ptr %base, null
  br i1 %ready, label %publish, label %fail
publish:
  %modearg = load ptr, ptr %args
  %mode = call i32 @c_sqlite3_value_int(ptr %modearg)
  call i32 @c_chmod(ptr %base, i32 %mode)
  call void @c_sqlite3_result_text(ptr %ctx, ptr %base, i32 -1, ptr @free_path)
  ret void
fail:
  call void @c_free(ptr %buf)
  call void @c_sqlite3_result_error(ptr %ctx, ptr @err, i32 -1)
  ret void
}

define internal i32 @remove_entry(ptr %name, ptr %stat, i32 %type, ptr %walk) {
  %rc = call i32 @c_remove(ptr %name)
  ret i32 %rc
}

define internal void @drop_volume(ptr %ctx, i32 %argc, ptr %args) {
  %arg = load ptr, ptr %args
  %base = call ptr @c_sqlite3_value_text(ptr %arg)
  %physical = call i32 @c_FTW_PHYS()
  %depth = call i32 @c_FTW_DEPTH()
  %mount = call i32 @c_FTW_MOUNT()
  %both = or i32 %physical, %depth
  %flags = or i32 %both, %mount
  call i32 @c_nftw(ptr %base, ptr @remove_entry, i32 8, i32 %flags)
  ret void
}

; Resolve each path component relative to a pinned directory. Never follow
; links, accept absolute paths, or let a volume item name escape its root.
define internal i1 @write_path(ptr %base, ptr %path, ptr %data, i64 %n, i32 %mode) {
entry:
  %cursor = alloca ptr
  store ptr %path, ptr %cursor
  %nf = call i32 @c_O_NOFOLLOW()
  %directory = call i32 @c_O_DIRECTORY()
  %flags = or i32 %nf, %directory
  %root = call i32 @c_open(ptr %base, i32 %flags)
  br label %loop
loop:
  %dir = phi i32 [%root, %entry], [%next, %descend]
  %key = call ptr @c_strsep(ptr %cursor, ptr @slash)
  %first = load i8, ptr %key
  %empty = icmp eq i8 %first, 0
  %a = call i32 @c_strcmp(ptr %key, ptr @single)
  %b = call i32 @c_strncmp(ptr %key, ptr @parent, i64 2)
  %dot = icmp eq i32 %a, 0
  %up = icmp eq i32 %b, 0
  %bad = or i1 %up, %dot
  %invalid = or i1 %empty, %bad
  %closed = icmp slt i32 %dir, 0
  %reject = or i1 %closed, %invalid
  br i1 %reject, label %fail, label %check
check:
  %tail = load ptr, ptr %cursor
  %last = icmp eq ptr %tail, null
  br i1 %last, label %leaf, label %descend
descend:
  call i32 @c_mkdirat(i32 %dir, ptr %key, i32 493)
  %next = call i32 @c_openat(i32 %dir, ptr %key, i32 %flags, i32 0)
  call i32 @c_fchmod(i32 %next, i32 493)
  call i32 @c_close(i32 %dir)
  br label %loop
leaf:
  %del = icmp slt i32 %mode, 0
  br i1 %del, label %delete, label %create
delete:
  call i32 @c_unlinkat(i32 %dir, ptr %key, i32 0)
  br label %done
create:
  %wr = call i32 @c_O_WRONLY()
  %new = call i32 @c_O_CREAT()
  %excl = call i32 @c_O_EXCL()
  %w = or i32 %wr, %nf
  %x = or i32 %new, %excl
  %options = or i32 %w, %x
  %fd = call i32 @c_openat(i32 %dir, ptr @staging, i32 %options, i32 384)
  %opened = icmp sge i32 %fd, 0
  br i1 %opened, label %write, label %fail
write:
  %written = call i64 @c_write(i32 %fd, ptr %data, i64 %n)
  %perm = and i32 %mode, 511
  %rc = call i32 @c_fchmod(i32 %fd, i32 %perm)
  call i32 @c_close(i32 %fd)
  %full = icmp eq i64 %written, %n
  %set = icmp eq i32 %rc, 0
  %good = and i1 %full, %set
  br i1 %good, label %commit, label %clean
commit:
  %result = call i32 @c_renameat(i32 %dir, ptr @staging, i32 %dir, ptr %key)
  %saved = icmp eq i32 %result, 0
  br i1 %saved, label %done, label %clean
clean:
  call i32 @c_unlinkat(i32 %dir, ptr @staging, i32 0)
  br label %fail
fail:
  call i32 @c_close(i32 %dir)
  ret i1 false
done:
  call i32 @c_close(i32 %dir)
  ret i1 true
}

define internal void @project_file(ptr %ctx, i32 %argc, ptr %args) {
  %dirarg = load ptr, ptr %args
  %dir = call ptr @c_sqlite3_value_text(ptr %dirarg)
  %p1 = getelementptr ptr, ptr %args, i32 1
  %p2 = getelementptr ptr, ptr %args, i32 2
  %p3 = getelementptr ptr, ptr %args, i32 3
  %patharg = load ptr, ptr %p1
  %dataarg = load ptr, ptr %p2
  %modearg = load ptr, ptr %p3
  %path = call ptr @c_sqlite3_value_text(ptr %patharg)
  %n = call i32 @c_sqlite3_value_bytes(ptr %patharg)
  %len = zext i32 %n to i64
  %short = icmp ult i32 %n, 4096
  %exists = icmp ne ptr %path, null
  %valid = and i1 %short, %exists
  br i1 %valid, label %check, label %fail
check:
  %size = call i64 @c_strlen(ptr %path)
  %full = icmp eq i64 %size, %len
  br i1 %full, label %copy, label %fail
copy:
  %local = alloca [4096 x i8]
  %total = add i64 %size, 1
  call void @llvm.memcpy.p0.p0.i64(ptr %local, ptr %path, i64 %total, i1 false)
  %data = call ptr @c_sqlite3_value_blob(ptr %dataarg)
  %bytes = call i32 @c_sqlite3_value_bytes(ptr %dataarg)
  %count = zext i32 %bytes to i64
  %mode = call i32 @c_sqlite3_value_int(ptr %modearg)
  %ok = call i1 @write_path(ptr %dir, ptr %local, ptr %data, i64 %count, i32 %mode)
  br i1 %ok, label %done, label %fail
fail:
  call void @c_sqlite3_result_error(ptr %ctx, ptr @err, i32 -1)
  br label %done
done:
  ret void
}

; Create the emptyDir subdirectory before forking any siblings.
define internal void @prepare_subdir(ptr %ctx, i32 %argc, ptr %args) {
entry:
  %base_arg = load ptr, ptr %args
  %base = call ptr @c_sqlite3_value_text(ptr %base_arg)
  %argp = getelementptr ptr, ptr %args, i32 1
  %arg = load ptr, ptr %argp
  %path = call ptr @c_sqlite3_value_text(ptr %arg)
  %len = call i32 @c_sqlite3_value_bytes(ptr %arg)
  %bounded = icmp ult i32 %len, 4096
  %rooted = icmp ne ptr %base, null
  %present = icmp ne ptr %path, null
  %valid = and i1 %present, %bounded
  %ready = and i1 %valid, %rooted
  br i1 %ready, label %check, label %fail
check:
  %size = call i64 @c_strlen(ptr %path)
  %bytes = zext i32 %len to i64
  %full = icmp eq i64 %size, %bytes
  br i1 %full, label %init, label %fail
init:
  %fd = call i32 @walk_directory(ptr %base, ptr %path, i1 true)
  %good = icmp sge i32 %fd, 0
  br i1 %good, label %success, label %fail
success:
  call i32 @c_close(i32 %fd)
  call void @c_sqlite3_result_int(ptr %ctx, i32 1)
  ret void
fail:
  ret void
}

; Resolve again inside the launcher's mount namespace. Pin every directory
; before descending, even when a sibling can already write the volume.
define i32 @walk_directory(ptr %base, ptr %path, i1 %create) {
entry:
  %size = call i64 @c_strlen(ptr %path)
  %bounded = icmp ult i64 %size, 4096
  br i1 %bounded, label %init, label %fail
init:
  %cursor = alloca ptr
  %local = alloca [4096 x i8]
  %total = add i64 %size, 1
  call void @llvm.memcpy.p0.p0.i64(ptr %local, ptr %path, i64 %total, i1 false)
  store ptr %local, ptr %cursor
  %nf = call i32 @c_O_NOFOLLOW()
  %directory = call i32 @c_O_DIRECTORY()
  %flags = or i32 %nf, %directory
  %root = call i32 @c_open(ptr %base, i32 %flags)
  br label %walk
walk:
  %dir = phi i32 [%root, %init], [%next, %descend]
  %open = icmp sge i32 %dir, 0
  br i1 %open, label %component, label %fail
component:
  %key = call ptr @c_strsep(ptr %cursor, ptr @slash)
  %end = icmp eq ptr %key, null
  br i1 %end, label %pin, label %validate
validate:
  %first = load i8, ptr %key
  %empty = icmp eq i8 %first, 0
  %a = call i32 @c_strcmp(ptr %key, ptr @single)
  %b = call i32 @c_strcmp(ptr %key, ptr @parent)
  %dot = icmp eq i32 %a, 0
  %up = icmp eq i32 %b, 0
  %bad = or i1 %up, %dot
  %invalid = or i1 %empty, %bad
  br i1 %invalid, label %close, label %check_create
check_create:
  br i1 %create, label %mkdir, label %descend
mkdir:
  call i32 @c_mkdirat(i32 %dir, ptr %key, i32 493)
  br label %descend
descend:
  %next = call i32 @c_openat(i32 %dir, ptr %key, i32 %flags, i32 0)
  call i32 @c_close(i32 %dir)
  br label %walk
pin:
  ret i32 %dir
close:
  call i32 @c_close(i32 %dir)
  br label %fail
fail:
  ret i32 -1
}
