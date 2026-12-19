; Share the same prepared renderer across GET, LIST and each watch event.
@table_name = private constant [10 x i8] c"pod_table\00"
@sql_pod_table = external global ptr

define i1 @register_pod_table(ptr %db) {
  %rc = call i32 @c_sqlite3_create_function(ptr %db, ptr @table_name, i32 1, i32 1, ptr null, ptr @render_pods, ptr null, ptr null)
  %ok = icmp eq i32 %rc, 0
  ret i1 %ok
}

define internal void @render_pods(ptr %ctx, i32 %argc, ptr %args) {
  %st = load ptr, ptr @sql_pod_table
  %arg = load ptr, ptr %args
  %doc = call ptr @c_sqlite3_value_text(ptr %arg)
  %rc = call i32 @c_sqlite3_bind_text(ptr %st, i32 1, ptr %doc, i32 -1, ptr null)
  %bound = icmp eq i32 %rc, 0
  br i1 %bound, label %read, label %fail
read:
  %row = call i32 @c_sqlite3_step(ptr %st)
  %ok = icmp eq i32 %row, 100
  br i1 %ok, label %emit, label %fail
emit:
  %text = call ptr @c_sqlite3_column_text(ptr %st, i32 0)
  ; SQLITE_TRANSIENT copies the result before the statement is reset.
  call void @c_sqlite3_result_text(ptr %ctx, ptr %text, i32 -1, ptr inttoptr (i64 -1 to ptr))
  br label %done
fail:
  %db = call ptr @c_sqlite3_context_db_handle(ptr %ctx)
  %msg = call ptr @c_sqlite3_errmsg(ptr %db)
  call void @c_sqlite3_result_error(ptr %ctx, ptr %msg, i32 -1)
  br label %done
done:
  call i32 @c_sqlite3_reset(ptr %st)
  call i32 @c_sqlite3_clear_bindings(ptr %st)
  ret void
}
