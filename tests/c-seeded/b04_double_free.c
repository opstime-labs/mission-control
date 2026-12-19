/* CWE-415: double free on an error path. */
#include <stdlib.h>
static int parse(char *buf, int fail) {
    if (fail) { free(buf); return -1; }
    return 0;
}
int main(int argc, char **argv) {
    char *buf = malloc(16);
    (void)argv;
    if (buf == NULL) return 1;
    if (parse(buf, argc > 0) != 0) {
        free(buf); /* BUG */
        return 1;
    }
    free(buf);
    return 0;
}
