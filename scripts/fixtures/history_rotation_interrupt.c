#define _GNU_SOURCE
#include <dlfcn.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

ssize_t write(int fd, const void *data, size_t size)
{
    ssize_t (*original)(int, const void *, size_t) = dlsym(RTLD_NEXT, "write");
    char descriptor[64];
    char path[512];
    snprintf(descriptor, sizeof(descriptor), "/proc/self/fd/%d", fd);
    const ssize_t length = readlink(descriptor, path, sizeof(path) - 1);
    if (length > 0 && size > 0) {
        path[length] = '\0';
        if (strstr(path, "/jobs.jsonl.rotate.") != NULL) {
            original(fd, data, 1);
            kill(getpid(), SIGKILL);
        }
    }
    return original(fd, data, size);
}
