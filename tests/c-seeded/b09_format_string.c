/* CWE-134: externally controlled format string. */
#include <stdio.h>
int main(int argc, char **argv) {
    const char *label = (argc > 1) ? argv[1] : "%x %x %x %x";
    printf(label); /* BUG */
    putchar('\n');
    return 0;
}
