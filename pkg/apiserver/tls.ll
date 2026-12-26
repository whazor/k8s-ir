; Optional self-signed serving certificate, also published to each namespace.
@certenv = private constant [12 x i8] c"K8S_IR_CERT\00"
@keyenv = private constant [11 x i8] c"K8S_IR_KEY\00"
@trust = external constant i8

define internal ptr @accept_tls(ptr %base, ptr %ctx) {
  %ssl = call ptr @c_SSL_new(ptr %ctx)
  %bev = call ptr @c_bufferevent_openssl_socket_new(ptr %base, i32 -1, ptr %ssl, i32 2, i32 1)
  ret ptr %bev
}

define i32 @configure_tls(ptr %http, ptr %db) {
  %cert = call ptr @c_getenv(ptr @certenv)
  %key = call ptr @c_getenv(ptr @keyenv)
  %no_c = icmp eq ptr %cert, null
  %no_k = icmp eq ptr %key, null
  %both = and i1 %no_c, %no_k
  br i1 %both, label %plain, label %check
plain:
  ret i32 0
check:
  %missing = or i1 %no_c, %no_k
  br i1 %missing, label %fail, label %context
context:
  %ctx = call ptr @server_context(ptr %http, ptr %cert, ptr %key)
  %valid = icmp ne ptr %ctx, null
  br i1 %valid, label %publish, label %fail
publish:
  ; Serialize only the public certificate even for a combined PEM file.
  %x509 = call ptr @c_SSL_CTX_get0_certificate(ptr %ctx)
  %mem = call ptr @c_BIO_s_mem()
  %bio = call ptr @c_BIO_new(ptr %mem)
  %written = call i32 @c_PEM_write_bio_X509(ptr %bio, ptr %x509)
  %buf = alloca ptr
  %size = call i64 @c_BIO_ctrl(ptr %bio, i32 3, i64 0, ptr %buf)
  %len = trunc i64 %size to i32
  %encoded = icmp eq i32 %written, 1
  br i1 %encoded, label %prepare, label %fail
prepare:
  %slot = alloca ptr
  %rc = call i32 @c_sqlite3_prepare_v2(ptr %db, ptr @trust, i32 -1, ptr %slot, ptr null)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %install, label %fail
install:
  %st = load ptr, ptr %slot
  %pem = load ptr, ptr %buf
  call i32 @c_sqlite3_bind_text(ptr %st, i32 1, ptr %pem, i32 %len, ptr null)
  %row = call i32 @c_sqlite3_step(ptr %st)
  call i32 @c_sqlite3_finalize(ptr %st)
  call i32 @c_BIO_free(ptr %bio)
  %done = icmp eq i32 %row, 101
  br i1 %done, label %enable, label %fail
enable:
  ret i32 1
fail:
  ret i32 -1
}

define ptr @server_context(ptr %http, ptr %cert, ptr %key) {
context:
  %method = call ptr @c_TLS_server_method()
  %ctx = call ptr @c_SSL_CTX_new(ptr %method)
  %null = icmp eq ptr %ctx, null
  br i1 %null, label %fail, label %load
load:
  %c = call i32 @c_SSL_CTX_use_certificate_chain_file(ptr %ctx, ptr %cert)
  %k = call i32 @c_SSL_CTX_use_PrivateKey_file(ptr %ctx, ptr %key, i32 1)
  %match = call i32 @c_SSL_CTX_check_private_key(ptr %ctx)
  %pair = and i32 %c, %k
  %good = and i32 %pair, %match
  %valid = icmp eq i32 %good, 1
  br i1 %valid, label %ready, label %fail
ready:
  call void @c_evhttp_set_bevcb(ptr %http, ptr @accept_tls, ptr %ctx)
  ret ptr %ctx
fail:
  ret ptr null
}
