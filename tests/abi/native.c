#include "fixture.h"
#include <stdarg.h>

signed char combine(signed char left, unsigned char right) {
    return left + right;
}

// Keep the native definition in a separate object to force a real ABI call.
struct Sample transform(struct Sample input, int (*callback)(int), ...) {
    va_list args;
    va_start(args, callback);
    input.b = callback(input.a + va_arg(args, int));
    va_end(args);
    return input;
}

long read_number(Address address) {
    return *address.number;
}
