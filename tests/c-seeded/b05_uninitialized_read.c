/* CWE-457: use of an uninitialized variable on one path. */
#include <stdio.h>
int main(int argc, char **argv) {
    int voltage_mv;
    (void)argv;
    if (argc > 5) voltage_mv = 3300;
    if (voltage_mv > 3000) puts("high"); /* BUG */
    return 0;
}
