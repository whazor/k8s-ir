declare void @llvm.memset.p0.i64(ptr, i8, i64, i1 immarg)

define internal i32 @twice(i32 %x) {
  %doubled = mul i32 %x, 2
  ret i32 %doubled
}

define i32 @main() {
  %n = call i64 @c_size_Sample()
  %input = alloca i8, i64 %n, align 16
  %output = alloca i8, i64 %n, align 16
  call void @llvm.memset.p0.i64(ptr %input, i8 0, i64 %n, i1 false)
  %a = call ptr @c_Sample_a(ptr %input)
  store i64 19, ptr %a
  call void @c_transform(ptr %output, ptr %input, ptr @twice, i32 2)
  %b = call ptr @c_Sample_b(ptr %output)
  %value = call i64 @c_read_number(ptr %b)
  %bad_record = icmp ne i64 %value, 42
  %sum = call i8 @c_combine(i8 -100, i8 142)
  %bad_sum = icmp ne i8 %sum, 42
  %failed = or i1 %bad_record, %bad_sum
  %code = zext i1 %failed to i32
  ret i32 %code
}
