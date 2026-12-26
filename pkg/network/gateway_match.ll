@exact = private constant [6 x i8] c"exact\00"
@prefix = private constant [7 x i8] c"prefix\00"
@root = private constant [2 x i8] c"/\00"
@doubles = private constant [3 x i8] c"//\00"
@dot = private constant [3 x i8] c"/.\00"
@query = private constant [2 x i8] c"?\00"
@invalid = private constant [4 x i8] c"%#;\00"
@gateway_hosts = external global ptr
@sql_gateway_target = external global ptr
declare void @gateway_proxy(ptr, ptr, ptr, i16, ptr)
@slash_back = private constant [2 x i8] c"\5C\00"

; Exact matches take precedence. Discard one path element per prefix lookup.
define internal ptr @match_path(ptr %routes, ptr %path) {
  %exact_map = call ptr @c_json_object_get(ptr %routes, ptr @exact)
  %hit = call ptr @c_json_object_get(ptr %exact_map, ptr %path)
  %found = icmp ne ptr %hit, null
  br i1 %found, label %exact_hit, label %prefixes
exact_hit:
  ret ptr %hit
prefixes:
  %map = call ptr @c_json_object_get(ptr %routes, ptr @prefix)
  br label %lookup
lookup:
  %candidate = call ptr @c_json_object_get(ptr %map, ptr %path)
  %matched = icmp ne ptr %candidate, null
  br i1 %matched, label %prefix_hit, label %parent
parent:
  %slash = call ptr @c_strrchr(ptr %path, i32 47)
  %last = icmp eq ptr %slash, %path
  br i1 %last, label %fallback, label %trim
trim:
  store i8 0, ptr %slash
  br label %lookup
prefix_hit:
  ret ptr %candidate
fallback:
  %default = call ptr @c_json_object_get(ptr %map, ptr @root)
  ret ptr %default
}

define void @gateway_request(ptr %req, ptr %base) {
  %host = call ptr @c_evhttp_request_get_host(ptr %req)
  %conn = call ptr @c_evhttp_request_get_connection(ptr %req)
  %bev = call ptr @c_evhttp_connection_get_bufferevent(ptr %conn)
  %ssl = call ptr @c_bufferevent_openssl_get_ssl(ptr %bev)
  %type = call i32 @c_TLSEXT_NAMETYPE_host_name()
  %sni = call ptr @c_SSL_get_servername(ptr %ssl, i32 %type)
  %no_name = icmp eq ptr %sni, null
  %no_host = icmp eq ptr %host, null
  %missing = or i1 %no_name, %no_host
  br i1 %missing, label %misdirected, label %check
check:
  %cmp = call i32 @c_strcasecmp(ptr %host, ptr %sni)
  %eq = icmp eq i32 %cmp, 0
  %size = call i64 @c_strlen(ptr %host)
  %small = icmp ule i64 %size, 253
  %same = and i1 %small, %eq
  br i1 %same, label %normalize, label %misdirected
normalize:
  %name = alloca [254 x i8]
  br label %lower
lower:
  %i = phi i64 [0, %normalize], [%next, %lower]
  %src = getelementptr i8, ptr %host, i64 %i
  %dst = getelementptr i8, ptr %name, i64 %i
  %byte = load i8, ptr %src
  %char = zext i8 %byte to i32
  %lc = call i32 @c_tolower(i32 %char)
  %b = trunc i32 %lc to i8
  store i8 %b, ptr %dst
  %next = add i64 %i, 1
  %done = icmp eq i8 %byte, 0
  br i1 %done, label %lookup, label %lower
lookup:
  %hosts = load ptr, ptr @gateway_hosts
  %routes = call ptr @c_json_object_get(ptr %hosts, ptr %name)
  %known = icmp ne ptr %routes, null
  br i1 %known, label %parse, label %absent
parse:
  %uri = call ptr @c_evhttp_request_get_uri(ptr %req)
  %first = load i8, ptr %uri
  %origin = icmp eq i8 %first, 47
  %len = call i64 @c_strcspn(ptr %uri, ptr @query)
  %bounded = icmp ule i64 %len, 4096
  %ok = and i1 %origin, %bounded
  br i1 %ok, label %validate, label %bad
validate:
  %path = call ptr @c_strndup(ptr %uri, i64 %len)
  %copy = icmp ne ptr %path, null
  br i1 %copy, label %canonical, label %unavailable
canonical:
  %safe = call i64 @c_strcspn(ptr %path, ptr @invalid)
  %plain = icmp eq i64 %safe, %len
  %sep = call ptr @c_strstr(ptr %path, ptr @doubles)
  %back = call ptr @c_strstr(ptr %path, ptr @slash_back)
  %dots = call ptr @c_strstr(ptr %path, ptr @dot)
  %a = icmp eq ptr %sep, null
  %b1 = icmp eq ptr %back, null
  %c = icmp eq ptr %dots, null
  %ab = and i1 %a, %b1
  %cd = and i1 %c, %plain
  %valid = and i1 %ab, %cd
  br i1 %valid, label %match, label %discard
discard:
  call void @c_free(ptr %path)
  br label %bad
match:
  %backend = call ptr @match_path(ptr %routes, ptr %path)
  call void @c_free(ptr %path)
  %found = icmp ne ptr %backend, null
  br i1 %found, label %target, label %absent
target:
  %ns_json = call ptr @c_json_array_get(ptr %backend, i64 0)
  %svc_json = call ptr @c_json_array_get(ptr %backend, i64 1)
  %port_json = call ptr @c_json_array_get(ptr %backend, i64 2)
  %tls_json = call ptr @c_json_array_get(ptr %backend, i64 3)
  %ns = call ptr @c_json_string_value(ptr %ns_json)
  %svc = call ptr @c_json_string_value(ptr %svc_json)
  %port = call i64 @c_json_integer_value(ptr %port_json)
  %identity = call ptr @c_json_string_value(ptr %tls_json)
  %q = load ptr, ptr @sql_gateway_target
  call i32 @c_sqlite3_bind_text(ptr %q, i32 1, ptr %ns, i32 -1, ptr null)
  call i32 @c_sqlite3_bind_text(ptr %q, i32 2, ptr %svc, i32 -1, ptr null)
  call i32 @c_sqlite3_bind_int64(ptr %q, i32 3, i64 %port)
  %row = call i32 @c_sqlite3_step(ptr %q)
  %live = icmp eq i32 %row, 100
  br i1 %live, label %connect, label %reset
connect:
  %ip = call ptr @c_sqlite3_column_text(ptr %q, i32 0)
  %short = trunc i64 %port to i16
  call void @gateway_proxy(ptr %req, ptr %base, ptr %ip, i16 %short, ptr %identity)
  call i32 @c_sqlite3_reset(ptr %q)
  ret void
reset:
  call i32 @c_sqlite3_reset(ptr %q)
  br label %unavailable
bad:
  call void @c_evhttp_send_error(ptr %req, i32 400, ptr null)
  ret void
misdirected:
  call void @c_evhttp_send_error(ptr %req, i32 421, ptr null)
  ret void
absent:
  call void @c_evhttp_send_error(ptr %req, i32 404, ptr null)
  ret void
unavailable:
  call void @c_evhttp_send_error(ptr %req, i32 503, ptr null)
  ret void
}
