/* A disk with a bad place. Loaded into another program, this makes read() fail for the file
 * $BAD_FILE wherever the byte $BAD_BYTE or a later one is wanted. */

#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <unistd.h>

static ssize_t bad_read(int fd, void *data, size_t size) {
    const char *file = getenv("BAD_FILE");
    char path[MAXPATHLEN];
    struct stat info;
    if (file != NULL && fcntl(fd, F_GETPATH, path) != -1 && strcmp(path, file) == 0 &&
        fstat(fd, &info) == 0) {
        off_t bad = atoll(getenv("BAD_BYTE"));
        if (bad < info.st_size && lseek(fd, 0, SEEK_CUR) + (off_t)size > bad) {
            errno = EIO;
            return -1;
        }
    }
    return read(fd, data, size);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    const void *new_function, *old_function;
} interposed = {(const void *)bad_read, (const void *)read};
