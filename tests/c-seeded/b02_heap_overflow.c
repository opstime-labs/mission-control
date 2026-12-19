/* CWE-122: heap buffer overflow, one byte past a malloc'd frame buffer. */
#include <stdlib.h>
#include <string.h>
int main(void) {
    char *frame = malloc(8);
    if (frame == NULL) return 1;
    strcpy(frame, "SENSOR01"); /* BUG */
    int r = frame[0];
    free(frame);
    return r == 'S' ? 0 : 1;
}
