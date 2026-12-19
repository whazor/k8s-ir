target datalayout = "e-m:e-p:64:64-i64:64-i128:128-n32:64-S128"
target triple = "bpfel"
declare void @set_peer(ptr, i32, i32)
declare ptr @lookup_service(ptr)
declare i32 @random_u32()

; Values are immutable snapshots. One random backend per TCP connection.
define i32 @redirect_tcp(ptr %ctx, i32 %protocol) alwaysinline {
  %tcp = icmp eq i32 %protocol, 6
  br i1 %tcp, label %lookup, label %allow
lookup:
  %pool = call ptr @lookup_service(ptr %ctx)
  %match = icmp ne ptr %pool, null
  br i1 %match, label %check, label %allow
check:
  %size = load i32, ptr %pool
  %valid = icmp ne i32 %size, 0
  br i1 %valid, label %select, label %deny
select:
  %random = call i32 @random_u32()
  %which = urem i32 %random, %size
  %slot = and i32 %which, 63
  %offset = add nuw i32 %slot, 1
  %ip_ptr = getelementptr i32, ptr %pool, i32 %offset
  %ip = load i32, ptr %ip_ptr
  %port_ptr = getelementptr i32, ptr %ip_ptr, i32 64
  %port = load i32, ptr %port_ptr
  call void @set_peer(ptr %ctx, i32 %ip, i32 %port)
  br label %allow
allow:
  ret i32 1
deny:
  ret i32 0
}
