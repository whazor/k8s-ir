declare void @api_error(ptr, i32)
; One event loop owns the SQLite connection. No borrowed request data escapes
; the callback. Linux x86-64, libevent 2.1, SQLite with JSON enabled.
@bootstrap = external constant i8
@schema = external constant i8
declare i1 @policy_init(ptr, ptr)
declare i1 @policy_sync(ptr)
declare i1 @register_uuid(ptr)
declare i1 @node_capacity(ptr)
declare i1 @probes(ptr, ptr)
declare i1 @stateful(ptr, ptr)
declare i1 @dispatch_request(ptr, i1)
@ready = private constant [8 x i8] c"/readyz\00"
@ok = private constant [3 x i8] c"ok\00"
declare void @subscribe(ptr, ptr)
declare void @publish_changes(ptr)
declare i32 @websocket(ptr, i1)
declare void @exec_request(ptr, ptr)
declare void @ws_frames(ptr, ptr, i64, i8)
declare void @ws_reply(ptr, ptr)
@nodelay = private constant i32 1
@local = private constant [10 x i8] c"127.0.0.1\00"
@memory = private constant [9 x i8] c":memory:\00"
@db_env = private constant [10 x i8] c"K8S_IR_DB\00"
@accept_header = private constant [7 x i8] c"Accept\00"
@header = private constant [13 x i8] c"Content-Type\00"
@discovery_mime = private constant [69 x i8] c"application/json;g=apidiscovery.k8s.io;v=v2;as=APIGroupDiscoveryList\00"
@json = private constant [17 x i8] c"application/json\00"
@plain = private constant [11 x i8] c"text/plain\00"
@empty = private constant [1 x i8] zeroinitializer
@address = private constant [21 x i8] c"http://127.0.0.1:%d\0A\00"
@secure = private constant [22 x i8] c"https://127.0.0.1:%d\0A\00"
declare i32 @configure_tls(ptr, ptr)
declare i1 @configure_auth(ptr, i32)
declare i32 @access_status(ptr)
declare i1 @route_request(ptr, i32, ptr, ptr, i32, ptr, ptr)
@sql_result = external global ptr
@check_sql = private constant [12 x i8] c"--check-sql\00"
declare i1 @prepare_sql(ptr, i1)
@error = private constant [4 x i8] c"%s\0A\00"

declare i1 @runtime(ptr, ptr, i1)
declare i1 @register_controllers(ptr)
declare i1 @deadlines(ptr, ptr)
declare i1 @admission_init(ptr)
declare i1 @gateway_start(ptr)
declare void @gateway_announce()
declare i1 @network_start()
declare i1 @auth_enabled()
@network_mode = external global i32
@control_plane = external constant i8
@service_address = private constant [10 x i8] c"10.43.0.1\00"
@bridge_address = private constant [10 x i8] c"10.42.0.1\00"
declare i1 @network_sync(ptr, ptr)
declare void @refresh_services(ptr)

; OpenSSL can write after a client disconnects. Handle EPIPE in the event
; loop and let exec restore the default signal disposition for workloads.
define internal void @broken_pipe(i32 %signal) {
  ret void
}

define internal void @report(ptr %db) {
  %why = call ptr @c_sqlite3_errmsg(ptr %db)
  call i32 @c_dprintf(i32 2, ptr @error, ptr %why)
  ret void
}

define internal void @handle(ptr %req, ptr %db) {
  %method = call i32 @c_evhttp_request_get_command(ptr %req)
  %uri = call ptr @c_evhttp_request_get_uri(ptr %req)
  %conn = call ptr @c_evhttp_request_get_connection(ptr %req)
  %bev = call ptr @c_evhttp_connection_get_bufferevent(ptr %conn)
  %fd = call i32 @c_bufferevent_getfd(ptr %bev)
  %tcp = call i32 @c_IPPROTO_TCP()
  %option = call i32 @c_TCP_NODELAY()
  call i32 @c_setsockopt(i32 %fd, i32 %tcp, i32 %option, ptr @nodelay, i32 4)
  %get = icmp eq i32 %method, 1
  %cmp = call i32 @c_strcmp(ptr %uri, ptr @ready)
  %probe = icmp eq i32 %cmp, 0
  %health = and i1 %get, %probe
  br i1 %health, label %ping, label %request
ping:
  %buf = call ptr @c_evbuffer_new()
  call i32 @c_evbuffer_add(ptr %buf, ptr @ok, i64 2)
  call void @c_evhttp_send_reply(ptr %req, i32 200, ptr null, ptr %buf)
  call void @c_evbuffer_free(ptr %buf)
  ret void
request:
  %in = call ptr @c_evhttp_request_get_input_buffer(ptr %req)
  %len = call i64 @c_evbuffer_get_length(ptr %in)
  %n = trunc i64 %len to i32
  %data = call ptr @c_evbuffer_pullup(ptr %in, i64 -1)
  %zero = icmp eq i64 %len, 0
  %body = select i1 %zero, ptr @empty, ptr %data
  %incoming = call ptr @c_evhttp_request_get_input_headers(ptr %req)
  %media = call ptr @c_evhttp_find_header(ptr %incoming, ptr @header)
  %accept = call ptr @c_evhttp_find_header(ptr %incoming, ptr @accept_header)
  %done = call i1 @route_request(ptr %db, i32 %method, ptr %uri, ptr %body, i32 %n, ptr %media, ptr %accept)
  br i1 %done, label %route, label %fail
route:
  %permission = call i32 @access_status(ptr %req)
  %allowed = icmp eq i32 %permission, 200
  br i1 %allowed, label %dispatch, label %deny
deny:
  call void @api_error(ptr %req, i32 %permission)
  ret void
dispatch:
  %routed = call i1 @dispatch_request(ptr %db, i1 %get)
  br i1 %routed, label %read, label %internal
read:
  %out = load ptr, ptr @sql_result
  %row = call i32 @c_sqlite3_step(ptr %out)
  %found = icmp eq i32 %row, 100
  br i1 %found, label %reply, label %release
reply:
  %status = call i32 @c_sqlite3_column_int(ptr %out, i32 0)
  %stream = icmp eq i32 %status, 0
  br i1 %stream, label %watch, label %normal
watch:
  call i32 @c_sqlite3_reset(ptr %out)
  call void @subscribe(ptr %db, ptr %req)
  br label %notify
normal:
  %proxy = icmp eq i32 %status, -3
  br i1 %proxy, label %forward, label %check_exec
forward:
  %target = call ptr @c_sqlite3_column_text(ptr %out, i32 1)
  call void @pod_get(ptr %req, ptr %target)
  call i32 @c_sqlite3_reset(ptr %out)
  ret void
check_exec:
  %run = icmp eq i32 %status, -2
  br i1 %run, label %execute, label %body_reply
execute:
  %cid = call ptr @c_sqlite3_column_text(ptr %out, i32 1)
  call void @exec_request(ptr %req, ptr %cid)
  call i32 @c_sqlite3_reset(ptr %out)
  ret void
body_reply:
  %text = call ptr @c_sqlite3_column_text(ptr %out, i32 1)
  %bytes = call i32 @c_sqlite3_column_bytes(ptr %out, i32 1)
  %size = zext i32 %bytes to i64
  %buffer = call ptr @c_evbuffer_new()
  %logs = icmp eq i32 %status, -1
  br i1 %logs, label %upgrade, label %http
upgrade:
  %protocol = call i32 @websocket(ptr %req, i1 false)
  switch i32 %protocol, label %unsupported [i32 0, label %http
                                           i32 2, label %binary]
binary:
  call void @ws_frames(ptr %buffer, ptr %text, i64 %size, i8 0)
  call i32 @c_sqlite3_reset(ptr %out)
  call void @ws_reply(ptr %req, ptr %buffer)
  ret void
unsupported:
  call i32 @c_sqlite3_reset(ptr %out)
  call void @c_evbuffer_free(ptr %buffer)
  call void @api_error(ptr %req, i32 400)
  ret void
http:
  call i32 @c_evbuffer_add(ptr %buffer, ptr %text, i64 %size)
  call i32 @c_sqlite3_reset(ptr %out)
  %headers = call ptr @c_evhttp_request_get_output_headers(ptr %req)
  %discovery = icmp eq i32 %status, -4
  %json_type = select i1 %discovery, ptr @discovery_mime, ptr @json
  %type = select i1 %logs, ptr @plain, ptr %json_type
  %special = or i1 %logs, %discovery
  %http_status = select i1 %special, i32 200, i32 %status
  call i32 @c_evhttp_add_header(ptr %headers, ptr @header, ptr %type)
  call void @c_evhttp_send_reply(ptr %req, i32 %http_status, ptr null, ptr %buffer)
  call void @c_evbuffer_free(ptr %buffer)
  br i1 %get, label %done_reply, label %notify
notify:
  call void @refresh_services(ptr %db)
  call void @publish_changes(ptr %db)
  br label %done_reply
done_reply:
  ret void
release:
  call void @report(ptr %db)
  call i32 @c_sqlite3_reset(ptr %out)
  br label %internal
fail:
  call void @report(ptr %db)
  br label %internal
internal:
  call void @api_error(ptr %req, i32 500)
  ret void
}

; The checkpoint fixture closes its loopback listener between requests.
; Run on the event loop so no async signal handler touches libevent state.
@checkpoint_env = private constant [18 x i8] c"K8S_IR_CHECKPOINT\00"
@restore_catalog = private constant [22 x i8] c"/runtime/catalog.json\00"
@restore_dir = private constant [9 x i8] c"/runtime\00"
@restore_images = private constant [14 x i8] c"K8S_IR_IMAGES\00"
@restore_network = private constant [15 x i8] c"K8S_IR_NETWORK\00"
@restore_mode = private constant [9 x i8] c"rootless\00"
declare i1 @runtime_configure(ptr, ptr)
define internal void @checkpoint(i32 %sig, i16 %flags, ptr %base) {
  call i32 @c_event_base_loopbreak(ptr %base)
  ret void
}

define i32 @main(i32 %argc, ptr %argv) {
  %slot = alloca ptr
  %end = alloca ptr
  %hasport = icmp eq i32 %argc, 2
  br i1 %hasport, label %parse, label %default
default:
  %none = icmp eq i32 %argc, 1
  br i1 %none, label %start, label %fail
parse:
  %argp = getelementptr ptr, ptr %argv, i64 1
  %arg = load ptr, ptr %argp
  %cmp = call i32 @c_strcmp(ptr %arg, ptr @check_sql)
  %validate = icmp eq i32 %cmp, 0
  br i1 %validate, label %start, label %port_arg
port_arg:
  %value = call i64 @c_strtol(ptr %arg, ptr %end, i32 10)
  %tail = load ptr, ptr %end
  %last = load i8, ptr %tail
  %full = icmp eq i8 %last, 0
  %digits = icmp ne ptr %arg, %tail
  %range = icmp ult i64 %value, 65536
  %numeric = and i1 %full, %digits
  %valid = and i1 %numeric, %range
  %short = trunc i64 %value to i16
  br i1 %valid, label %start, label %fail
start:
  %port = phi i16 [0, %default], [%short, %port_arg], [0, %parse]
  %checking = phi i1 [false, %default], [false, %port_arg], [true, %parse]
  %sigpipe = call i32 @c_SIGPIPE()
  call ptr @c_signal(i32 %sigpipe, ptr @broken_pipe)
  %path = call ptr @c_getenv(ptr @db_env)
  %unset = icmp eq ptr %path, null
  %temporary = or i1 %unset, %checking
  %dbfile = select i1 %temporary, ptr @memory, ptr %path
  call i32 @c_umask(i32 63)
  %rc = call i32 @c_sqlite3_open(ptr %dbfile, ptr %slot)
  %db = load ptr, ptr %slot
  %open = icmp eq i32 %rc, 0
  br i1 %open, label %init, label %fail
init:
  %base = call ptr @c_event_base_new()
  %timers = call i1 @deadlines(ptr %db, ptr %base)
  %health_checks = call i1 @probes(ptr %db, ptr %base)
  %sets = call i1 @stateful(ptr %db, ptr %base)
  %controllers = and i1 %sets, %health_checks
  %scheduling = and i1 %controllers, %timers
  %ids = call i1 @register_uuid(ptr %db)
  %control = call i1 @register_controllers(ptr %db)
  %registered = and i1 %ids, %control
  %basic = and i1 %registered, %scheduling
  %hooks = call i1 @admission_init(ptr %db)
  %policy_ok = call i1 @policy_init(ptr %db, ptr %base)
  %checks = and i1 %basic, %policy_ok
  %initialized = and i1 %checks, %hooks
  br i1 %initialized, label %bootstrap, label %error
bootstrap:
  %initial = call i32 @c_sqlite3_exec(ptr %db, ptr @bootstrap, ptr null, ptr null, ptr null)
  %created = icmp eq i32 %initial, 0
  br i1 %created, label %capacity, label %error
capacity:
  %cap = call i1 @node_capacity(ptr %db)
  br i1 %cap, label %schema_init, label %error
schema_init:
  %schema_rc = call i32 @c_sqlite3_exec(ptr %db, ptr @schema, ptr null, ptr null, ptr null)
  %ok = icmp eq i32 %schema_rc, 0
  br i1 %ok, label %events, label %error
error:
  call void @report(ptr %db)
  ret i32 1
events:
  %runtime_ok = call i1 @runtime(ptr %db, ptr %base, i1 %checking)
  br i1 %runtime_ok, label %programs, label %fail
programs:
  %compiled = call i1 @prepare_sql(ptr %db, i1 %checking)
  br i1 %compiled, label %prepared, label %fail
prepared:
  br i1 %checking, label %checked, label %create
checked:
  ret i32 0
create:
  %http = call ptr @c_evhttp_new(ptr %base)
  %tls = call i32 @configure_tls(ptr %http, ptr %db)
  %bad_tls = icmp slt i32 %tls, 0
  br i1 %bad_tls, label %fail, label %configured
configured:
  %auth_ready = call i1 @configure_auth(ptr %db, i32 %tls)
  br i1 %auth_ready, label %serve, label %fail
serve:
  call void @c_evhttp_set_allowed_methods(ptr %http, i16 283)
  call void @c_evhttp_set_timeout(ptr %http, i32 300)
  call void @c_evhttp_set_max_body_size(ptr %http, i64 1048576)
  call void @c_evhttp_set_gencb(ptr %http, ptr @handle, ptr %db)
  %socket = call ptr @c_evhttp_bind_socket_with_handle(ptr %http, ptr @local, i16 %port)
  %bound = icmp ne ptr %socket, null
  br i1 %bound, label %network, label %fail
network:
  %gateway = call i1 @gateway_start(ptr %base)
  br i1 %gateway, label %start_cluster, label %fail
start_cluster:
  %started = call i1 @network_start()
  br i1 %started, label %sync, label %fail
sync:
  %synced = call i1 @network_sync(ptr %db, ptr %base)
  %secure = call i1 @policy_sync(ptr %db)
  %both_synced = and i1 %synced, %secure
  br i1 %both_synced, label %cluster_api, label %fail
cluster_api:
  ; Only serve Pods on the private network when TLS and authentication
  ; were both configured. The original socket remains on host loopback.
  %mode = load i32, ptr @network_mode
  %connected = icmp ne i32 %mode, 0
  %protected = call i1 @auth_enabled()
  %expose = and i1 %protected, %connected
  br i1 %expose, label %cluster_bind, label %announce
cluster_bind:
  %serving = call i1 @serve_cluster(ptr %http, ptr %db)
  br i1 %serving, label %announce, label %fail
announce:
  %fd = call i32 @c_evhttp_bound_socket_get_fd(ptr %socket)
  %size = call i64 @c_size_sockaddr_in()
  %length32 = trunc i64 %size to i32
  %addr = alloca i8, i64 %size, align 16
  %length = alloca i32
  store i32 %length32, ptr %length
  %got = call i32 @c_getsockname(i32 %fd, ptr %addr, ptr %length)
  %success = icmp eq i32 %got, 0
  br i1 %success, label %run, label %fail
run:
  %field = call ptr @c_sockaddr_in_sin_port(ptr %addr)
  %net = load i16, ptr %field
  %host = call i16 @c_ntohs(i16 %net)
  %number = zext i16 %host to i32
  %encrypted = icmp eq i32 %tls, 1
  %format = select i1 %encrypted, ptr @secure, ptr @address
  call i32 @c_printf(ptr %format, i32 %number)
  call void @gateway_announce()
  call i32 @c_fflush(ptr null)
  %option = call ptr @c_getenv(ptr @checkpoint_env)
  %enabled = icmp ne ptr %option, null
  br i1 %enabled, label %watch, label %dispatch
watch:
  %usr = call i32 @c_SIGUSR1()
  %signal = call i32 @c_EV_SIGNAL()
  %persist = call i32 @c_EV_PERSIST()
  %bits = or i32 %signal, %persist
  %flags = trunc i32 %bits to i16
  %event = call ptr @c_event_new(ptr %base, i32 %usr, i16 %flags, ptr @checkpoint, ptr %base)
  %allocated = icmp ne ptr %event, null
  br i1 %allocated, label %add, label %fail
add:
  %added = call i32 @c_event_add(ptr %event, ptr null)
  %watching = icmp eq i32 %added, 0
  br i1 %watching, label %dispatch, label %fail
dispatch:
  %listener = phi ptr [%socket, %run], [%socket, %add], [%next, %restored], [%next, %branch_options], [%next, %secure_branch]
  %exit = call i32 @c_event_base_dispatch(ptr %base)
  %normal = icmp eq i32 %exit, 0
  %capture = and i1 %enabled, %normal
  br i1 %capture, label %pause, label %done
pause:
  call void @c_evhttp_del_accept_socket(ptr %http, ptr %listener)
  %pid = call i32 @c_getpid()
  %stop = call i32 @c_SIGSTOP()
  call i32 @c_kill(i32 %pid, i32 %stop)
  br label %resume
resume:
  %next = call ptr @c_evhttp_bind_socket_with_handle(ptr %http, ptr @local, i16 %host)
  %rebound = icmp ne ptr %next, null
  br i1 %rebound, label %restored, label %fail
restored:
  ; Keep the API on loopback. Attach Pod resources only in the final branch.
  %readable = call i32 @c_R_OK()
  %available = call i32 @c_access(ptr @restore_catalog, i32 %readable)
  %attach = icmp eq i32 %available, 0
  br i1 %attach, label %resources, label %dispatch
resources:
  %images_rc = call i32 @c_setenv(ptr @restore_images, ptr @restore_dir, i32 1)
  %network_rc = call i32 @c_setenv(ptr @restore_network, ptr @restore_mode, i32 1)
  %env_rc = or i32 %images_rc, %network_rc
  %env_ok = icmp eq i32 %env_rc, 0
  br i1 %env_ok, label %load_runtime, label %fail
load_runtime:
  %opened = call i1 @runtime_configure(ptr %db, ptr %base)
  br i1 %opened, label %start_network, label %fail
start_network:
  %online = call i1 @network_start()
  br i1 %online, label %connect, label %fail
connect:
  %ready_net = call i1 @network_sync(ptr %db, ptr %base)
  br i1 %ready_net, label %branch_options, label %fail
branch_options:
  %token_file = call i32 @c_access(ptr @branch_tokens, i32 %readable)
  %configured_branch = icmp eq i32 %token_file, 0
  br i1 %configured_branch, label %secure_branch, label %dispatch
secure_branch:
  %running = call i1 @secure_restore(ptr %http, ptr %db)
  br i1 %running, label %dispatch, label %fail
done:
  ret i32 %exit
fail:
  ret i32 1
}

declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1 immarg)

; Asynchronous HTTP GET on a live Pod. The API server never forwards
; the caller's Authorization or cookies and never follows redirects.
@host_header = private constant [5 x i8] c"Host\00"
define internal void @pod_disconnected(ptr %connection, ptr %slot) {
  store ptr null, ptr %slot
  ret void
}

define internal void @pod_response(ptr %upstream, ptr %slot) {
  %request = load ptr, ptr %slot
  call void @c_free(ptr %slot)
  %open = icmp ne ptr %request, null
  br i1 %open, label %answer, label %done
answer:
  %client = call ptr @c_evhttp_request_get_connection(ptr %request)
  call void @c_evhttp_connection_set_closecb(ptr %client, ptr null, ptr null)
  %response = icmp ne ptr %upstream, null
  br i1 %response, label %inspect, label %bad
inspect:
  %code = call i32 @c_evhttp_request_get_response_code(ptr %upstream)
  %valid = icmp uge i32 %code, 200
  br i1 %valid, label %reply, label %bad
reply:
  %headers = call ptr @c_evhttp_request_get_output_headers(ptr %request)
  call i32 @c_evhttp_add_header(ptr %headers, ptr @header, ptr @plain)
  %body = call ptr @c_evhttp_request_get_input_buffer(ptr %upstream)
  call void @c_evhttp_send_reply(ptr %request, i32 %code, ptr null, ptr %body)
  br label %done
bad:
  call void @api_error(ptr %request, i32 502)
  br label %done
done:
  ret void
}

define internal void @pod_get(ptr %request, ptr %target) {
  %path = call ptr @c_strchr(ptr %target, i32 47)
  %offset = ptrtoint ptr %path to i64
  %start = ptrtoint ptr %target to i64
  %len = sub i64 %offset, %start
  %short = icmp ule i64 %len, 15
  br i1 %short, label %connect, label %bad
connect:
  %client = call ptr @c_evhttp_request_get_connection(ptr %request)
  %base = call ptr @c_evhttp_connection_get_base(ptr %client)
  %ip = alloca [16 x i8]
  call void @llvm.memcpy.p0.p0.i64(ptr %ip, ptr %target, i64 %len, i1 false)
  %end = getelementptr i8, ptr %ip, i64 %len
  store i8 0, ptr %end
  %conn = call ptr @c_evhttp_connection_base_new(ptr %base, ptr null, ptr %ip, i16 80)
  %opened = icmp ne ptr %conn, null
  br i1 %opened, label %allocate, label %bad
allocate:
  call void @c_evhttp_connection_set_timeout(ptr %conn, i32 5)
  call void @c_evhttp_connection_set_max_body_size(ptr %conn, i64 1048576)
  %slot = call ptr @c_calloc(i64 1, i64 8)
  %memory = icmp ne ptr %slot, null
  br i1 %memory, label %prepare, label %release
prepare:
  store ptr %request, ptr %slot
  %out = call ptr @c_evhttp_request_new(ptr @pod_response, ptr %slot)
  %ok = icmp ne ptr %out, null
  br i1 %ok, label %send, label %release
send:
  %headers = call ptr @c_evhttp_request_get_output_headers(ptr %out)
  call i32 @c_evhttp_add_header(ptr %headers, ptr @host_header, ptr %ip)
  %get = call i32 @c_EVHTTP_REQ_GET()
  %rc = call i32 @c_evhttp_make_request(ptr %conn, ptr %out, i32 %get, ptr %path)
  %sent = icmp eq i32 %rc, 0
  br i1 %sent, label %pending, label %release
pending:
  call void @c_evhttp_connection_set_closecb(ptr %client, ptr @pod_disconnected, ptr %slot)
  call void @c_evhttp_connection_free_on_completion(ptr %conn)
  ret void
release:
  call void @c_evhttp_connection_free(ptr %conn)
  call void @c_free(ptr %slot)
  br label %bad
bad:
  call void @api_error(ptr %request, i32 502)
  ret void
}

define internal i1 @serve_cluster(ptr %http, ptr %db) {
cluster_bind:
  %service_socket = call ptr @c_evhttp_bind_socket_with_handle(ptr %http, ptr @service_address, i16 443)
  %bridge_socket = call ptr @c_evhttp_bind_socket_with_handle(ptr %http, ptr @bridge_address, i16 443)
  %a_bound = icmp ne ptr %service_socket, null
  %b_bound = icmp ne ptr %bridge_socket, null
  %both_bound = and i1 %a_bound, %b_bound
  br i1 %both_bound, label %register_api, label %fail
register_api:
  %api_registered = call i32 @c_sqlite3_exec(ptr %db, ptr @control_plane, ptr null, ptr null, ptr null)
  %api_ok = icmp eq i32 %api_registered, 0
  br i1 %api_ok, label %ok, label %fail
ok:
  ret i1 true
fail:
  ret i1 false
}
@branch_tokens = private constant [17 x i8] c"/tmp/tokens.json\00"
@branch_cert = private constant [13 x i8] c"/tmp/tls.crt\00"
@branch_key = private constant [13 x i8] c"/tmp/tls.key\00"
@cert_var = private constant [12 x i8] c"K8S_IR_CERT\00"
@key_var = private constant [11 x i8] c"K8S_IR_KEY\00"
@token_var = private constant [14 x i8] c"K8S_IR_TOKENS\00"

; Test credentials are created inside the final OCI container after restore.
define internal i1 @secure_restore(ptr %http, ptr %db) {
  %tokens = call ptr @c_json_load_file(ptr @branch_tokens, i64 0, ptr null)
  %valid = icmp ne ptr %tokens, null
  br i1 %valid, label %serialize, label %fail
serialize:
  %text = call ptr @c_json_dumps(ptr %tokens, i64 0)
  call void @c_json_decref(ptr %tokens)
  %encoded = icmp ne ptr %text, null
  br i1 %encoded, label %setup, label %fail
setup:
  %a = call i32 @c_setenv(ptr @cert_var, ptr @branch_cert, i32 1)
  %b = call i32 @c_setenv(ptr @key_var, ptr @branch_key, i32 1)
  %c = call i32 @c_setenv(ptr @token_var, ptr %text, i32 1)
  call void @c_free(ptr %text)
  %ab = or i32 %a, %b
  %abc = or i32 %ab, %c
  %ok = icmp eq i32 %abc, 0
  br i1 %ok, label %configure, label %fail
configure:
  %tls = call i32 @configure_tls(ptr %http, ptr %db)
  %auth = call i1 @configure_auth(ptr %db, i32 %tls)
  br i1 %auth, label %serve, label %fail
serve:
  %result = call i1 @serve_cluster(ptr %http, ptr %db)
  ret i1 %result
fail:
  ret i1 false
}
