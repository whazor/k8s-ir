@sql_lookup_env = external global ptr
@empty = private constant [1 x i8] c"\00"

; Kubernetes expands $(name) once, in declaration order. A doubled dollar
; escapes one dollar. Preserve unresolved references literally.
define void @expand_vars(ptr %ctx, i32 %argc, ptr %args) {
entry:
  ; Subpath expressions require every referenced variable to be nonempty.
  %strict = icmp eq i32 %argc, 3
  %value = load ptr, ptr %args
  %envp = getelementptr ptr, ptr %args, i32 1
  %env = load ptr, ptr %envp
  %text = call ptr @c_sqlite3_value_text(ptr %value)
  %vars = call ptr @c_sqlite3_value_text(ptr %env)
  %missing = icmp eq ptr %text, null
  br i1 %missing, label %done, label %init
init:
  %actual = call i64 @c_strlen(ptr %text)
  %expected = call i32 @c_sqlite3_value_bytes(ptr %value)
  %len64 = zext i32 %expected to i64
  %nul = icmp ne i64 %actual, %len64
  br i1 %nul, label %done, label %prepare
prepare:
  %out = call ptr @c_evbuffer_new()
  %st = load ptr, ptr @sql_lookup_env
  call i32 @c_sqlite3_bind_text(ptr %st, i32 1, ptr %vars, i32 -1, ptr null)
  br label %scan
scan:
  %cursor = phi ptr [%text, %prepare], [%rest, %next]
  %dollar = call ptr @c_strchr(ptr %cursor, i32 36)
  %end = icmp eq ptr %dollar, null
  br i1 %end, label %tail, label %prefix
prefix:
  %a = ptrtoint ptr %cursor to i64
  %b = ptrtoint ptr %dollar to i64
  %n = sub i64 %b, %a
  call i32 @c_evbuffer_add(ptr %out, ptr %cursor, i64 %n)
  %after = getelementptr i8, ptr %dollar, i32 1
  %ch = load i8, ptr %after
  %start = getelementptr i8, ptr %dollar, i32 2
  %paren = icmp eq i8 %ch, 40
  br i1 %paren, label %find, label %literal
find:
  %stop = call ptr @c_strchr(ptr %start, i32 41)
  %unclosed = icmp eq ptr %stop, null
  br i1 %unclosed, label %literal, label %lookup
literal:
  call i32 @c_evbuffer_add(ptr %out, ptr %dollar, i64 1)
  %escaped = icmp eq i8 %ch, 36
  %advance = select i1 %escaped, ptr %start, ptr %after
  br label %next
lookup:
  %c = ptrtoint ptr %stop to i64
  %part = sub i64 %c, %b
  %len = sub i64 %part, 2
  %short = trunc i64 %len to i32
  %right = getelementptr i8, ptr %stop, i32 1
  call i32 @c_sqlite3_bind_text(ptr %st, i32 2, ptr %start, i32 %short, ptr null)
  %result = call i32 @c_sqlite3_step(ptr %st)
  %row = icmp eq i32 %result, 100
  br i1 %row, label %found, label %unknown
found:
  %item = call ptr @c_sqlite3_column_text(ptr %st, i32 0)
  %size = call i32 @c_sqlite3_column_bytes(ptr %st, i32 0)
  %bytes = zext i32 %size to i64
  %blank = icmp eq i32 %size, 0
  %undefined = and i1 %strict, %blank
  br i1 %undefined, label %release, label %append
append:
  call i32 @c_evbuffer_add(ptr %out, ptr %item, i64 %bytes)
  br label %reset
unknown:
  br i1 %strict, label %release, label %preserve
preserve:
  %full = add i64 %part, 1
  call i32 @c_evbuffer_add(ptr %out, ptr %dollar, i64 %full)
  br label %reset
reset:
  call i32 @c_sqlite3_reset(ptr %st)
  br label %next
next:
  %rest = phi ptr [%right, %reset], [%advance, %literal]
  %used = call i64 @c_evbuffer_get_length(ptr %out)
  %large = icmp ugt i64 %used, 1048576
  br i1 %large, label %reject, label %scan
reject:
  call void @c_sqlite3_result_error_toobig(ptr %ctx)
  br label %release
tail:
  %remaining = call i64 @c_strlen(ptr %cursor)
  call i32 @c_evbuffer_add(ptr %out, ptr %cursor, i64 %remaining)
  %length = call i64 @c_evbuffer_get_length(ptr %out)
  %buf = call ptr @c_evbuffer_pullup(ptr %out, i64 -1)
  %zero = icmp eq i64 %length, 0
  %src = select i1 %zero, ptr @empty, ptr %buf
  %copy = call ptr @c_strndup(ptr %src, i64 %length)
  %copied = call i64 @c_strlen(ptr %copy)
  %truncated = icmp ne i64 %copied, %length
  br i1 %truncated, label %invalid, label %publish
invalid:
  call void @c_free(ptr %copy)
  br label %release
publish:
  call void @c_sqlite3_result_text(ptr %ctx, ptr %copy, i32 -1, ptr @discard)
  br label %release
release:
  call i32 @c_sqlite3_reset(ptr %st)
  call i32 @c_sqlite3_clear_bindings(ptr %st)
  call void @c_evbuffer_free(ptr %out)
  br label %done
done:
  ret void
}

define internal void @discard(ptr %p) {
  call void @c_free(ptr %p)
  ret void
}
