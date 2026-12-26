#define _GNU_SOURCE
#define FUSE_USE_VERSION 31
#include <fuse.h>
#include <dirent.h>
#include <errno.h>
#include <search.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/xattr.h>
#include <sys/syscall.h>
#include <unistd.h>

typedef void varargs_syscall(int, const char *, int, const char *, unsigned int);

typedef void varargs_open(mode_t);
typedef void varargs_prctl(unsigned long, unsigned long, unsigned long, unsigned long);
