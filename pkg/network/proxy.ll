; User-space fallback. A connection owns two bufferevents. Their callbacks
; share an EOF bitmask and stop reading while the other output is full.

@nodelay = private constant i32 1

declare void @llvm.memset.p0.i64(ptr, i8, i64, i1 immarg)

define void @network_address(ptr %sa, i64 %size, i32 %ip, i32 %port) {
  call void @llvm.memset.p0.i64(ptr %sa, i8 0, i64 %size, i1 false)
  %family = call ptr @c_sockaddr_in_sin_family(ptr %sa)
  %inet = call i32 @c_AF_INET()
  %af = trunc i32 %inet to i16
  store i16 %af, ptr %family
  %addr = call ptr @c_sockaddr_in_sin_addr(ptr %sa)
  store i32 %ip, ptr %addr
  %p = call ptr @c_sockaddr_in_sin_port(ptr %sa)
  %p16 = trunc i32 %port to i16
  store i16 %p16, ptr %p
  ret void
}

define ptr @proxy_listen(ptr %base, ptr %route) {
  %n = call i64 @c_size_sockaddr_in()
  %len = trunc i64 %n to i32
  %sa = alloca i8, i64 %n, align 16
  %ip = load i32, ptr %route
  %pp = getelementptr i32, ptr %route, i32 1
  %port = load i32, ptr %pp
  call void @network_address(ptr %sa, i64 %n, i32 %ip, i32 %port)
  %a = call i32 @c_LEV_OPT_CLOSE_ON_FREE()
  %b = call i32 @c_LEV_OPT_REUSEABLE()
  %c = call i32 @c_LEV_OPT_CLOSE_ON_EXEC()
  %ab = or i32 %a, %b
  %flags = or i32 %ab, %c
  %listener = call ptr @c_evconnlistener_new_bind(ptr %base, ptr @accept_tcp, ptr %route, i32 %flags, i32 128, ptr %sa, i32 %len)
  ret ptr %listener
}

define internal void @accept_tcp(ptr %listener, i32 %fd, ptr %remote, i32 %length, ptr %route) {
  %base = call ptr @c_evconnlistener_get_base(ptr %listener)
  ; Cursor follows the key, count and two parallel 64-entry arrays.
  %cursor = getelementptr i32, ptr %route, i32 131
  %seq = load i32, ptr %cursor
  %next = add i32 %seq, 1
  store i32 %next, ptr %cursor
  %np = getelementptr i32, ptr %route, i32 2
  %count = load i32, ptr %np
  %which = urem i32 %seq, %count
  %offset = add i32 %which, 3
  %dest = getelementptr i32, ptr %route, i32 %offset
  %ip = load i32, ptr %dest
  %pp = getelementptr i32, ptr %dest, i32 64
  %port = load i32, ptr %pp
  %n = call i64 @c_size_sockaddr_in()
  %len = trunc i64 %n to i32
  %sa = alloca i8, i64 %n, align 16
  call void @network_address(ptr %sa, i64 %n, i32 %ip, i32 %port)
  call void @relay_tcp(ptr %base, i32 %fd, i32 -1, ptr %sa, i32 %len)
  ret void
}

; An optional upstream socket can belong to a separate network namespace.
define void @relay_tcp(ptr %base, i32 %fd, i32 %upstream, ptr %sa, i32 %len) {
  %flags = call i32 @c_BEV_OPT_CLOSE_ON_FREE()
  %pair = call ptr @c_calloc(i64 1, i64 24)
  %oom = icmp eq ptr %pair, null
  br i1 %oom, label %drop, label %front
front:
  %a = call ptr @c_bufferevent_socket_new(ptr %base, i32 %fd, i32 %flags)
  %no_a = icmp eq ptr %a, null
  br i1 %no_a, label %drop, label %back
back:
  %b = call ptr @c_bufferevent_socket_new(ptr %base, i32 %upstream, i32 %flags)
  %no_b = icmp eq ptr %b, null
  br i1 %no_b, label %release, label %connect
connect:
  %rc = call i32 @c_bufferevent_socket_connect(ptr %b, ptr %sa, i32 %len)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %start, label %failed
start:
  %second = getelementptr ptr, ptr %pair, i32 1
  store ptr %a, ptr %pair
  store ptr %b, ptr %second
  call void @arm(ptr %a, ptr %pair)
  call void @arm(ptr %b, ptr %pair)
  ret void
failed:
  call void @c_bufferevent_free(ptr %b)
  br label %release
release:
  call i32 @c_close(i32 %upstream)
  call void @c_bufferevent_free(ptr %a)
  call void @c_free(ptr %pair)
  ret void
drop:
  call i32 @c_close(i32 %upstream)
  call i32 @c_close(i32 %fd)
  call void @c_free(ptr %pair)
  ret void
}

define internal void @arm(ptr %bev, ptr %pair) {
  ; Both sockets exist after bufferevent_socket_connect. Forward split
  ; writes without waiting for the peer's delayed ACK on either leg.
  %fd = call i32 @c_bufferevent_getfd(ptr %bev)
  %tcp = call i32 @c_IPPROTO_TCP()
  %option = call i32 @c_TCP_NODELAY()
  call i32 @c_setsockopt(i32 %fd, i32 %tcp, i32 %option, ptr @nodelay, i32 4)
  %r = call i32 @c_EV_READ()
  %read = trunc i32 %r to i16
  call void @c_bufferevent_setwatermark(ptr %bev, i16 %read, i64 0, i64 65536)
  call void @c_bufferevent_setcb(ptr %bev, ptr @pump, ptr @drained, ptr @event, ptr %pair)
  call i32 @c_bufferevent_enable(ptr %bev, i16 %read)
  ret void
}

define internal ptr @peer(ptr %bev, ptr %pair) {
  %a = load ptr, ptr %pair
  %front = icmp eq ptr %a, %bev
  %index = zext i1 %front to i32
  %slot = getelementptr ptr, ptr %pair, i32 %index
  %other = load ptr, ptr %slot
  ret ptr %other
}

define internal void @pump(ptr %src, ptr %pair) {
  %dst = call ptr @peer(ptr %src, ptr %pair)
  %input = call ptr @c_bufferevent_get_input(ptr %src)
  %output = call ptr @c_bufferevent_get_output(ptr %dst)
  call i32 @c_evbuffer_add_buffer(ptr %output, ptr %input)
  %n = call i64 @c_evbuffer_get_length(ptr %output)
  %full = icmp uge i64 %n, 65536
  br i1 %full, label %pause, label %done
pause:
  %r = call i32 @c_EV_READ()
  %read = trunc i32 %r to i16
  call i32 @c_bufferevent_disable(ptr %src, i16 %read)
  br label %done
done:
  ret void
}

define internal void @drained(ptr %dst, ptr %pair) {
  %src = call ptr @peer(ptr %dst, ptr %pair)
  %a = load ptr, ptr %pair
  %front = icmp eq ptr %a, %src
  %mask = select i1 %front, i32 1, i32 2
  %flags = getelementptr ptr, ptr %pair, i32 2
  %state = load i32, ptr %flags
  %bit = and i32 %state, %mask
  %closed = icmp ne i32 %bit, 0
  br i1 %closed, label %finish, label %resume
resume:
  %r = call i32 @c_EV_READ()
  %read = trunc i32 %r to i16
  call i32 @c_bufferevent_enable(ptr %src, i16 %read)
  ret void
finish:
  %fd = call i32 @c_bufferevent_getfd(ptr %dst)
  %wr = call i32 @c_SHUT_WR()
  call i32 @c_shutdown(i32 %fd, i32 %wr)
  %sent = shl i32 %mask, 2
  %new = or i32 %state, %sent
  store i32 %new, ptr %flags
  %complete = icmp eq i32 %new, 15
  br i1 %complete, label %free, label %done
free:
  call void @dispose(ptr %src, ptr %dst, ptr %pair)
  br label %done
done:
  ret void
}

define internal void @dispose(ptr %a, ptr %b, ptr %pair) {
  call void @c_bufferevent_free(ptr %a)
  call void @c_bufferevent_free(ptr %b)
  call void @c_free(ptr %pair)
  ret void
}

define internal void @event(ptr %src, i16 %events, ptr %pair) {
  %c = call i32 @c_BEV_EVENT_CONNECTED()
  %bits = zext i16 %events to i32
  %connected = icmp eq i32 %bits, %c
  br i1 %connected, label %done, label %end
end:
  %dst = call ptr @peer(ptr %src, ptr %pair)
  %e = call i32 @c_BEV_EVENT_EOF()
  %eof = and i32 %bits, %e
  %normal = icmp ne i32 %eof, 0
  br i1 %normal, label %flush, label %abort
flush:
  call void @pump(ptr %src, ptr %pair)
  %a = load ptr, ptr %pair
  %front = icmp eq ptr %a, %src
  %mask = select i1 %front, i32 1, i32 2
  %flags = getelementptr ptr, ptr %pair, i32 2
  %state = load i32, ptr %flags
  %new = or i32 %state, %mask
  store i32 %new, ptr %flags
  %buf = call ptr @c_bufferevent_get_output(ptr %dst)
  %n = call i64 @c_evbuffer_get_length(ptr %buf)
  %empty = icmp eq i64 %n, 0
  br i1 %empty, label %finish, label %done
finish:
  call void @drained(ptr %dst, ptr %pair)
  ret void
abort:
  call void @dispose(ptr %src, ptr %dst, ptr %pair)
  br label %done
done:
  ret void
}
