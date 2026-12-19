/* CWE-367: check (access) then use (open) on the same path: the file can change between them.
   Same pattern as src/native/sensor_hal.c before MCO-52. */
#include <fcntl.h>
#include <unistd.h>
int main(int argc, char **argv) {
    const char *path = (argc > 1) ? argv[1] : "/dev/null";
    if (access(path, R_OK) == 0) {
        int fd = open(path, O_RDONLY); /* BUG */
        if (fd >= 0) close(fd);
    }
    return 0;
}
