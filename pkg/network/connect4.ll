; SPDX-License-Identifier: Apache-2.0 OR GPL-2.0-only
target datalayout = "e-m:e-p:64:64-i64:64-i128:128-n32:64-S128"
target triple = "bpfel"
declare void @set_peer(ptr, i32, i32)
declare i32 @enforce(ptr)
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
  %verdict = call i32 @enforce(ptr %ctx)
  ret i32 %verdict
deny:
  ret i32 0
}

; Host-order key shared with the userspace policy compiler (policy/wire.h).
; Exact port decisions, including explicit denies, override port zero.
declare ptr @lookup_policy(ptr)
declare void @redirect_gateway(ptr, i32)
define i32 @policy_decide(ptr %ctx, i32 %src, i32 %dst, i32 %port, i32 %proto) alwaysinline {
entry:
  %key = alloca [4 x i32], align 4
  %d = getelementptr i32, ptr %key, i32 1
  %p = getelementptr i32, ptr %key, i32 2
  %protocol = getelementptr i32, ptr %key, i32 3
  store i32 %src, ptr %key
  store i32 %dst, ptr %d
  store i32 %port, ptr %p
  store i32 %proto, ptr %protocol
  %exact = call ptr @lookup_policy(ptr %key)
  %match = icmp ne ptr %exact, null
  br i1 %match, label %apply, label %fallback
fallback:
  store i32 0, ptr %p
  %wild = call ptr @lookup_policy(ptr %key)
  %present = icmp ne ptr %wild, null
  br i1 %present, label %apply, label %deny
apply:
  %rule = phi ptr [%exact, %entry], [%wild, %fallback]
  %action = load i32, ptr %rule
  switch i32 %action, label %deny [i32 1, label %allow i32 2, label %inspect]
inspect:
  %tcp = icmp eq i32 %proto, 6
  br i1 %tcp, label %gateway, label %deny
gateway:
  %ptr = getelementptr i32, ptr %rule, i32 1
  %proxy = load i32, ptr %ptr
  call void @redirect_gateway(ptr %ctx, i32 %proxy)
  br label %allow
allow:
  ret i32 1
deny:
  ret i32 0
}
