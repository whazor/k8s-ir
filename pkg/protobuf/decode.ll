; Descriptors are generated from the pinned Kubernetes proto2 declarations.
; Entry zero holds the largest legal index. All slices borrow the HTTP body.
%field = type { ptr, i32, ptr }
%wire = type { i32, ptr, i64 }

define internal i1 @varint(ptr %cursor, ptr %end, ptr %value) {
entry:
  %p = load ptr, ptr %cursor
  br label %loop
loop:
  %at = phi ptr [%p, %entry], [%after, %more]
  %shift = phi i64 [0, %entry], [%inc, %more]
  %bits = phi i64 [0, %entry], [%sum, %more]
  %fits = icmp ult ptr %at, %end
  br i1 %fits, label %read, label %fail
read:
  %byte = load i8, ptr %at
  %last = icmp eq i64 %shift, 63
  %over = icmp ugt i8 %byte, 1
  %bad = and i1 %last, %over
  br i1 %bad, label %fail, label %accumulate
accumulate:
  %lo = and i8 %byte, 127
  %u = zext i8 %lo to i64
  %mask = shl i64 %u, %shift
  %sum = or i64 %bits, %mask
  %after = getelementptr i8, ptr %at, i64 1
  %cont = icmp slt i8 %byte, 0
  br i1 %cont, label %more, label %done
more:
  %inc = add i64 %shift, 7
  br label %loop
done:
  store ptr %after, ptr %cursor
  store i64 %sum, ptr %value
  ret i1 true
fail:
  ret i1 false
}

define internal %wire @next(ptr %cursor, ptr %end) {
  %buf = alloca i64
  %ok = call i1 @varint(ptr %cursor, ptr %end, ptr %buf)
  br i1 %ok, label %key, label %fail
key:
  %k = load i64, ptr %buf
  %t = trunc i64 %k to i32
  %type = and i32 %t, 7
  %within = icmp ule i64 %k, 4294967295
  %valid = icmp uge i64 %k, 8
  %both = and i1 %within, %valid
  br i1 %both, label %which, label %fail
which:
  switch i32 %type, label %fail [i32 0, label %int
                                 i32 2, label %int
                                 i32 1, label %size
                                 i32 5, label %size]
int:
  %read = call i1 @varint(ptr %cursor, ptr %end, ptr %buf)
  br i1 %read, label %num, label %fail
num:
  %v = load i64, ptr %buf
  %length = icmp eq i32 %type, 2
  br i1 %length, label %slice, label %done
size:
  %wide = icmp eq i32 %type, 1
  %width = select i1 %wide, i64 8, i64 4
  br label %slice
slice:
  %n = phi i64 [%width, %size], [%v, %num]
  %start = load ptr, ptr %cursor
  %a = ptrtoint ptr %start to i64
  %b = ptrtoint ptr %end to i64
  %available = sub i64 %b, %a
  %fits = icmp ule i64 %n, %available
  br i1 %fits, label %take, label %fail
take:
  %after = getelementptr i8, ptr %start, i64 %n
  store ptr %after, ptr %cursor
  br label %done
done:
  %p = phi ptr [null, %num], [%start, %take]
  %val = phi i64 [%v, %num], [%n, %take]
  %one = insertvalue %wire zeroinitializer, i32 %t, 0
  %two = insertvalue %wire %one, ptr %p, 1
  %out = insertvalue %wire %two, i64 %val, 2
  ret %wire %out
fail:
  ret %wire zeroinitializer
}

; A container is allocated lazily on the first repeated or map entry.
define internal ptr @container(ptr %obj, ptr %name, i1 %map) {
  %old = call ptr @c_json_object_get(ptr %obj, ptr %name)
  %has = icmp ne ptr %old, null
  br i1 %has, label %found, label %create
found:
  ret ptr %old
create:
  br i1 %map, label %dict, label %list
dict:
  %d = call ptr @c_json_object()
  br label %set
list:
  %l = call ptr @c_json_array()
  br label %set
set:
  %c = phi ptr [%d, %dict], [%l, %list]
  %rc = call i32 @c_json_object_set_new(ptr %obj, ptr %name, ptr %c)
  %ok = icmp eq i32 %rc, 0
  %result = select i1 %ok, ptr %c, ptr null
  ret ptr %result
}

@key = private constant [4 x i8] c"key\00"
@value = private constant [6 x i8] c"value\00"

define internal ptr @decode(ptr %table, ptr %bytes, i64 %length, i32 %depth, ptr %budget) {
entry:
  %cursor = alloca ptr
  store ptr %bytes, ptr %cursor
  %end = getelementptr i8, ptr %bytes, i64 %length
  %limitp = getelementptr %field, ptr %table, i32 0, i32 1
  %limit = load i32, ptr %limitp
  %obj = call ptr @c_json_object()
  %deep = icmp uge i32 %depth, 64
  br i1 %deep, label %fail, label %loop
loop:
  %at = load ptr, ptr %cursor
  %done = icmp eq ptr %at, %end
  br i1 %done, label %finish, label %read
read:
  %left = load i32, ptr %budget
  %remaining = sub i32 %left, 1
  store i32 %remaining, ptr %budget
  %exhausted = icmp eq i32 %left, 0
  %wireval = call %wire @next(ptr %cursor, ptr %end)
  %tag = extractvalue %wire %wireval, 0
  %bad = icmp eq i32 %tag, 0
  %invalid = or i1 %bad, %exhausted
  br i1 %invalid, label %fail, label %field
field:
  %id = lshr i32 %tag, 3
  %known = icmp ule i32 %id, %limit
  br i1 %known, label %descriptor, label %loop
descriptor:
  %row = getelementptr %field, ptr %table, i32 %id
  %name = load ptr, ptr %row
  %flags_ptr = getelementptr %field, ptr %row, i32 0, i32 1
  %flags = load i32, ptr %flags_ptr
  %kind = and i32 %flags, 15
  %skip = icmp eq i32 %kind, 0
  br i1 %skip, label %loop, label %check
check:
  %data = extractvalue %wire %wireval, 1
  %v = extractvalue %wire %wireval, 2
  %type = and i32 %tag, 7
  %number = icmp ult i32 %kind, 3
  %floating = icmp eq i32 %kind, 5
  %complex = select i1 %floating, i32 1, i32 2
  %expected = select i1 %number, i32 0, i32 %complex
  %matches = icmp eq i32 %type, %expected
  br i1 %matches, label %omit, label %fail
omit:
  %zero = icmp eq i64 %v, 0
  %omit_bit = and i32 %flags, 64
  %optional = icmp ne i32 %omit_bit, 0
  %empty = and i1 %optional, %zero
  br i1 %empty, label %loop, label %convert
convert:
  switch i32 %kind, label %nested [i32 1, label %integer
                                    i32 2, label %bool
                                    i32 3, label %string
                                    i32 4, label %base64
                                    i32 5, label %real
                                    i32 6, label %raw]
integer:
  %i = call ptr @c_json_integer(i64 %v)
  br label %assign
bool:
  %yes = call ptr @c_json_true()
  %no = call ptr @c_json_false()
  %b = select i1 %zero, ptr %no, ptr %yes
  br label %assign
string:
  %s = call ptr @c_json_stringn(ptr %data, i64 %v)
  br label %assign
base64:
  %len = trunc i64 %v to i32
  %space = add i64 %v, 3
  %buf = call ptr @c_calloc(i64 %space, i64 2)
  %ok = icmp ne ptr %buf, null
  br i1 %ok, label %encode, label %fail
encode:
  %used = call i32 @c_EVP_EncodeBlock(ptr %buf, ptr %data, i32 %len)
  %count = zext i32 %used to i64
  %binary = call ptr @c_json_stringn(ptr %buf, i64 %count)
  call void @c_free(ptr %buf)
  br label %assign
real:
  %f = load double, ptr %data, align 1
  %r = call ptr @c_json_real(double %f)
  br label %assign
raw:
  %opt = call i32 @c_JSON_DECODE_ANY()
  %opts = zext i32 %opt to i64
  %j = call ptr @c_json_loadb(ptr %data, i64 %v, i64 %opts, ptr null)
  br label %assign
nested:
  %cp = getelementptr %field, ptr %row, i32 0, i32 2
  %child = load ptr, ptr %cp
  %d = add i32 %depth, 1
  %o = call ptr @decode(ptr %child, ptr %data, i64 %v, i32 %d, ptr %budget)
  br label %assign
assign:
  %val = phi ptr [%i, %integer], [%b, %bool], [%s, %string], [%binary, %encode], [%r, %real], [%j, %raw], [%o, %nested]
  %null = icmp eq ptr %val, null
  br i1 %null, label %fail, label %store
store:
  %map = icmp eq i32 %kind, 8
  %mode = and i32 %flags, 48
  br i1 %map, label %entry_pair, label %embedded
embedded:
  %inline_bit = and i32 %flags, 128
  %flatten = icmp ne i32 %inline_bit, 0
  br i1 %flatten, label %inline, label %format
inline:
  %merge = call i32 @c_json_object_update(ptr %obj, ptr %val)
  call void @c_json_decref(ptr %val)
  br label %check_rc
entry_pair:
  %dest = call ptr @container(ptr %obj, ptr %name, i1 true)
  %k = call ptr @c_json_object_get(ptr %val, ptr @key)
  %str = call ptr @c_json_string_value(ptr %k)
  %elem = call ptr @c_json_object_get(ptr %val, ptr @value)
  %has_key = icmp ne ptr %str, null
  %has_value = icmp ne ptr %elem, null
  %pair = and i1 %has_key, %has_value
  br i1 %pair, label %pair_ok, label %pair_error
pair_error:
  call void @c_json_decref(ptr %val)
  br label %fail
pair_ok:
  %copy = call ptr @c_json_incref(ptr %elem)
  %m = call i32 @c_json_object_set_new(ptr %dest, ptr %str, ptr %copy)
  call void @c_json_decref(ptr %val)
  br label %check_rc
format:
  switch i32 %mode, label %unwrap [i32 0, label %single
                                    i32 16, label %array]
unwrap:
  call void @c_json_decref(ptr %obj)
  ret ptr %val
single:
  %a = call i32 @c_json_object_set_new(ptr %obj, ptr %name, ptr %val)
  br label %check_rc
array:
  %list = call ptr @container(ptr %obj, ptr %name, i1 false)
  %z = call i32 @c_json_array_append_new(ptr %list, ptr %val)
  br label %check_rc
check_rc:
  %rc = phi i32 [%merge, %inline], [%m, %pair_ok], [%a, %single], [%z, %array]
  %good = icmp eq i32 %rc, 0
  br i1 %good, label %loop, label %fail
finish:
  %union = icmp eq ptr %table, @pb_IntOrString
  br i1 %union, label %int_or_string, label %complete
int_or_string:
  %discriminator = call ptr @c_json_object_get(ptr %obj, ptr @f_IntOrString_1)
  %variant = call i64 @c_json_integer_value(ptr %discriminator)
  %known_variant = icmp ult i64 %variant, 2
  br i1 %known_variant, label %choose_variant, label %fail
choose_variant:
  %numeric = icmp eq i64 %variant, 0
  %member = select i1 %numeric, ptr @f_IntOrString_2, ptr @f_IntOrString_3
  %part = call ptr @c_json_object_get(ptr %obj, ptr %member)
  %result = call ptr @c_json_incref(ptr %part)
  call void @c_json_decref(ptr %obj)
  ret ptr %result
complete:
  ret ptr %obj
fail:
  call void @c_json_decref(ptr %obj)
  ret ptr null
}

@magic = private constant [4 x i8] c"k8s\00"
; Decode runtime.Unknown only when the prefix is present. A malformed or
; unsupported envelope falls through to JSON validation, which rejects it.
define ptr @protobuf_json(ptr %body, i32 %n) {
entry:
  %cursor = alloca ptr
  %budget = alloca i32
  store i32 65536, ptr %budget
  %enough = icmp uge i32 %n, 8
  br i1 %enough, label %magic, label %fail
magic:
  %cmp = call i32 @c_memcmp(ptr %body, ptr @magic, i64 4)
  %match = icmp eq i32 %cmp, 0
  br i1 %match, label %start, label %fail
start:
  %begin = getelementptr i8, ptr %body, i64 4
  %end = getelementptr i8, ptr %body, i32 %n
  store ptr %begin, ptr %cursor
  br label %loop
loop:
  %meta = phi %wire [zeroinitializer, %start], [%m, %again]
  %raw = phi %wire [zeroinitializer, %start], [%r, %again]
  %field = call %wire @next(ptr %cursor, ptr %end)
  %id = extractvalue %wire %field, 0
  %valid = icmp ne i32 %id, 0
  br i1 %valid, label %again, label %fail
again:
  %is_meta = icmp eq i32 %id, 10
  %is_raw = icmp eq i32 %id, 18
  %m = select i1 %is_meta, %wire %field, %wire %meta
  %r = select i1 %is_raw, %wire %field, %wire %raw
  %here = load ptr, ptr %cursor
  %done = icmp eq ptr %here, %end
  br i1 %done, label %unpack, label %loop
unpack:
  %header = extractvalue %wire %m, 1
  %bytes = extractvalue %wire %r, 1
  %a = icmp ne ptr %header, null
  %b = icmp ne ptr %bytes, null
  %complete = and i1 %a, %b
  br i1 %complete, label %identify, label %fail
identify:
  %size = extractvalue %wire %m, 2
  %tm = call ptr @decode(ptr @pb_TypeMeta, ptr %header, i64 %size, i32 0, ptr %budget)
  %k = call ptr @c_json_object_get(ptr %tm, ptr @f_TypeMeta_2)
  %kind = call ptr @c_json_string_value(ptr %k)
  %ok = icmp ne ptr %kind, null
  br i1 %ok, label %choose, label %discard
choose:
  %schema = call ptr @schema_for(ptr %kind)
  %recognized = icmp ne ptr %schema, null
  br i1 %recognized, label %convert, label %discard
convert:
  %len = extractvalue %wire %r, 2
  %obj = call ptr @decode(ptr %schema, ptr %bytes, i64 %len, i32 0, ptr %budget)
  %parsed = icmp ne ptr %obj, null
  br i1 %parsed, label %serialize, label %discard
serialize:
  %updated = call i32 @c_json_object_update(ptr %obj, ptr %tm)
  %opt = call i32 @c_JSON_COMPACT()
  %opts = zext i32 %opt to i64
  %json = call ptr @c_json_dumps(ptr %obj, i64 %opts)
  call void @c_json_decref(ptr %obj)
  call void @c_json_decref(ptr %tm)
  ret ptr %json
discard:
  call void @c_json_decref(ptr %tm)
  br label %fail
fail:
  ret ptr null
}
