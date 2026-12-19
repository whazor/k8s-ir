struct Sample { long a, b, c, d; };
signed char combine(signed char left, unsigned char right);
struct Sample transform(struct Sample input, int (*callback)(int), ...);
typedef void varargs_transform(int);
typedef union {
    const long *number;
    const void *opaque;
} __attribute__((transparent_union)) Address;
long read_number(Address address);
