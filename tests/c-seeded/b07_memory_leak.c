/* CWE-401: leak on an early-return path. */
#include <stdlib.h>
#include <string.h>
int main(int argc, char **argv) {
    char *buf = malloc(64);
    (void)argv;
    if (buf == NULL) return 1;
    memset(buf, 0, 64);
    if (argc > 0) return 2; /* BUG */
    free(buf);
    return 0;
}
