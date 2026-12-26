declare i1 @dns_intercept(ptr, i32, ptr, i32)
declare i1 @dns_permitted(i32, ptr, i32, i32)
@lookup = external constant i8
@resolver = internal global ptr null
declare void @network_address(ptr, i64, i32, i32)

; libevent parses UDP requests. Serve the cluster
; zone over UDP and TCP on the private bridge only.
define i1 @start_dns(ptr %db, ptr %loop) {
  %rc = call i32 @c_sqlite3_prepare_v2(ptr %db, ptr @lookup, i32 -1, ptr @resolver, ptr null)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %open, label %fail
open:
  %af = call i32 @c_AF_INET()
  %udp = call i32 @c_SOCK_DGRAM()
  %nb = call i32 @c_SOCK_NONBLOCK()
  %ce = call i32 @c_SOCK_CLOEXEC()
  %a = or i32 %nb, %ce
  %flags = or i32 %udp, %a
  %fd = call i32 @c_socket(i32 %af, i32 %flags, i32 0)
  %n = call i64 @c_size_sockaddr_in()
  %dst = alloca i8, i64 %n, align 16
  %ip = call i32 @c_htonl(i32 170524673)
  %port = call i16 @c_htons(i16 53)
  %p = zext i16 %port to i32
  call void @network_address(ptr %dst, i64 %n, i32 %ip, i32 %p)
  %len = trunc i64 %n to i32
  %result = call i32 @c_bind(i32 %fd, ptr %dst, i32 %len)
  %bound = icmp eq i32 %result, 0
  br i1 %bound, label %start, label %fail
start:
  %server = call ptr @c_evdns_add_server_port_with_base(ptr %loop, i32 %fd, i32 0, ptr @answer, ptr null)
  %ready = icmp ne ptr %server, null
  %close = call i32 @c_LEV_OPT_CLOSE_ON_FREE()
  %cloexec = call i32 @c_LEV_OPT_CLOSE_ON_EXEC()
  %opts = or i32 %close, %cloexec
  %listener = call ptr @c_evconnlistener_new_bind(ptr %loop, ptr @dns_accept, ptr null, i32 %opts, i32 64, ptr %dst, i32 %len)
  %tcp_ready = icmp ne ptr %listener, null
  %both = and i1 %ready, %tcp_ready
  ret i1 %both
fail:
  ret i1 false
}

define internal void @answer(ptr %request, ptr %unused) {
  %np = call ptr @c_evdns_server_request_nquestions(ptr %request)
  %count = load i32, ptr %np
  %single = icmp eq i32 %count, 1
  br i1 %single, label %question, label %invalid
question:
  %qp = call ptr @c_evdns_server_request_questions(ptr %request)
  %list = load ptr, ptr %qp
  %q = load ptr, ptr %list
  %classp = call ptr @c_evdns_server_question_class(ptr %q)
  %class = load i32, ptr %classp
  %inet = call i32 @c_EVDNS_CLASS_INET()
  %valid = icmp eq i32 %class, %inet
  br i1 %valid, label %source, label %invalid
source:
  %n = call i64 @c_size_sockaddr_in()
  %len = trunc i64 %n to i32
  %src = alloca i8, i64 %n, align 16
  %bytes = call i32 @c_evdns_server_request_get_requesting_addr(ptr %request, ptr %src, i32 %len)
  %got = icmp eq i32 %bytes, %len
  br i1 %got, label %query, label %invalid
query:
  %addr = call ptr @c_sockaddr_in_sin_addr(ptr %src)
  %ip = load i32, ptr %addr
  %slot = lshr i32 %ip, 24
  %name = call ptr @c_evdns_server_question_name(ptr %q)
  %st = load ptr, ptr @resolver
  call i32 @c_sqlite3_bind_text(ptr %st, i32 1, ptr %name, i32 -1, ptr null)
  call i32 @c_sqlite3_bind_int(ptr %st, i32 2, i32 %slot)
  %aa = call i32 @c_EVDNS_FLAGS_AA()
  call void @c_evdns_server_request_set_flags(ptr %request, i32 %aa)
  %typep = call ptr @c_evdns_server_question_type(ptr %q)
  %type = load i32, ptr %typep
  call i32 @c_sqlite3_bind_int(ptr %st, i32 3, i32 %type)
  %handled = call i1 @dns_intercept(ptr %request, i32 %slot, ptr %name, i32 %type)
  br i1 %handled, label %answered, label %local
answered:
  call i32 @c_sqlite3_clear_bindings(ptr %st)
  ret void
local:
  %section = call i32 @c_EVDNS_ANSWER_SECTION()
  %data = alloca [261 x i8]
  br label %step
step:
  %seen = phi i1 [false, %local], [true, %record]
  %result = call i32 @c_sqlite3_step(ptr %st)
  switch i32 %result, label %error [i32 100, label %found i32 101, label %finish]
found:
  %kind = call i32 @c_sqlite3_column_int(ptr %st, i32 1)
  %matches = icmp eq i32 %type, %kind
  %alias = icmp eq i32 %kind, 5
  %wanted = or i1 %matches, %alias
  br i1 %wanted, label %payload, label %ok
payload:
  %size = call i32 @rdata(ptr %st, i32 %kind, ptr %data)
  %sane = icmp ugt i32 %size, 0
  br i1 %sane, label %record, label %error
record:
  %rc = call i32 @c_evdns_server_request_add_reply(ptr %request, i32 %section, ptr %name, i32 %kind, i32 %inet, i32 5, i32 %size, i32 0, ptr %data)
  %added = icmp eq i32 %rc, 0
  br i1 %added, label %step, label %error
finish:
  br i1 %seen, label %ok, label %missing
ok:
  br label %reset
invalid:
  %format = call i32 @c_DNS_ERR_FORMAT()
  br label %respond
missing:
  %nx = call i32 @c_DNS_ERR_NOTEXIST()
  br label %reset
error:
  %failure = call i32 @c_DNS_ERR_SERVERFAILED()
  br label %reset
reset:
  %answer_code = phi i32 [0, %ok], [%nx, %missing], [%failure, %error]
  call i32 @c_sqlite3_reset(ptr %st)
  call i32 @c_sqlite3_clear_bindings(ptr %st)
  br label %respond
respond:
  %code = phi i32 [%answer_code, %reset], [%format, %invalid]
  call i32 @c_evdns_server_request_respond(ptr %request, i32 %code)
  ret void
}

; TCP DNS uses a two-byte length prefix. Parse a single uncompressed
; question and reuse the UDP resolver's prepared statement. Do not copy
; additional records or EDNS options into the authoritative answer.
@rr_header = private constant [12 x i8] c"\C0\0C\00\01\00\01\00\00\00\05\00\04"
declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1 immarg)

define internal void @dns_accept(ptr %listener, i32 %fd, ptr %peer, i32 %length, ptr %unused) {
  %loop = call ptr @c_evconnlistener_get_base(ptr %listener)
  %flags = call i32 @c_BEV_OPT_CLOSE_ON_FREE()
  %bev = call ptr @c_bufferevent_socket_new(ptr %loop, i32 %fd, i32 %flags)
  %ok = icmp ne ptr %bev, null
  br i1 %ok, label %init, label %reject
reject:
  call i32 @c_close(i32 %fd)
  ret void
init:
  %ip_ptr = call ptr @c_sockaddr_in_sin_addr(ptr %peer)
  %ip = load i32, ptr %ip_ptr
  %slot = lshr i32 %ip, 24
  %arg = inttoptr i32 %slot to ptr
  %ts = call i64 @c_size_timeval()
  %timeout = alloca i8, i64 %ts, align 16
  %sec = call ptr @c_timeval_tv_sec(ptr %timeout)
  %usec = call ptr @c_timeval_tv_usec(ptr %timeout)
  store i64 5, ptr %sec
  store i64 0, ptr %usec
  call i32 @c_bufferevent_set_timeouts(ptr %bev, ptr %timeout, ptr %timeout)
  call void @c_bufferevent_setcb(ptr %bev, ptr @dns_read, ptr null, ptr @dns_close, ptr %arg)
  %read = call i32 @c_EV_READ()
  %mask = trunc i32 %read to i16
  call void @c_bufferevent_setwatermark(ptr %bev, i16 %mask, i64 2, i64 8192)
  call i32 @c_bufferevent_enable(ptr %bev, i16 %mask)
  ret void
}

define internal void @dns_close(ptr %bev, i16 %what, ptr %unused) {
  call void @c_bufferevent_free(ptr %bev)
  ret void
}

define internal void @dns_read(ptr %bev, ptr %arg) {
  %in = call ptr @c_bufferevent_get_input(ptr %bev)
  %out = call ptr @c_bufferevent_get_output(ptr %bev)
  %slot = ptrtoint ptr %arg to i32
  %name = alloca [256 x i8]
  %reply = alloca [65536 x i8]
  br label %frame
frame:
  %have = call i64 @c_evbuffer_get_length(ptr %in)
  %prefix = icmp uge i64 %have, 2
  br i1 %prefix, label %length, label %done
length:
  %buf = call ptr @c_evbuffer_pullup(ptr %in, i64 -1)
  %present = icmp ne ptr %buf, null
  br i1 %present, label %size, label %bad
size:
  %lenbe = load i16, ptr %buf, align 1
  %len = call i16 @c_ntohs(i16 %lenbe)
  %wide = zext i16 %len to i64
  %end = add i64 %wide, 2
  %range = sub i64 %wide, 17
  %valid = icmp ule i64 %range, 4079
  br i1 %valid, label %wait, label %bad
wait:
  %full = icmp uge i64 %have, %end
  br i1 %full, label %header, label %done
header:
  %flagp = getelementptr i8, ptr %buf, i64 4
  %flags = load i8, ptr %flagp
  %masked = and i8 %flags, -8
  %normal = icmp eq i8 %masked, 0
  %qdp = getelementptr i8, ptr %buf, i64 6
  %qd = load i16, ptr %qdp, align 1
  %single = icmp eq i16 %qd, 256
  %query = and i1 %normal, %single
  br i1 %query, label %label, label %bad
label:
  %at = phi i64 [14, %header], [%next, %copy]
  %pos = phi i64 [0, %header], [%more, %copy]
  %lp = getelementptr i8, ptr %buf, i64 %at
  %raw = load i8, ptr %lp
  %count = zext i8 %raw to i64
  %start = add i64 %at, 1
  %next = add i64 %start, %count
  %last = add i64 %pos, %count
  %more = add i64 %last, 1
  %stop = icmp eq i64 %count, 0
  br i1 %stop, label %question, label %check
check:
  %room = icmp ult i64 %next, %end
  %short = icmp ule i64 %count, 63
  %fits = icmp ule i64 %more, 254
  %space = and i1 %room, %short
  %safe = and i1 %space, %fits
  br i1 %safe, label %copy, label %bad
copy:
  %from = getelementptr i8, ptr %buf, i64 %start
  %to = getelementptr i8, ptr %name, i64 %pos
  call void @llvm.memcpy.p0.p0.i64(ptr %to, ptr %from, i64 %count, i1 false)
  %dot = getelementptr i8, ptr %name, i64 %last
  store i8 46, ptr %dot
  br label %label
question:
  %qend = add i64 %start, 4
  %within = icmp ule i64 %qend, %end
  %nonempty = icmp ne i64 %pos, 0
  %complete = and i1 %within, %nonempty
  br i1 %complete, label %resolve, label %bad
resolve:
  %n = sub i64 %pos, 1
  %n32 = trunc i64 %n to i32
  %allowed_name = call i1 @dns_permitted(i32 %slot, ptr %name, i32 %n32, i32 6)
  br i1 %allowed_name, label %permitted, label %bad
permitted:
  %qtype = getelementptr i8, ptr %buf, i64 %start
  %rawtype = load i16, ptr %qtype, align 1
  %type16 = call i16 @c_ntohs(i16 %rawtype)
  %type = zext i16 %type16 to i32
  %qclass = getelementptr i8, ptr %qtype, i64 2
  %rawclass = load i16, ptr %qclass, align 1
  %inet = icmp eq i16 %rawclass, 256
  call void @llvm.memcpy.p0.p0.i64(ptr %reply, ptr %buf, i64 %qend, i1 false)
  %zero = getelementptr i8, ptr %reply, i64 10
  store i32 0, ptr %zero, align 1
  %st = load ptr, ptr @resolver
  call i32 @c_sqlite3_bind_text(ptr %st, i32 1, ptr %name, i32 %n32, ptr null)
  call i32 @c_sqlite3_bind_int(ptr %st, i32 2, i32 %slot)
  call i32 @c_sqlite3_bind_int(ptr %st, i32 3, i32 %type)
  br label %step
step:
  %answers = phi i16 [0, %permitted], [%inc, %record]
  %cursor = phi i64 [%qend, %permitted], [%advance, %record]
  %rc = call i32 @c_sqlite3_step(ptr %st)
  %row = icmp eq i32 %rc, 100
  %allowed = icmp ule i64 %cursor, 65263
  %write = and i1 %row, %inet
  %add = and i1 %write, %allowed
  br i1 %add, label %consider, label %send
consider:
  %kind = call i32 @c_sqlite3_column_int(ptr %st, i32 1)
  %matches = icmp eq i32 %type, %kind
  %alias = icmp eq i32 %kind, 5
  %wanted = or i1 %matches, %alias
  br i1 %wanted, label %payload, label %send
payload:
  %item = getelementptr i8, ptr %reply, i64 %cursor
  %data = getelementptr i8, ptr %item, i64 12
  %bytes = call i32 @rdata(ptr %st, i32 %kind, ptr %data)
  %sane = icmp ugt i32 %bytes, 0
  br i1 %sane, label %record, label %send
record:
  call void @llvm.memcpy.p0.p0.i64(ptr %item, ptr @rr_header, i64 12, i1 false)
  %typ = getelementptr i8, ptr %item, i64 2
  %kind16 = trunc i32 %kind to i16
  %kindbe = call i16 @c_htons(i16 %kind16)
  store i16 %kindbe, ptr %typ, align 1
  %rdlen = getelementptr i8, ptr %item, i64 10
  %bytes16 = trunc i32 %bytes to i16
  %bytesbe = call i16 @c_htons(i16 %bytes16)
  store i16 %bytesbe, ptr %rdlen, align 1
  %bytes64 = zext i32 %bytes to i64
  %rrsize = add i64 %bytes64, 12
  %advance = add i64 %cursor, %rrsize
  %inc = add i16 %answers, 1
  br label %step
send:
  call i32 @c_sqlite3_reset(ptr %st)
  call i32 @c_sqlite3_clear_bindings(ptr %st)
  %rd = and i8 %flags, 1
  %auth = or i8 %rd, -124
  %flagout = getelementptr i8, ptr %reply, i64 4
  store i8 %auth, ptr %flagout
  %empty = icmp eq i16 %answers, 0
  %finished = icmp eq i32 %rc, 101
  %missing = and i1 %empty, %finished
  %code = select i1 %missing, i8 3, i8 0
  %rcode = getelementptr i8, ptr %reply, i64 5
  store i8 %code, ptr %rcode
  %anp = getelementptr i8, ptr %reply, i64 8
  %an = call i16 @c_htons(i16 %answers)
  store i16 %an, ptr %anp, align 1
  %shortlen = trunc i64 %cursor to i16
  %body = sub i16 %shortlen, 2
  %bodybe = call i16 @c_htons(i16 %body)
  store i16 %bodybe, ptr %reply, align 1
  %queued = call i64 @c_evbuffer_get_length(ptr %out)
  %bounded = icmp ult i64 %queued, 65536
  br i1 %bounded, label %enqueue, label %bad
enqueue:
  call i32 @c_evbuffer_add(ptr %out, ptr %reply, i64 %cursor)
  call i32 @c_evbuffer_drain(ptr %in, i64 %end)
  br label %frame
bad:
  call void @c_bufferevent_free(ptr %bev)
  ret void
done:
  ret void
}

; Encode a single resource record payload for either transport. Domain
; names here are API data, never pointers into an incoming DNS packet.
; The caller supplies 261 bytes for the SRV prefix and a 255-byte name.
define internal i32 @rdata(ptr %st, i32 %type, ptr %out) {
  switch i32 %type, label %domain [i32 1, label %address i32 28, label %aaaa]
aaaa:
  %encoded = call i32 @c_sqlite3_column_int(ptr %st, i32 0)
  %svc = icmp uge i32 %encoded, 170590208
  %prefix6 = select i1 %svc, i16 17405, i16 17149
  store i128 0, ptr %out, align 1
  store i16 %prefix6, ptr %out, align 1
  %tail6 = getelementptr i8, ptr %out, i32 15
  %slot6 = trunc i32 %encoded to i8
  store i8 %slot6, ptr %tail6
  ret i32 16
address:
  %host = call i32 @c_sqlite3_column_int(ptr %st, i32 0)
  %net = call i32 @c_htonl(i32 %host)
  store i32 %net, ptr %out, align 1
  ret i32 4
domain:
  %name = call ptr @c_sqlite3_column_text(ptr %st, i32 2)
  %len = call i32 @c_sqlite3_column_bytes(ptr %st, i32 2)
  %bound = sub i32 %len, 1
  %ok = icmp ult i32 %bound, 253
  br i1 %ok, label %kind, label %bad
kind:
  %service = icmp eq i32 %type, 33
  br i1 %service, label %srv, label %encode
srv:
  %port = call i32 @c_sqlite3_column_int(ptr %st, i32 3)
  %p = trunc i32 %port to i16
  %be = call i16 @c_htons(i16 %p)
  ; A zero weight removes every endpoint from some clients' selection pools.
  store i16 0, ptr %out, align 1
  %weight_ptr = getelementptr i8, ptr %out, i32 2
  %weight = call i16 @c_htons(i16 100)
  store i16 %weight, ptr %weight_ptr, align 1
  %port_ptr = getelementptr i8, ptr %out, i32 4
  store i16 %be, ptr %port_ptr, align 1
  br label %encode
encode:
  %prefix = phi i32 [6, %srv], [0, %kind]
  %dst = getelementptr i8, ptr %out, i32 %prefix
  br label %scan
scan:
  %i = phi i32 [0, %encode], [%next, %advance]
  %first = phi i32 [0, %encode], [%begin, %advance]
  %src = getelementptr i8, ptr %name, i32 %i
  %ch = load i8, ptr %src
  %end = icmp eq i32 %i, %len
  %dot = icmp eq i8 %ch, 46
  %delimiter = or i1 %end, %dot
  %pos = add i32 %i, 1
  %cell = getelementptr i8, ptr %dst, i32 %pos
  br i1 %delimiter, label %complete, label %copy
copy:
  store i8 %ch, ptr %cell
  br label %advance
complete:
  %width = sub i32 %i, %first
  %minus = sub i32 %width, 1
  %valid = icmp ult i32 %minus, 63
  br i1 %valid, label %write, label %bad
write:
  %leading = getelementptr i8, ptr %dst, i32 %first
  %size = trunc i32 %width to i8
  store i8 %size, ptr %leading
  br i1 %end, label %finish, label %advance
advance:
  %begin = phi i32 [%pos, %write], [%first, %copy]
  %next = add i32 %i, 1
  br label %scan
finish:
  store i8 0, ptr %cell
  %wire = add i32 %len, 2
  %total = add i32 %wire, %prefix
  ret i32 %total
bad:
  ret i32 0
}
