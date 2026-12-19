; Parse the request target once. SQLite borrows slices only until the
; statement steps and all bindings have been cleared.
@sql_input = external global ptr
declare ptr @protobuf_json(ptr, i32)
@slash = private constant [2 x i8] c"/\00"
@empty = private constant [1 x i8] zeroinitializer
@core = private constant [9 x i8] c"/api/v1/\00"
@group = private constant [7 x i8] c"/apis/\00"
@namespaces = private constant [11 x i8] c"namespaces\00"
@status = private constant [7 x i8] c"status\00"
@finalize = private constant [9 x i8] c"finalize\00"
@scale = private constant [6 x i8] c"scale\00"
@proxy = private constant [6 x i8] c"proxy\00"
@pods = private constant [5 x i8] c"pods\00"
@eviction = private constant [9 x i8] c"eviction\00"
@log = private constant [4 x i8] c"log\00"
@attach = private constant [7 x i8] c"attach\00"
@exec = private constant [5 x i8] c"exec\00"
@csr = private constant [27 x i8] c"certificatesigningrequests\00"
@approval = private constant [9 x i8] c"approval\00"
@statefulsets = private constant [13 x i8] c"statefulsets\00"
@deployments = private constant [12 x i8] c"deployments\00"
@controllers = private constant [23 x i8] c"replicationcontrollers\00"
@replicasets = private constant [12 x i8] c"replicasets\00"

define internal i1 @equal(ptr %s, ptr %expected) {
  %absent = icmp eq ptr %s, null
  %value = select i1 %absent, ptr @empty, ptr %s
  %diff = call i32 @c_strcmp(ptr %value, ptr %expected)
  %matches = icmp eq i32 %diff, 0
  ret i1 %matches
}

define internal i32 @resource_path(ptr %st, ptr %path) {
  %cursor = alloca ptr
  %corecmp = call i32 @c_strncmp(ptr %path, ptr @core, i64 8)
  %iscore = icmp eq i32 %corecmp, 0
  br i1 %iscore, label %legacy, label %check_group
legacy:
  %v1 = getelementptr i8, ptr %path, i64 5
  %after = getelementptr i8, ptr %path, i64 7
  br label %split
check_group:
  %cmp = call i32 @c_strncmp(ptr %path, ptr @group, i64 6)
  %grouped = icmp eq i32 %cmp, 0
  br i1 %grouped, label %group_name, label %other
group_name:
  %prefix = getelementptr i8, ptr %path, i64 6
  %separator = call ptr @c_strchr(ptr %prefix, i32 47)
  %none = icmp eq ptr %separator, null
  br i1 %none, label %other, label %group_version
group_version:
  %version = getelementptr i8, ptr %separator, i64 1
  %boundary = call ptr @c_strchr(ptr %version, i32 47)
  %discovery = icmp eq ptr %boundary, null
  br i1 %discovery, label %other, label %split
split:
  %ver = phi ptr [%v1, %legacy], [%prefix, %group_version]
  %stop = phi ptr [%after, %legacy], [%boundary, %group_version]
  store i8 0, ptr %stop
  %rest = getelementptr i8, ptr %stop, i64 1
  store ptr %rest, ptr %cursor
  %a = call ptr @c_strsep(ptr %cursor, ptr @slash)
  %b = call ptr @c_strsep(ptr %cursor, ptr @slash)
  %c = call ptr @c_strsep(ptr %cursor, ptr @slash)
  %d = call ptr @c_strsep(ptr %cursor, ptr @slash)
  %e = call ptr @c_strsep(ptr %cursor, ptr @slash)
  %trailing = load ptr, ptr %cursor
  %extra = icmp ne ptr %trailing, null
  %proxy = call i1 @equal(ptr %e, ptr @proxy)
  %not_proxy = xor i1 %proxy, true
  %too_deep = and i1 %extra, %not_proxy
  br i1 %too_deep, label %other, label %scope
scope:
  %ns = call i1 @equal(ptr %a, ptr @namespaces)
  %third = icmp ne ptr %c, null
  %has_scope = and i1 %ns, %third
  br i1 %has_scope, label %qualified, label %global
global:
  ; SQL checks declared status subresources after resolving the group and version.
  %status_sub = call i1 @equal(ptr %c, ptr @status)
  %single = icmp eq ptr %d, null
  %ordinary = xor i1 %third, true
  %request = call i1 @equal(ptr %a, ptr @csr)
  %approve = call i1 @equal(ptr %c, ptr @approval)
  %decision = or i1 %approve, %status_sub
  %csr_path = and i1 %request, %decision
  %plain_or_status = or i1 %ordinary, %status_sub
  %global_resource = or i1 %plain_or_status, %csr_path
  %correct = and i1 %single, %global_resource
  br i1 %correct, label %bind, label %other
qualified:
  %status = call i1 @equal(ptr %c, ptr @status)
  %finalize = call i1 @equal(ptr %c, ptr @finalize)
  %special = or i1 %status, %finalize
  %first = load i8, ptr %b
  %missing = icmp eq i8 %first, 0
  br i1 %missing, label %other, label %nonempty
nonempty:
  br i1 %special, label %namespace_sub, label %scoped
namespace_sub:
  %deep = icmp ne ptr %d, null
  br i1 %deep, label %other, label %bind
scoped:
  %plain = icmp eq ptr %e, null
  %scale = call i1 @equal(ptr %e, ptr @scale)
  %dep = call i1 @equal(ptr %c, ptr @deployments)
  %rs = call i1 @equal(ptr %c, ptr @replicasets)
  %sts = call i1 @equal(ptr %c, ptr @statefulsets)
  %replicated = or i1 %dep, %rs
  %isrc = call i1 @equal(ptr %c, ptr @controllers)
  %apps = or i1 %replicated, %sts
  %scalable = or i1 %apps, %isrc
  %scale_path = and i1 %scale, %scalable
  %islog = call i1 @equal(ptr %e, ptr @log)
  %ispod = call i1 @equal(ptr %c, ptr @pods)
  %isexec = call i1 @equal(ptr %e, ptr @exec)
  %isattach = call i1 @equal(ptr %e, ptr @attach)
  %connect = or i1 %isexec, %isattach
  %io = or i1 %islog, %connect
  %stream = or i1 %io, %proxy
  %podstatus = call i1 @equal(ptr %e, ptr @status)
  %evict = call i1 @equal(ptr %e, ptr @eviction)
  %lifecycle = or i1 %evict, %podstatus
  %podsub = or i1 %stream, %lifecycle
  %podlog = and i1 %podsub, %ispod
  %supported = or i1 %podlog, %podstatus
  %regular = or i1 %plain, %scale_path
  %valid = or i1 %regular, %supported
  br i1 %valid, label %bind, label %other
bind:
  %namespace = phi ptr [@empty, %global], [@empty, %namespace_sub], [%b, %scoped]
  %resource = phi ptr [%a, %global], [%a, %namespace_sub], [%c, %scoped]
  %item = phi ptr [%b, %global], [%b, %namespace_sub], [%d, %scoped]
  %sub = phi ptr [%c, %global], [%c, %namespace_sub], [%e, %scoped]
  %r1 = call i32 @c_sqlite3_bind_text(ptr %st, i32 5, ptr %ver, i32 -1, ptr null)
  %r2 = call i32 @c_sqlite3_bind_text(ptr %st, i32 6, ptr %namespace, i32 -1, ptr null)
  %r3 = call i32 @c_sqlite3_bind_text(ptr %st, i32 7, ptr %resource, i32 -1, ptr null)
  %r4 = call i32 @c_sqlite3_bind_text(ptr %st, i32 8, ptr %item, i32 -1, ptr null)
  %r5 = call i32 @c_sqlite3_bind_text(ptr %st, i32 9, ptr %sub, i32 -1, ptr null)
  %u = or i32 %r1, %r2
  %v = or i32 %r3, %r4
  %w = or i32 %u, %v
  %rc = or i32 %w, %r5
  ret i32 %rc
other:
  ; Static discovery endpoints only need the normalized path.
  ret i32 0
}

define i1 @route_request(ptr %db, i32 %method, ptr %uri, ptr %body, i32 %n, ptr %media, ptr %accept) {
entry:
  %st = load ptr, ptr @sql_input
  %split = call ptr @c_strchr(ptr %uri, i32 63)
  %has = icmp ne ptr %split, null
  br i1 %has, label %query, label %plain
query:
  %query_start = getelementptr i8, ptr %split, i64 1
  %offset = ptrtoint ptr %split to i64
  %start = ptrtoint ptr %uri to i64
  %pathlen = sub i64 %offset, %start
  br label %trim
plain:
  %len = call i64 @c_strlen(ptr %uri)
  br label %trim
trim:
  %size = phi i64 [%pathlen, %query], [%len, %plain]
  %params = phi ptr [%query_start, %query], [@empty, %plain]
  %nonempty = icmp ugt i64 %size, 0
  br i1 %nonempty, label %normalize, label %failed
normalize:
  %last = sub i64 %size, 1
  %tail = getelementptr i8, ptr %uri, i64 %last
  %ch = load i8, ptr %tail
  %slash = icmp eq i8 %ch, 47
  %bytes = select i1 %slash, i64 %last, i64 %size
  %length = trunc i64 %bytes to i32
  %path = call ptr @c_strndup(ptr %uri, i64 %bytes)
  %allocated = icmp ne ptr %path, null
  br i1 %allocated, label %bind, label %failed
bind:
  %a = call i32 @c_sqlite3_bind_int(ptr %st, i32 1, i32 %method)
  %b = call i32 @c_sqlite3_bind_text(ptr %st, i32 2, ptr %uri, i32 %length, ptr null)
  %c = call i32 @c_sqlite3_bind_text(ptr %st, i32 3, ptr %params, i32 -1, ptr null)
  %json = call ptr @protobuf_json(ptr %body, i32 %n)
  %decoded = icmp ne ptr %json, null
  %payload = select i1 %decoded, ptr %json, ptr %body
  %payload_len = select i1 %decoded, i32 -1, i32 %n
  %d = call i32 @c_sqlite3_bind_text(ptr %st, i32 4, ptr %payload, i32 %payload_len, ptr null)
  %mime = call i32 @c_sqlite3_bind_text(ptr %st, i32 10, ptr %media, i32 -1, ptr null)
  %accept_rc = call i32 @c_sqlite3_bind_text(ptr %st, i32 11, ptr %accept, i32 -1, ptr null)
  %e = call i32 @resource_path(ptr %st, ptr %path)
  %ab = or i32 %a, %b
  %cd = or i32 %c, %d
  %abcd = or i32 %ab, %cd
  %header_rc = or i32 %mime, %accept_rc
  %parsed = or i32 %abcd, %e
  %all = or i32 %parsed, %header_rc
  %ready = icmp eq i32 %all, 0
  br i1 %ready, label %save, label %release
save:
  %saved = call i32 @c_sqlite3_step(ptr %st)
  %done = icmp eq i32 %saved, 101
  br label %release
release:
  %success = phi i1 [false, %bind], [%done, %save]
  call i32 @c_sqlite3_reset(ptr %st)
  call i32 @c_sqlite3_clear_bindings(ptr %st)
  call void @c_free(ptr %json)
  call void @c_free(ptr %path)
  ret i1 %success
failed:
  ret i1 false
}
