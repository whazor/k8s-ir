; Only server-controlled strings enter the format. Keep raw SQL errors in stderr.
@format = private constant [94 x i8] c"{\22kind\22:\22Status\22,\22apiVersion\22:\22v1\22,\22status\22:\22Failure\22,\22code\22:%d,\22reason\22:\22%s\22,\22message\22:\22%s\22}\00"
@header = private constant [13 x i8] c"Content-Type\00"
@json = private constant [17 x i8] c"application/json\00"
@BadRequest = private constant [11 x i8] c"BadRequest\00"
@message400 = private constant [39 x i8] c"Unsupported request or stream protocol\00"
@Unauthorized = private constant [13 x i8] c"Unauthorized\00"
@message401 = private constant [33 x i8] c"A valid bearer token is required\00"
@Forbidden = private constant [10 x i8] c"Forbidden\00"
@message403 = private constant [37 x i8] c"Access to this resource is forbidden\00"
@InternalError = private constant [14 x i8] c"InternalError\00"
@message500 = private constant [45 x i8] c"Request failed. Check the k8s-ir server log.\00"
@BadGateway = private constant [11 x i8] c"BadGateway\00"
@message502 = private constant [29 x i8] c"The Pod proxy request failed\00"
@ServiceUnavailable = private constant [19 x i8] c"ServiceUnavailable\00"
@message503 = private constant [28 x i8] c"No stream slot is available\00"

define void @api_error(ptr %req, i32 %code) {
  switch i32 %code, label %internal [
    i32 400, label %bad
    i32 401, label %unauthorized
    i32 403, label %forbidden
    i32 502, label %gateway
    i32 503, label %busy
  ]
bad:
  br label %reply
unauthorized:
  br label %reply
forbidden:
  br label %reply
internal:
  br label %reply
gateway:
  br label %reply
busy:
  br label %reply
reply:
  %reason = phi ptr [@BadRequest, %bad],
    [@Unauthorized, %unauthorized],
    [@Forbidden, %forbidden],
    [@InternalError, %internal],
    [@BadGateway, %gateway],
    [@ServiceUnavailable, %busy]
  %message = phi ptr [@message400, %bad],
    [@message401, %unauthorized],
    [@message403, %forbidden],
    [@message500, %internal],
    [@message502, %gateway],
    [@message503, %busy]
  %body = call ptr @c_evbuffer_new()
  call i32 @c_evbuffer_add_printf(ptr %body, ptr @format, i32 %code, ptr %reason, ptr %message)
  %headers = call ptr @c_evhttp_request_get_output_headers(ptr %req)
  call i32 @c_evhttp_add_header(ptr %headers, ptr @header, ptr @json)
  call void @c_evhttp_send_reply(ptr %req, i32 %code, ptr null, ptr %body)
  call void @c_evbuffer_free(ptr %body)
  ret void
}
