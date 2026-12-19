declare i1 @reconcile(ptr)
declare i1 @run_dispatch(ptr, ptr)
declare i1 @run_read_dispatch(ptr, ptr)

; Only the dispatch SELECT that signals workload mutations returns rows.
define internal i1 @controller(ptr %db, ptr %stmt) {
  %ok = call i1 @reconcile(ptr %db)
  ret i1 %ok
}

define i1 @dispatch_request(ptr %db, i1 %get) {
  %run = select i1 %get, ptr @run_read_dispatch, ptr @run_dispatch
  %ok = call i1 %run(ptr %db, ptr @controller)
  ret i1 %ok
}

@uuid_fn = private constant [8 x i8] c"uuid_v4\00"
@sort_fn = private constant [12 x i8] c"sorted_json\00"
@hash_fn = private constant [14 x i8] c"template_hash\00"
@hex = private constant [16 x i8] c"0123456789abcdef"
declare i1 @register_pod_table(ptr)
define i1 @register_uuid(ptr %db) {
  %rc = call i32 @c_sqlite3_create_function(ptr %db, ptr @uuid_fn, i32 0, i32 1, ptr null, ptr @uuid_v4, ptr null, ptr null)
  %h = call i32 @c_sqlite3_create_function(ptr %db, ptr @hash_fn, i32 1, i32 1, ptr null, ptr @template_hash, ptr null, ptr null)
  %sort = call i32 @c_sqlite3_create_function(ptr %db, ptr @sort_fn, i32 1, i32 1, ptr null, ptr @sorted_json, ptr null, ptr null)
  %registered = or i32 %h, %rc
  %all = or i32 %registered, %sort
  %ok = icmp eq i32 %all, 0
  %table = call i1 @register_pod_table(ptr %db)
  %ready = and i1 %ok, %table
  ret i1 %ready
}

; FNV-1a over the serialized Pod template. The label is stable across
; scaling and distinct from the generated UID used for ownership.
define internal void @template_hash(ptr %ctx, i32 %argc, ptr %args) {
entry:
  %arg = load ptr, ptr %args
  %p = call ptr @c_sqlite3_value_text(ptr %arg)
  %len = call i32 @c_sqlite3_value_bytes(ptr %arg)
  br label %loop
loop:
  %i = phi i32 [0, %entry], [%next, %step]
  %hash = phi i32 [2166136261, %entry], [%new, %step]
  %end = icmp eq i32 %i, %len
  br i1 %end, label %done, label %step
step:
  %addr = getelementptr i8, ptr %p, i32 %i
  %byte = load i8, ptr %addr
  %v = zext i8 %byte to i32
  %mixed = xor i32 %hash, %v
  %new = mul i32 %mixed, 16777619
  %next = add i32 %i, 1
  br label %loop
done:
  call void @c_sqlite3_result_int(ptr %ctx, i32 %hash)
  ret void
}

; RFC 9562 version 4, with the variant and version in network byte order.
define internal void @uuid_v4(ptr %ctx, i32 %argc, ptr %args) {
entry:
  %bytes = alloca [16 x i8]
  %result = call ptr @c_calloc(i64 37, i64 1)
  %allocated = icmp ne ptr %result, null
  br i1 %allocated, label %generate, label %done
generate:
  call void @c_sqlite3_randomness(i32 16, ptr %bytes)
  %six = getelementptr i8, ptr %bytes, i32 6
  %version = load i8, ptr %six
  %low = and i8 %version, 15
  %v4 = or i8 %low, 64
  store i8 %v4, ptr %six
  %eight = getelementptr i8, ptr %bytes, i32 8
  %variant = load i8, ptr %eight
  %bits = and i8 %variant, 63
  %rfc = or i8 %bits, -128
  store i8 %rfc, ptr %eight
  br label %loop
loop:
  %i = phi i32 [0, %generate], [%next, %write]
  %p = phi ptr [%result, %generate], [%after, %write]
  switch i32 %i, label %write [i32 4, label %dash i32 6, label %dash i32 8, label %dash i32 10, label %dash]
dash:
  store i8 45, ptr %p
  %following = getelementptr i8, ptr %p, i32 1
  br label %write
write:
  %out = phi ptr [%following, %dash], [%p, %loop]
  %src = getelementptr i8, ptr %bytes, i32 %i
  %byte = load i8, ptr %src
  %h = lshr i8 %byte, 4
  %l = and i8 %byte, 15
  %hp = getelementptr i8, ptr @hex, i8 %h
  %lp = getelementptr i8, ptr @hex, i8 %l
  %high = load i8, ptr %hp
  %last = load i8, ptr %lp
  store i8 %high, ptr %out
  %second = getelementptr i8, ptr %out, i32 1
  store i8 %last, ptr %second
  %after = getelementptr i8, ptr %out, i32 2
  %next = add i32 %i, 1
  %more = icmp ult i32 %next, 16
  br i1 %more, label %loop, label %return
return:
  call void @c_sqlite3_result_text(ptr %ctx, ptr %result, i32 36, ptr @free_text)
  br label %done
done:
  ret void
}
define internal void @free_text(ptr %p) {
  call void @c_free(ptr %p)
  ret void
}

; ControllerRevision.Data is compared byte-for-byte with a sorted JSON patch.
define internal void @sorted_json(ptr %ctx, i32 %argc, ptr %args) {
  %arg = load ptr, ptr %args
  %data = call ptr @c_sqlite3_value_text(ptr %arg)
  %n = call i32 @c_sqlite3_value_bytes(ptr %arg)
  %len = zext i32 %n to i64
  %obj = call ptr @c_json_loadb(ptr %data, i64 %len, i64 0, ptr null)
  %parsed = icmp ne ptr %obj, null
  br i1 %parsed, label %encode, label %fail
encode:
  %compact = call i32 @c_JSON_COMPACT()
  %sorted = call i32 @c_JSON_SORT_KEYS()
  %flags = or i32 %compact, %sorted
  %options = zext i32 %flags to i64
  %out = call ptr @c_json_dumps(ptr %obj, i64 %options)
  call void @c_json_decref(ptr %obj)
  %ok = icmp ne ptr %out, null
  br i1 %ok, label %done, label %fail
done:
  call void @c_sqlite3_result_text(ptr %ctx, ptr %out, i32 -1, ptr @free_text)
  ret void
fail:
  call void @c_sqlite3_result_error(ptr %ctx, ptr @sort_fn, i32 -1)
  ret void
}
