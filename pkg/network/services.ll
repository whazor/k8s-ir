@init = private constant [32 x i8] c"INSERT INTO connected VALUES(1)\00"
@err = private constant [33 x i8] c"network reconciliation failed%s\0A\00"
@empty = private constant [1 x i8] c"\00"

; Each entry begins with the BPF key and value, in network byte order
; except the pool count. Keep IPs and resolved target ports paired by index,
; since Pods may advertise different numbers for the same named port.
; The trailing counter is private to the proxy and excluded from map data,
; comparisons and snapshot copies.
%route = type { i32, i32, i32, [64 x i32], [64 x i32], i32 }
@network_mode = external global i32
@service_fd = external global i32
@routes = external constant i8
@sync_slices = external constant i8
@slices = internal global ptr null
@loop = internal global ptr null
@current = internal global [4096 x %route] zeroinitializer
@next = internal global [4096 x %route] zeroinitializer
@listeners = internal global [4096 x ptr] zeroinitializer
; Use one 256-entry bank per Service port. Only touch banks in use.
@high = internal global i32 0
@query = internal global ptr null
declare ptr @transport_listen(ptr, ptr)
declare void @transport_close(ptr, ptr)
declare i1 @start_dns(ptr, ptr)
declare i1 @policy_sync(ptr)
declare void @llvm.memset.p0.i64(ptr, i8, i64, i1 immarg)
declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1 immarg)

define i1 @network_sync(ptr %db, ptr %base) {
  %mode = load i32, ptr @network_mode
  %off = icmp eq i32 %mode, 0
  br i1 %off, label %done, label %on
on:
  store ptr %base, ptr @loop
  %rc = call i32 @c_sqlite3_exec(ptr %db, ptr @init, ptr null, ptr null, ptr null)
  %rc2 = call i32 @c_sqlite3_prepare_v2(ptr %db, ptr @routes, i32 -1, ptr @query, ptr null)
  %rc3 = call i32 @c_sqlite3_prepare_v2(ptr %db, ptr @sync_slices, i32 -1, ptr @slices, ptr null)
  %first = or i32 %rc, %rc2
  %both = or i32 %first, %rc3
  %ok = icmp eq i32 %both, 0
  br i1 %ok, label %dns, label %fail
dns:
  %ready = call i1 @start_dns(ptr %db, ptr %base)
  ret i1 %ready
fail:
  ret i1 false
done:
  ret i1 true
}

define internal i32 @net_port(i32 %p) {
  %p16 = trunc i32 %p to i16
  %be = call i16 @c_htons(i16 %p16)
  %result = zext i16 %be to i32
  ret i32 %result
}

define internal void @endpoint(ptr %q) {
  %id = call i32 @c_sqlite3_column_int(ptr %q, i32 0)
  %port = call i32 @c_sqlite3_column_int(ptr %q, i32 1)
  %target = call i32 @c_sqlite3_column_int(ptr %q, i32 2)
  %slot = call i32 @c_sqlite3_column_int(ptr %q, i32 3)
  %ordinal = call i32 @c_sqlite3_column_int(ptr %q, i32 4)
  %bank = shl i32 %ordinal, 8
  %index = or i32 %bank, %id
  %valid = icmp ult i32 %index, 4096
  br i1 %valid, label %locate, label %done
locate:
  %bound = add i32 %index, 1
  %last = load i32, ptr @high
  %larger = icmp ugt i32 %bound, %last
  %top = select i1 %larger, i32 %bound, i32 %last
  store i32 %top, ptr @high
  %r = getelementptr %route, ptr @next, i32 %index
  %pool = getelementptr i32, ptr %r, i32 2
  %n = load i32, ptr %pool
  %room = icmp ult i32 %n, 64
  br i1 %room, label %append, label %done
append:
  %vip = or i32 %id, 170590208
  %ip = or i32 %slot, 170524672
  %v = call i32 @c_htonl(i32 %vip)
  %dest = call i32 @c_htonl(i32 %ip)
  %p = call i32 @net_port(i32 %port)
  %t = call i32 @net_port(i32 %target)
  %frontend = getelementptr i32, ptr %r, i32 1
  %backend = getelementptr %route, ptr %r, i32 0, i32 4, i32 %n
  %addr = getelementptr %route, ptr %r, i32 0, i32 3, i32 %n
  %more = add i32 %n, 1
  store i32 %v, ptr %r
  %flags = call i32 @c_sqlite3_column_int(ptr %q, i32 5)
  %keyport = or i32 %p, %flags
  store i32 %keyport, ptr %frontend
  store i32 %more, ptr %pool
  store i32 %t, ptr %backend
  store i32 %dest, ptr %addr
  br label %done
done:
  ret void
}

define internal i1 @apply(i32 %i, i32 %fd, i1 %deleting) {
  %old = getelementptr %route, ptr @current, i32 %i
  %new = getelementptr %route, ptr @next, i32 %i
  %oldip = load i32, ptr %old
  %newip = load i32, ptr %new
  %had = icmp ne i32 %oldip, 0
  %has = icmp ne i32 %newip, 0
  %cmp = call i32 @c_memcmp(ptr %old, ptr %new, i64 8)
  %rekey = icmp ne i32 %cmp, 0
  %remove = and i1 %had, %rekey
  %kernel = icmp sge i32 %fd, 0
  %listener = getelementptr ptr, ptr @listeners, i32 %i
  %prune = and i1 %remove, %deleting
  br i1 %prune, label %delete, label %check
check:
  %writing = xor i1 %deleting, true
  %needed = and i1 %has, %writing
  br i1 %needed, label %compare, label %done
compare:
  %diff = call i32 @c_memcmp(ptr %old, ptr %new, i64 ptrtoint (ptr getelementptr (%route, ptr null, i32 0, i32 5) to i64))
  %same = icmp eq i32 %diff, 0
  br i1 %same, label %done, label %publish
delete:
  br i1 %kernel, label %unmap, label %close
unmap:
  %rc = call i32 @c_bpf_map_delete_elem(i32 %fd, ptr %old)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %clear, label %fail
close:
  %l = load ptr, ptr %listener
  call void @transport_close(ptr %l, ptr %old)
  store ptr null, ptr %listener
  br label %clear
clear:
  call void @llvm.memset.p0.i64(ptr %old, i8 0, i64 ptrtoint (ptr getelementptr (%route, ptr null, i32 0, i32 5) to i64), i1 false)
  br label %done
publish:
  br i1 %kernel, label %map, label %proxy
map:
  %pool = getelementptr i32, ptr %new, i32 2
  %put = call i32 @c_bpf_map_update_elem(i32 %fd, ptr %new, ptr %pool, i64 0)
  %success = icmp eq i32 %put, 0
  br i1 %success, label %copy, label %fail
copy:
  call void @llvm.memcpy.p0.p0.i64(ptr %old, ptr %new, i64 ptrtoint (ptr getelementptr (%route, ptr null, i32 0, i32 5) to i64), i1 false)
  br label %done
proxy:
  call void @llvm.memcpy.p0.p0.i64(ptr %old, ptr %new, i64 ptrtoint (ptr getelementptr (%route, ptr null, i32 0, i32 5) to i64), i1 false)
  br i1 %rekey, label %bind, label %done
bind:
  %base = load ptr, ptr @loop
  %sock = call ptr @transport_listen(ptr %base, ptr %old)
  store ptr %sock, ptr %listener
  %bound = icmp ne ptr %sock, null
  br i1 %bound, label %done, label %retry
retry:
  call void @llvm.memset.p0.i64(ptr %old, i8 0, i64 ptrtoint (ptr getelementptr (%route, ptr null, i32 0, i32 5) to i64), i1 false)
  br label %fail
fail:
  ret i1 false
done:
  ret i1 true
}

; Recompute a snapshot after committed writes. Only changed entries cause
; map updates or listener changes. Existing TCP sessions stay on their peer.
define void @refresh_services(ptr %db) {
  %secure = call i1 @policy_sync(ptr %db)
  br i1 %secure, label %proceed, label %fail
proceed:
  %q = load ptr, ptr @query
  %disabled = icmp eq ptr %q, null
  br i1 %disabled, label %done, label %start
start:
  %sync = load ptr, ptr @slices
  %rc = call i32 @c_sqlite3_step(ptr %sync)
  call i32 @c_sqlite3_reset(ptr %sync)
  %written = icmp eq i32 %rc, 101
  br i1 %written, label %build, label %fail
build:
  %previous = load i32, ptr @high
  store i32 0, ptr @high
  %endptr = getelementptr %route, ptr null, i32 %previous
  %bytes = ptrtoint ptr %endptr to i64
  call void @llvm.memset.p0.i64(ptr @next, i8 0, i64 %bytes, i1 false)
  br label %scan
scan:
  %step = call i32 @c_sqlite3_step(ptr %q)
  %row = icmp eq i32 %step, 100
  br i1 %row, label %read, label %end
read:
  call void @endpoint(ptr %q)
  br label %scan
end:
  call i32 @c_sqlite3_reset(ptr %q)
  %ok = icmp eq i32 %step, 101
  %fd = load i32, ptr @service_fd
  %current = load i32, ptr @high
  %grew = icmp ugt i32 %current, %previous
  %limit = select i1 %grew, i32 %current, i32 %previous
  store i32 %limit, ptr @high
  br i1 %ok, label %begin, label %fail
begin:
  %inactive = icmp eq i32 %limit, 0
  br i1 %inactive, label %done, label %pass
pass:
  ; Remove stale keys before binding any that moved between banks.
  %deleting = phi i1 [true, %begin], [false, %again]
  br label %each
each:
  %i = phi i32 [2, %pass], [%next, %advance]
  %applied = call i1 @apply(i32 %i, i32 %fd, i1 %deleting)
  br i1 %applied, label %advance, label %fail
advance:
  %next = add i32 %i, 1
  %more = icmp ult i32 %next, %limit
  br i1 %more, label %each, label %again
again:
  br i1 %deleting, label %pass, label %complete
complete:
  store i32 %current, ptr @high
  br label %done
fail:
  call i32 @c_dprintf(i32 2, ptr @err, ptr @empty)
  br label %done
done:
  ret void
}
