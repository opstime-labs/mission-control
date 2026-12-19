/* CWE-121 variant: overflow inside one struct, from a buffer into the next field. */
#include <stdio.h>
#include <string.h>
struct frame { char tag[8]; int crc_ok; };
int main(int argc, char **argv) {
    struct frame f = { "", 0 };
    (void)argv;
    memset(f.tag, 'A', sizeof f.tag + 3 + (size_t)argc); /* BUG */
    printf("%d\n", f.crc_ok);
    return 0;
}
