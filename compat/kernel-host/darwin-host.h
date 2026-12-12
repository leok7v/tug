#pragma once
#include <errno.h>
#include <fcntl.h>
#include <sys/types.h>
#ifndef O_LARGEFILE
#define O_LARGEFILE 0
#endif
static inline ssize_t copy_file_range(int in, void * in_offset, int out,
                                      void * out_offset, size_t count,
                                      unsigned int flags) {
    errno = ENOSYS;
    return -1;
}
