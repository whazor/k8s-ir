@root = private constant [7 x i8] c"--root\00"
@state = private constant [6 x i8] c"state\00"
@manager = private constant [26 x i8] c"--cgroup-manager=disabled\00"
@exec = private constant [5 x i8] c"exec\00"
@end = private constant [3 x i8] c"--\00"
@null = private constant [10 x i8] c"/dev/null\00"
@separator = private constant [2 x i8] c"&\00"
@command = private constant [9 x i8] c"command=\00"
@success = private constant [21 x i8] c"{\22status\22:\22Success\22}\00"
@failure = private constant [48 x i8] c"{\22status\22:\22Failure\22,\22message\22:\22command failed\22}\00"

@crun = external constant i8
declare i32 @websocket(ptr, i1)
declare void @ws_frames(ptr, ptr, i64, i8)
declare void @ws_reply(ptr, ptr)
declare i32 @log_fd()
declare i64 @log_read(i32, ptr)

; Output-only WebSocket exec. The server event loop owns the slots until
; SIGCHLD, including after disconnect. Only the child parses the argv array.
%Job = type {i32, ptr, i32, i32, i32}
@jobs = internal global [64 x %Job] zeroinitializer

define internal ptr @find_job(i32 %wanted) {
entry:
  br label %loop
loop:
  %i = phi i64 [0, %entry], [%next, %advance]
  %slot = getelementptr %Job, ptr @jobs, i64 %i
  %pid = load i32, ptr %slot
  %match = icmp eq i32 %pid, %wanted
  br i1 %match, label %found, label %advance
advance:
  %next = add i64 %i, 1
  %more = icmp ult i64 %next, 64
  br i1 %more, label %loop, label %end
found:
  ret ptr %slot
end:
  ret ptr null
}

define internal void @disconnect(ptr %conn, ptr %slot) {
  %request = getelementptr %Job, ptr %slot, i32 0, i32 1
  store ptr null, ptr %request
  %pid = load i32, ptr %slot
  %valid = icmp sgt i32 %pid, 1
  br i1 %valid, label %stop, label %done
stop:
  %term = call i32 @c_SIGTERM()
  call i32 @c_kill(i32 %pid, i32 %term)
  br label %done
done:
  ret void
}

define void @exec_request(ptr %req, ptr %cid) {
  %version = call i32 @websocket(ptr %req, i1 true)
  %valid = icmp sgt i32 %version, 0
  br i1 %valid, label %check, label %invalid
check:
  %uri = call ptr @c_evhttp_request_get_uri(ptr %req)
  %q = call ptr @c_strchr(ptr %uri, i32 63)
  %has = icmp ne ptr %q, null
  br i1 %has, label %acquire, label %invalid
acquire:
  %slot = call ptr @find_job(i32 0)
  %full = icmp eq ptr %slot, null
  br i1 %full, label %busy, label %logs
logs:
  %out = call i32 @log_fd()
  %err = call i32 @log_fd()
  %a = icmp sgt i32 %out, 2
  %b = icmp sgt i32 %err, 2
  %ok = and i1 %a, %b
  br i1 %ok, label %spawn, label %release
spawn:
  %pid = call i32 @c_fork()
  %child = icmp eq i32 %pid, 0
  br i1 %child, label %redirect, label %parent
parent:
  %started = icmp sgt i32 %pid, 0
  br i1 %started, label %register, label %release
register:
  %j0 = insertvalue %Job poison, i32 %pid, 0
  %j1 = insertvalue %Job %j0, ptr %req, 1
  %j2 = insertvalue %Job %j1, i32 %out, 2
  %j3 = insertvalue %Job %j2, i32 %err, 3
  %j4 = insertvalue %Job %j3, i32 %version, 4
  store %Job %j4, ptr %slot
  %conn = call ptr @c_evhttp_request_get_connection(ptr %req)
  call void @c_evhttp_connection_set_closecb(ptr %conn, ptr @disconnect, ptr %slot)
  ret void
release:
  call i32 @c_close(i32 %out)
  call i32 @c_close(i32 %err)
  br label %busy
busy:
  call void @c_evhttp_send_error(ptr %req, i32 503, ptr null)
  ret void
invalid:
  call void @c_evhttp_send_error(ptr %req, i32 400, ptr null)
  ret void
redirect:
  %rd = call i32 @c_O_RDONLY()
  %fd = call i32 @c_open(ptr @null, i32 %rd)
  %in = call i32 @c_dup2(i32 %fd, i32 0)
  %one = call i32 @c_dup2(i32 %out, i32 1)
  %two = call i32 @c_dup2(i32 %err, i32 2)
  %both = or i32 %one, %two
  %all = or i32 %both, %in
  %ready = icmp sge i32 %all, 0
  br i1 %ready, label %parse, label %fail
parse:
  %query = getelementptr i8, ptr %q, i64 1
  %length = call i64 @c_strlen(ptr %query)
  %data = call ptr @c_strndup(ptr %query, i64 %length)
  %cursor = alloca ptr
  %size = alloca i64
  store ptr %data, ptr %cursor
  %argv = alloca [136 x ptr]
  store [6 x ptr] [ptr @crun, ptr @root, ptr @state, ptr @manager, ptr @exec, ptr @end], ptr %argv
  %id = getelementptr ptr, ptr %argv, i64 6
  store ptr %cid, ptr %id
  br label %pair
pair:
  %i = phi i64 [7, %parse], [%i, %key], [%next, %append]
  %value = call ptr @c_strsep(ptr %cursor, ptr @separator)
  %last = icmp eq ptr %value, null
  br i1 %last, label %finish, label %key
key:
  %cmp = call i32 @c_strncmp(ptr %value, ptr @command, i64 8)
  %isarg = icmp eq i32 %cmp, 0
  br i1 %isarg, label %decode, label %pair
decode:
  %encoded = getelementptr i8, ptr %value, i64 8
  %arg = call ptr @c_evhttp_uridecode(ptr %encoded, i32 1, ptr %size)
  %exists = icmp ne ptr %arg, null
  br i1 %exists, label %validate, label %fail
validate:
  %n = load i64, ptr %size
  %bytes = call i64 @c_strlen(ptr %arg)
  %whole = icmp eq i64 %n, %bytes
  %room = icmp ult i64 %i, 135
  %safe = and i1 %whole, %room
  br i1 %safe, label %append, label %fail
append:
  %dest = getelementptr ptr, ptr %argv, i64 %i
  store ptr %arg, ptr %dest
  %next = add i64 %i, 1
  br label %pair
finish:
  %has_cmd = icmp ugt i64 %i, 7
  br i1 %has_cmd, label %run, label %fail
run:
  %tail = getelementptr ptr, ptr %argv, i64 %i
  store ptr null, ptr %tail
  call i32 @c_execv(ptr @crun, ptr %argv)
  br label %fail
fail:
  call void @c__exit(i32 127)
  unreachable
}

define internal void @emit(ptr %buf, i32 %fd, ptr %data, i8 %channel) {
  %bytes = call i64 @log_read(i32 %fd, ptr %data)
  %any = icmp sgt i64 %bytes, 0
  br i1 %any, label %write, label %end
write:
  call void @ws_frames(ptr %buf, ptr %data, i64 %bytes, i8 %channel)
  br label %end
end:
  ret void
}

define i1 @exec_finished(i32 %pid, i32 %status) {
  %slot = call ptr @find_job(i32 %pid)
  %none = icmp eq ptr %slot, null
  br i1 %none, label %missing, label %release
missing:
  ret i1 false
release:
  %job = load %Job, ptr %slot
  %req = extractvalue %Job %job, 1
  %out = extractvalue %Job %job, 2
  %err = extractvalue %Job %job, 3
  %version = extractvalue %Job %job, 4
  store %Job zeroinitializer, ptr %slot
  %live = icmp ne ptr %req, null
  br i1 %live, label %response, label %done
response:
  %conn = call ptr @c_evhttp_request_get_connection(ptr %req)
  call void @c_evhttp_connection_set_closecb(ptr %conn, ptr null, ptr null)
  %buf = call ptr @c_evbuffer_new()
  %data = call ptr @c_calloc(i64 1, i64 4194304)
  call void @emit(ptr %buf, i32 %out, ptr %data, i8 1)
  call void @emit(ptr %buf, i32 %err, ptr %data, i8 2)
  call void @c_free(ptr %data)
  %modern = icmp sge i32 %version, 4
  %nonzero = icmp ne i32 %status, 0
  %report = or i1 %modern, %nonzero
  br i1 %report, label %result, label %send
result:
  %message = select i1 %nonzero, ptr @failure, ptr @success
  %length = call i64 @c_strlen(ptr %message)
  call void @ws_frames(ptr %buf, ptr %message, i64 %length, i8 3)
  br label %send
send:
  call void @ws_reply(ptr %req, ptr %buf)
  br label %done
done:
  call i32 @c_close(i32 %out)
  call i32 @c_close(i32 %err)
  ret i1 true
}

; Lifecycle exec actions have their own bounded argument vector. Only the
; child deserializes it, and crun joins the named container's namespaces.
define void @exec_hook(ptr %ctx, i32 %argc, ptr %args) {
  %idarg = load ptr, ptr %args
  %cid = call ptr @c_sqlite3_value_text(ptr %idarg)
  %cmdptr = getelementptr ptr, ptr %args, i32 1
  %arg = load ptr, ptr %cmdptr
  %cmd = call ptr @c_sqlite3_value_text(ptr %arg)
  %len = call i32 @c_sqlite3_value_bytes(ptr %arg)
  %n = zext i32 %len to i64
  %pid = call i32 @c_fork()
  %child = icmp eq i32 %pid, 0
  br i1 %child, label %redirect, label %return
return:
  call void @c_sqlite3_result_int(ptr %ctx, i32 %pid)
  ret void
redirect:
  %rd = call i32 @c_O_RDONLY()
  %wr = call i32 @c_O_WRONLY()
  %in = call i32 @c_open(ptr @null, i32 %rd)
  %out = call i32 @c_open(ptr @null, i32 %wr)
  %a = call i32 @c_dup2(i32 %in, i32 0)
  %b = call i32 @c_dup2(i32 %out, i32 1)
  %c = call i32 @c_dup2(i32 %out, i32 2)
  %ab = or i32 %a, %b
  %abc = or i32 %ab, %c
  %ok = icmp sge i32 %abc, 0
  br i1 %ok, label %parse, label %fail
parse:
  %array = call ptr @c_json_loadb(ptr %cmd, i64 %n, i64 0, ptr null)
  %length = call i64 @c_json_array_size(ptr %array)
  %last = sub i64 %length, 1
  %fits = icmp ult i64 %last, 128
  br i1 %fits, label %init, label %fail
init:
  %argv = alloca [136 x ptr]
  store [6 x ptr] [ptr @crun, ptr @root, ptr @state, ptr @manager, ptr @exec, ptr @end], ptr %argv
  %id = getelementptr ptr, ptr %argv, i64 6
  store ptr %cid, ptr %id
  %first = getelementptr ptr, ptr %argv, i64 7
  br label %loop
loop:
  %i = phi i64 [0, %init], [%next, %append]
  %item = call ptr @c_json_array_get(ptr %array, i64 %i)
  %value = call ptr @c_json_string_value(ptr %item)
  %valid = icmp ne ptr %value, null
  br i1 %valid, label %append, label %fail
append:
  %dest = getelementptr ptr, ptr %first, i64 %i
  store ptr %value, ptr %dest
  %next = add i64 %i, 1
  %done = icmp eq i64 %next, %length
  br i1 %done, label %run, label %loop
run:
  %tail = getelementptr ptr, ptr %first, i64 %length
  store ptr null, ptr %tail
  call i32 @c_execv(ptr @crun, ptr %argv)
  br label %fail
fail:
  call void @c__exit(i32 127)
  unreachable
}
