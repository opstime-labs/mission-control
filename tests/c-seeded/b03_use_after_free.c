/* CWE-416: use after free. */
#include <stdlib.h>
int main(void) {
    int *reading = malloc(sizeof *reading);
    if (reading == NULL) return 1;
    *reading = 42;
    free(reading);
    return *reading == 42 ? 0 : 1; /* BUG */
}
