/* CWE-775: file descriptor not closed on an error path. */
#include <fcntl.h>
#include <unistd.h>
int main(void) {
    int fd = open("/dev/null", O_RDONLY);
    if (fd < 0) return 1;
    char c;
    if (read(fd, &c, 1) == 0) return 2; /* BUG */
    close(fd);
    return 0;
}
