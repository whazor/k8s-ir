@host = private constant [5 x i8] c"Host\00"
@proto = private constant [18 x i8] c"X-Forwarded-Proto\00"
@scheme = private constant [6 x i8] c"https\00"
@media = private constant [13 x i8] c"Content-Type\00"
@accept = private constant [7 x i8] c"Accept\00"
@cookie = private constant [7 x i8] c"Cookie\00"
@auth = private constant [14 x i8] c"Authorization\00"
@agent = private constant [11 x i8] c"User-Agent\00"
@encoding = private constant [17 x i8] c"Content-Encoding\00"
@location = private constant [9 x i8] c"Location\00"
@cache = private constant [14 x i8] c"Cache-Control\00"
@set_cookie = private constant [11 x i8] c"Set-Cookie\00"
@origin = private constant [7 x i8] c"Origin\00"
@referer = private constant [8 x i8] c"Referer\00"
@vary = private constant [5 x i8] c"Vary\00"
@connection = private constant [11 x i8] c"Connection\00"
@close = private constant [6 x i8] c"close\00"
@fetch_site = private constant [15 x i8] c"Sec-Fetch-Site\00"
@server_fn = private constant [15 x i8] c"x-tsr-serverFn\00"
@serialized = private constant [17 x i8] c"x-tss-serialized\00"
@raw = private constant [10 x i8] c"x-tss-raw\00"
@acmethod = private constant [30 x i8] c"Access-Control-Request-Method\00"
@acheaders = private constant [31 x i8] c"Access-Control-Request-Headers\00"
@acorigin = private constant [28 x i8] c"Access-Control-Allow-Origin\00"
@acallow = private constant [29 x i8] c"Access-Control-Allow-Methods\00"
@acallowed = private constant [29 x i8] c"Access-Control-Allow-Headers\00"
@accredentials = private constant [33 x i8] c"Access-Control-Allow-Credentials\00"
@acexpose = private constant [30 x i8] c"Access-Control-Expose-Headers\00"
@acmax = private constant [23 x i8] c"Access-Control-Max-Age\00"
@csp = private constant [24 x i8] c"Content-Security-Policy\00"
@frame = private constant [16 x i8] c"X-Frame-Options\00"
@corp = private constant [29 x i8] c"Cross-Origin-Resource-Policy\00"
@traceparent = private constant [12 x i8] c"traceparent\00"
@idempotency = private constant [16 x i8] c"Idempotency-Key\00"
@gateway_version_header = external global ptr
@gateway_client = external global ptr

; Only copy application headers. Let libevent regenerate the wire framing.
define internal void @copy_header(ptr %in, ptr %out, ptr %key) {
  %value = call ptr @c_evhttp_find_header(ptr %in, ptr %key)
  %present = icmp ne ptr %value, null
  br i1 %present, label %add, label %done
add:
  call i32 @c_evhttp_add_header(ptr %out, ptr %key, ptr %value)
  br label %done
done:
  ret void
}

define internal void @gateway_reply(ptr %res, ptr %req) {
  %ok = icmp ne ptr %res, null
  br i1 %ok, label %read, label %fail
read:
  %status = call i32 @c_evhttp_request_get_response_code(ptr %res)
  %valid = icmp uge i32 %status, 200
  br i1 %valid, label %reply, label %fail
reply:
  %in = call ptr @c_evhttp_request_get_input_headers(ptr %res)
  %out = call ptr @c_evhttp_request_get_output_headers(ptr %req)
  call void @copy_header(ptr %in, ptr %out, ptr @media)
  call void @copy_header(ptr %in, ptr %out, ptr @encoding)
  call void @copy_header(ptr %in, ptr %out, ptr @location)
  call void @copy_header(ptr %in, ptr %out, ptr @cache)
  call void @copy_header(ptr %in, ptr %out, ptr @set_cookie)
  call void @copy_header(ptr %in, ptr %out, ptr @vary)
  call void @copy_header(ptr %in, ptr %out, ptr @serialized)
  call void @copy_header(ptr %in, ptr %out, ptr @raw)
  call void @copy_header(ptr %in, ptr %out, ptr @acorigin)
  call void @copy_header(ptr %in, ptr %out, ptr @acallow)
  call void @copy_header(ptr %in, ptr %out, ptr @acallowed)
  call void @copy_header(ptr %in, ptr %out, ptr @accredentials)
  call void @copy_header(ptr %in, ptr %out, ptr @acexpose)
  call void @copy_header(ptr %in, ptr %out, ptr @acmax)
  call void @copy_header(ptr %in, ptr %out, ptr @csp)
  call void @copy_header(ptr %in, ptr %out, ptr @frame)
  call void @copy_header(ptr %in, ptr %out, ptr @corp)
  %body = call ptr @c_evhttp_request_get_input_buffer(ptr %res)
  call void @c_evhttp_send_reply(ptr %req, i32 %status, ptr null, ptr %body)
  ret void
fail:
  call void @c_evhttp_send_error(ptr %req, i32 502, ptr null)
  ret void
}

define internal ptr @backend_tls(ptr %base, ptr %name) {
  %ctx = load ptr, ptr @gateway_client
  %enabled = icmp ne ptr %ctx, null
  br i1 %enabled, label %create, label %fail
create:
  %ssl = call ptr @c_SSL_new(ptr %ctx)
  %live = icmp ne ptr %ssl, null
  br i1 %live, label %verify, label %fail
verify:
  %expected = call i32 @c_SSL_set1_host(ptr %ssl, ptr %name)
  %cmd = call i32 @c_SSL_CTRL_SET_TLSEXT_HOSTNAME()
  %kind = call i32 @c_TLSEXT_NAMETYPE_host_name()
  %type = zext i32 %kind to i64
  %sni = call i64 @c_SSL_ctrl(ptr %ssl, i32 %cmd, i64 %type, ptr %name)
  %identity = icmp eq i32 %expected, 1
  %named = icmp eq i64 %sni, 1
  %ok = and i1 %identity, %named
  br i1 %ok, label %socket, label %release
socket:
  %state = call i32 @c_BUFFEREVENT_SSL_CONNECTING()
  %flags = call i32 @c_BEV_OPT_CLOSE_ON_FREE()
  %bev = call ptr @c_bufferevent_openssl_socket_new(ptr %base, i32 -1, ptr %ssl, i32 %state, i32 %flags)
  %allocated = icmp ne ptr %bev, null
  br i1 %allocated, label %done, label %release
done:
  ret ptr %bev
release:
  call void @c_SSL_free(ptr %ssl)
  br label %fail
fail:
  ret ptr null
}

define void @gateway_proxy(ptr %req, ptr %base, ptr %ip, i16 %port, ptr %identity) {
  %secure = icmp ne ptr %identity, null
  br i1 %secure, label %tls, label %plain
tls:
  %bev = call ptr @backend_tls(ptr %base, ptr %identity)
  %socket = icmp ne ptr %bev, null
  br i1 %socket, label %encrypted, label %fail
encrypted:
  %https = call ptr @c_evhttp_connection_base_bufferevent_new(ptr %base, ptr null, ptr %bev, ptr %ip, i16 %port)
  %connected = icmp ne ptr %https, null
  br i1 %connected, label %request, label %drop
drop:
  call void @c_bufferevent_free(ptr %bev)
  br label %fail
plain:
  %http = call ptr @c_evhttp_connection_base_new(ptr %base, ptr null, ptr %ip, i16 %port)
  %ready = icmp ne ptr %http, null
  br i1 %ready, label %request, label %fail
request:
  %conn = phi ptr [%https, %encrypted], [%http, %plain]
  call void @c_evhttp_connection_set_timeout(ptr %conn, i32 10)
  call void @c_evhttp_connection_set_max_body_size(ptr %conn, i64 16777216)
  call void @c_evhttp_connection_set_max_headers_size(ptr %conn, i64 32768)
  %up = call ptr @c_evhttp_request_new(ptr @gateway_reply, ptr %req)
  %created = icmp ne ptr %up, null
  br i1 %created, label %send, label %release
send:
  %in = call ptr @c_evhttp_request_get_input_headers(ptr %req)
  %out = call ptr @c_evhttp_request_get_output_headers(ptr %up)
  ; Keep the port in the validated authority so browsers and backends agree on the origin.
  call void @copy_header(ptr %in, ptr %out, ptr @host)
  call i32 @c_evhttp_add_header(ptr %out, ptr @connection, ptr @close)
  call i32 @c_evhttp_add_header(ptr %out, ptr @proto, ptr @scheme)
  call void @copy_header(ptr %in, ptr %out, ptr @media)
  call void @copy_header(ptr %in, ptr %out, ptr @encoding)
  call void @copy_header(ptr %in, ptr %out, ptr @accept)
  call void @copy_header(ptr %in, ptr %out, ptr @auth)
  call void @copy_header(ptr %in, ptr %out, ptr @cookie)
  call void @copy_header(ptr %in, ptr %out, ptr @agent)
  call void @copy_header(ptr %in, ptr %out, ptr @traceparent)
  call void @copy_header(ptr %in, ptr %out, ptr @idempotency)
  %version = load ptr, ptr @gateway_version_header
  %configured = icmp ne ptr %version, null
  br i1 %configured, label %with_version, label %browser
with_version:
  call void @copy_header(ptr %in, ptr %out, ptr %version)
  br label %browser
browser:
  call void @copy_header(ptr %in, ptr %out, ptr @origin)
  call void @copy_header(ptr %in, ptr %out, ptr @referer)
  call void @copy_header(ptr %in, ptr %out, ptr @fetch_site)
  call void @copy_header(ptr %in, ptr %out, ptr @server_fn)
  call void @copy_header(ptr %in, ptr %out, ptr @acmethod)
  call void @copy_header(ptr %in, ptr %out, ptr @acheaders)
  %body = call ptr @c_evhttp_request_get_input_buffer(ptr %req)
  %buf = call ptr @c_evhttp_request_get_output_buffer(ptr %up)
  call i32 @c_evbuffer_add_buffer(ptr %buf, ptr %body)
  %verb = call i32 @c_evhttp_request_get_command(ptr %req)
  %uri = call ptr @c_evhttp_request_get_uri(ptr %req)
  %rc = call i32 @c_evhttp_make_request(ptr %conn, ptr %up, i32 %verb, ptr %uri)
  %sent = icmp eq i32 %rc, 0
  br i1 %sent, label %pending, label %release
pending:
  call void @c_evhttp_connection_free_on_completion(ptr %conn)
  ret void
release:
  call void @c_evhttp_connection_free(ptr %conn)
  br label %fail
fail:
  call void @c_evhttp_send_error(ptr %req, i32 502, ptr null)
  ret void
}
