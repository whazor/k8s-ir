; Optional bearer identities. Refuse to enable tokens over a plaintext socket.
@tokens_env = private constant [14 x i8] c"K8S_IR_TOKENS\00"
@authorization = private constant [14 x i8] c"Authorization\00"
@bearer = private constant [8 x i8] c"Bearer \00"
@load_tokens = external constant i8
@authorize = external constant i8
@policy = internal global ptr null

define i1 @configure_auth(ptr %db, i32 %tls) {
  %env = call ptr @c_getenv(ptr @tokens_env)
  %local = icmp eq ptr %env, null
  br i1 %local, label %ok, label %check
check:
  %secure = icmp eq i32 %tls, 1
  br i1 %secure, label %prepare, label %fail
prepare:
  %slot = alloca ptr
  %rc = call i32 @c_sqlite3_prepare_v2(ptr %db, ptr @load_tokens, i32 -1, ptr %slot, ptr null)
  %valid = icmp eq i32 %rc, 0
  br i1 %valid, label %load, label %fail
load:
  %st = load ptr, ptr %slot
  %bound = call i32 @c_sqlite3_bind_text(ptr %st, i32 1, ptr %env, i32 -1, ptr null)
  %row = call i32 @c_sqlite3_step(ptr %st)
  call i32 @c_sqlite3_finalize(ptr %st)
  %cleared = call i32 @c_unsetenv(ptr @tokens_env)
  %done = icmp eq i32 %row, 101
  %err = or i32 %bound, %cleared
  %success = icmp eq i32 %err, 0
  %loaded = and i1 %done, %success
  br i1 %loaded, label %compile, label %fail
compile:
  %code = call i32 @c_sqlite3_prepare_v2(ptr %db, ptr @authorize, i32 -1, ptr @policy, ptr null)
  %ready = icmp eq i32 %code, 0
  ret i1 %ready
ok:
  ret i1 true
fail:
  ret i1 false
}

define i32 @access_status(ptr %req) {
  %st = load ptr, ptr @policy
  %local = icmp eq ptr %st, null
  br i1 %local, label %allow, label %header
header:
  %headers = call ptr @c_evhttp_request_get_input_headers(ptr %req)
  %auth = call ptr @c_evhttp_find_header(ptr %headers, ptr @authorization)
  %has = icmp ne ptr %auth, null
  br i1 %has, label %match, label %missing
match:
  %diff = call i32 @c_strncmp(ptr %auth, ptr @bearer, i64 7)
  %valid = icmp eq i32 %diff, 0
  br i1 %valid, label %query, label %missing
query:
  %token = getelementptr i8, ptr %auth, i64 7
  %rc = call i32 @c_sqlite3_bind_text(ptr %st, i32 1, ptr %token, i32 -1, ptr null)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %step, label %clear
step:
  %result = call i32 @c_sqlite3_step(ptr %st)
  %found = icmp eq i32 %result, 100
  br i1 %found, label %read, label %clear
read:
  %value = call i32 @c_sqlite3_column_int(ptr %st, i32 0)
  br label %clear
clear:
  %status = phi i32 [500, %query], [500, %step], [%value, %read]
  call i32 @c_sqlite3_reset(ptr %st)
  call i32 @c_sqlite3_clear_bindings(ptr %st)
  ret i32 %status
allow:
  ret i32 200
missing:
  ret i32 401
}

define i1 @auth_enabled() {
  %st = load ptr, ptr @policy
  %enabled = icmp ne ptr %st, null
  ret i1 %enabled
}
