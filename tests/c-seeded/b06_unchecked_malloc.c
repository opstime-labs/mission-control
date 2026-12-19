/* CWE-690: malloc result used without a NULL check. */
#include <stdlib.h>
int main(void) {
    int *frame = malloc(4 * sizeof *frame);
    frame[0] = 1; /* BUG */
    int r = frame[0];
    free(frame);
    return r == 1 ? 0 : 1;
}
