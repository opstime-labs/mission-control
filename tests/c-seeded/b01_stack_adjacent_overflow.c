/* CWE-121/193: off-by-one loop writes past a stack array into the next local. */
#include <stdio.h>
int main(void) {
    char name[8];
    int calibrated = 0;
    for (unsigned i = 0; i <= sizeof name; i++)
        name[i] = 'A'; /* BUG */
    printf("%d %c\n", calibrated, name[0]);
    return 0;
}
