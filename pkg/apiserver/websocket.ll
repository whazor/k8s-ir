@upgrade = private constant [8 x i8] c"Upgrade\00"
@connection = private constant [11 x i8] c"Connection\00"
@ws = private constant [10 x i8] c"websocket\00"
@key = private constant [18 x i8] c"Sec-WebSocket-Key\00"
@accept = private constant [21 x i8] c"Sec-WebSocket-Accept\00"
@protocol = private constant [23 x i8] c"Sec-WebSocket-Protocol\00"
@guid = private constant [37 x i8] c"258EAFA5-E914-47DA-95CA-C5AB0DC85B11\00"
@logs = private constant [14 x i8] c"binary.k8s.io\00"
@v1 = private constant [15 x i8] c"channel.k8s.io\00"
@v4 = private constant [18 x i8] c"v4.channel.k8s.io\00"
@v5 = private constant [18 x i8] c"v5.channel.k8s.io\00"
@switching = private constant [20 x i8] c"Switching Protocols\00"

declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1 immarg)
@close = private constant [4 x i8] c"\88\02\03\E8"

; Validate upgrades before starting a process or returning a log frame.
; Returns -1 for a malformed request, 0 for HTTP, or the negotiated channel.
define i32 @websocket(ptr %req, i1 %exec) {
  %headers = call ptr @c_evhttp_request_get_input_headers(ptr %req)
  %u = call ptr @c_evhttp_find_header(ptr %headers, ptr @upgrade)
  %none = icmp eq ptr %u, null
  br i1 %none, label %ordinary, label %check
ordinary:
  ret i32 0
check:
  %diff = call i32 @c_strcasecmp(ptr %u, ptr @ws)
  %same = icmp eq i32 %diff, 0
  %k = call ptr @c_evhttp_find_header(ptr %headers, ptr @key)
  %p = call ptr @c_evhttp_find_header(ptr %headers, ptr @protocol)
  %has_key = icmp ne ptr %k, null
  %has_protocol = icmp ne ptr %p, null
  %both = and i1 %has_key, %has_protocol
  %ok = and i1 %both, %same
  br i1 %ok, label %validate, label %bad
validate:
  %length = call i64 @c_strlen(ptr %k)
  %size = icmp eq i64 %length, 24
  br i1 %size, label %select, label %bad
select:
  br i1 %exec, label %channels, label %binary
binary:
  %a = call i32 @c_strcmp(ptr %p, ptr @logs)
  %binary_ok = icmp eq i32 %a, 0
  %log_code = select i1 %binary_ok, i32 2, i32 -1
  ret i32 %log_code
channels:
  %b = call i32 @c_strcmp(ptr %p, ptr @v1)
  %c = call i32 @c_strcmp(ptr %p, ptr @v4)
  %d = call i32 @c_strcmp(ptr %p, ptr @v5)
  %one = icmp eq i32 %b, 0
  %four = icmp eq i32 %c, 0
  %five = icmp eq i32 %d, 0
  %x = select i1 %one, i32 1, i32 -1
  %y = select i1 %four, i32 4, i32 %x
  %code = select i1 %five, i32 5, i32 %y
  ret i32 %code
bad:
  ret i32 -1
}

; Binary messages are unmasked from server to client. Split large outputs
; across independent messages to keep the maximum payload under 65536.
define void @ws_frames(ptr %buf, ptr %data, i64 %len, i8 %channel) {
entry:
  %header = alloca [5 x i8], align 2
  %binary = icmp eq i8 %channel, 0
  %prefix = select i1 %binary, i64 0, i64 1
  store i8 -126, ptr %header
  %second = getelementptr i8, ptr %header, i64 1
  %third = getelementptr i8, ptr %header, i64 2
  br label %loop
loop:
  %p = phi ptr [%data, %entry], [%next, %write]
  %n = phi i64 [%len, %entry], [%left, %write]
  %empty = icmp eq i64 %n, 0
  br i1 %empty, label %done, label %frame
frame:
  %large = icmp ugt i64 %n, 65534
  %count = select i1 %large, i64 65534, i64 %n
  %total = add i64 %count, %prefix
  %small = icmp ult i64 %total, 126
  %short = trunc i64 %total to i8
  %marker = select i1 %small, i8 %short, i8 126
  store i8 %marker, ptr %second
  %wide = trunc i64 %total to i16
  %net = call i16 @c_ntohs(i16 %wide)
  store i16 %net, ptr %third, align 2
  br label %write
write:
  %pos = select i1 %small, i64 2, i64 4
  %last = getelementptr i8, ptr %header, i64 %pos
  store i8 %channel, ptr %last
  %size = add i64 %pos, %prefix
  call i32 @c_evbuffer_add(ptr %buf, ptr %header, i64 %size)
  call i32 @c_evbuffer_add(ptr %buf, ptr %p, i64 %count)
  %next = getelementptr i8, ptr %p, i64 %count
  %left = sub i64 %n, %count
  br label %loop
done:
  ret void
}

define void @ws_reply(ptr %req, ptr %buf) {
  %input = call ptr @c_evhttp_request_get_input_headers(ptr %req)
  %k = call ptr @c_evhttp_find_header(ptr %input, ptr @key)
  %protocol = call ptr @c_evhttp_find_header(ptr %input, ptr @protocol)
  %out = call ptr @c_evhttp_request_get_output_headers(ptr %req)
  %material = alloca [60 x i8]
  %suffix = getelementptr i8, ptr %material, i64 24
  call void @llvm.memcpy.p0.p0.i64(ptr %material, ptr %k, i64 24, i1 false)
  call void @llvm.memcpy.p0.p0.i64(ptr %suffix, ptr @guid, i64 36, i1 false)
  %digest = alloca [20 x i8]
  %encoded = alloca [29 x i8]
  call ptr @c_SHA1(ptr %material, i64 60, ptr %digest)
  call i32 @c_EVP_EncodeBlock(ptr %encoded, ptr %digest, i32 20)
  call i32 @c_evhttp_add_header(ptr %out, ptr @upgrade, ptr @ws)
  call i32 @c_evhttp_add_header(ptr %out, ptr @connection, ptr @upgrade)
  call i32 @c_evhttp_add_header(ptr %out, ptr @accept, ptr %encoded)
  call i32 @c_evhttp_add_header(ptr %out, ptr @protocol, ptr %protocol)
  call i32 @c_evbuffer_add(ptr %buf, ptr @close, i64 4)
  call void @c_evhttp_send_reply(ptr %req, i32 101, ptr @switching, ptr %buf)
  call void @c_evbuffer_free(ptr %buf)
  ret void
}
