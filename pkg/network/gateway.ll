@routes_env = private constant [22 x i8] c"K8S_IR_GATEWAY_ROUTES\00"
@key_env = private constant [19 x i8] c"K8S_IR_GATEWAY_KEY\00"
@cert_env = private constant [20 x i8] c"K8S_IR_GATEWAY_CERT\00"
@port_env = private constant [20 x i8] c"K8S_IR_GATEWAY_PORT\00"
@ca_env = private constant [18 x i8] c"K8S_IR_GATEWAY_CA\00"
@network_env = private constant [15 x i8] c"K8S_IR_NETWORK\00"
@rootless = private constant [9 x i8] c"rootless\00"
@local = private constant [10 x i8] c"127.0.0.1\00"
@url = private constant [22 x i8] c"https://127.0.0.1:%d\0A\00"
@hosts = private constant [6 x i8] c"hosts\00"
@tls = private constant [4 x i8] c"tls\00"
@error = private constant [84 x i8] c"Cannot start HTTPS gateway. Check rootless mode, routes, port and TLS credentials.\0A\00"

@version_key = private constant [14 x i8] c"versionHeader\00"
@gateway_version_header = global ptr null
@gateway_hosts = global ptr null
@gateway_client = global ptr null
@bound_port = internal global i32 0
declare ptr @server_context(ptr, ptr, ptr)
declare void @gateway_request(ptr, ptr)

; Bind on host loopback before the event loop enters the cluster namespace.
define i1 @gateway_start(ptr %base) {
  %path = call ptr @c_getenv(ptr @routes_env)
  %disabled = icmp eq ptr %path, null
  br i1 %disabled, label %done, label %settings
settings:
  %cert = call ptr @c_getenv(ptr @cert_env)
  %key = call ptr @c_getenv(ptr @key_env)
  %mode = call ptr @c_getenv(ptr @network_env)
  %c = icmp ne ptr %cert, null
  %k = icmp ne ptr %key, null
  %m = icmp ne ptr %mode, null
  %pair = and i1 %c, %k
  %present = and i1 %pair, %m
  br i1 %present, label %load, label %fail
load:
  %cmp = call i32 @c_strcmp(ptr %mode, ptr @rootless)
  %user = icmp eq i32 %cmp, 0
  %table = call ptr @c_json_load_file(ptr %path, i64 0, ptr null)
  %map = call ptr @c_json_object_get(ptr %table, ptr @hosts)
  %count = call i64 @c_json_object_size(ptr %map)
  %some = icmp ne i64 %count, 0
  %ready = and i1 %user, %some
  br i1 %ready, label %policy, label %fail
policy:
  store ptr %map, ptr @gateway_hosts
  %version = call ptr @c_json_object_get(ptr %table, ptr @version_key)
  %header = call ptr @c_json_string_value(ptr %version)
  store ptr %header, ptr @gateway_version_header
  %secure = call ptr @c_json_object_get(ptr %table, ptr @tls)
  %flag = call i64 @c_json_integer_value(ptr %secure)
  %required = icmp ne i64 %flag, 0
  br i1 %required, label %client, label %listener
client:
  %ca = call ptr @c_getenv(ptr @ca_env)
  %method = call ptr @c_TLS_client_method()
  %client_ctx = call ptr @c_SSL_CTX_new(ptr %method)
  %file = icmp ne ptr %ca, null
  %created = icmp ne ptr %client_ctx, null
  %valid = and i1 %file, %created
  br i1 %valid, label %trust, label %fail
trust:
  %verify = call i32 @c_SSL_VERIFY_PEER()
  call void @c_SSL_CTX_set_verify(ptr %client_ctx, i32 %verify, ptr null)
  %loaded = call i32 @c_SSL_CTX_load_verify_locations(ptr %client_ctx, ptr %ca, ptr null)
  %trusted = icmp eq i32 %loaded, 1
  store ptr %client_ctx, ptr @gateway_client
  br i1 %trusted, label %listener, label %fail
listener:
  %http = call ptr @c_evhttp_new(ptr %base)
  %allocated = icmp ne ptr %http, null
  br i1 %allocated, label %context, label %fail
context:
  %ctx = call ptr @server_context(ptr %http, ptr %cert, ptr %key)
  %ok = icmp ne ptr %ctx, null
  br i1 %ok, label %configure, label %fail
configure:
  call void @c_evhttp_set_allowed_methods(ptr %http, i16 319)
  call void @c_evhttp_set_max_body_size(ptr %http, i64 1048576)
  call void @c_evhttp_set_max_headers_size(ptr %http, i64 32768)
  call void @c_evhttp_set_timeout(ptr %http, i32 30)
  call void @c_evhttp_set_gencb(ptr %http, ptr @gateway_request, ptr %base)
  %env = call ptr @c_getenv(ptr @port_env)
  %auto = icmp eq ptr %env, null
  br i1 %auto, label %bind, label %parse
parse:
  %end = alloca ptr
  %num = call i64 @c_strtol(ptr %env, ptr %end, i32 10)
  %tail = load ptr, ptr %end
  %last = load i8, ptr %tail
  %full = icmp eq i8 %last, 0
  %digits = icmp ne ptr %env, %tail
  %in_range = icmp ult i64 %num, 65536
  %integer = and i1 %digits, %full
  %accepted = and i1 %integer, %in_range
  %short = trunc i64 %num to i16
  br i1 %accepted, label %bind, label %fail
bind:
  %port = phi i16 [0, %configure], [%short, %parse]
  %sock = call ptr @c_evhttp_bind_socket_with_handle(ptr %http, ptr @local, i16 %port)
  %bound = icmp ne ptr %sock, null
  br i1 %bound, label %address, label %fail
address:
  %fd = call i32 @c_evhttp_bound_socket_get_fd(ptr %sock)
  %size = call i64 @c_size_sockaddr_in()
  %len = trunc i64 %size to i32
  %addr = alloca i8, i64 %size, align 16
  %length = alloca i32
  store i32 %len, ptr %length
  %got = call i32 @c_getsockname(i32 %fd, ptr %addr, ptr %length)
  %success = icmp eq i32 %got, 0
  br i1 %success, label %save, label %fail
save:
  %field = call ptr @c_sockaddr_in_sin_port(ptr %addr)
  %net = load i16, ptr %field
  %host = call i16 @c_ntohs(i16 %net)
  %number = zext i16 %host to i32
  store i32 %number, ptr @bound_port
  br label %done
done:
  ret i1 true
fail:
  call i32 @c_dprintf(i32 2, ptr @error, ptr null)
  ret i1 false
}

define void @gateway_announce() {
  %port = load i32, ptr @bound_port
  %active = icmp ne i32 %port, 0
  br i1 %active, label %print, label %done
print:
  call i32 @c_printf(ptr @url, i32 %port)
  br label %done
done:
  ret void
}
