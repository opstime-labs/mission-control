/* CWE-190: signed integer overflow converting a raw reading to millidegrees. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
    int32_t raw = (argc > 1) ? atoi(argv[1]) : 3000000;
    int32_t milli = raw * 1000; /* BUG */
    printf("%d\n", milli);
    return 0;
}
