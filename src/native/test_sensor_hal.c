#include "sensor_hal.h"
#include <limits.h>
#include <stdlib.h>
#include <string.h>

static int check_json(const sensor_frame_t* frame, const char* expected) {
    char json[256];
    int length = sensor_frame_to_json(frame, json, sizeof(json));
    /* expected is always a string literal from test_json(), so it is NUL-terminated. MCO-77. */
    /* nosemgrep: flawfinder.strlen-1.wcslen-1._tcslen-1._mbslen-1 */
    return length == (int)strlen(expected) && strcmp(json, expected) == 0;
}

static int test_json(void) {
    const sensor_frame_t typical = {42, 42500, 3300, 0};
    const sensor_frame_t extreme = {UINT32_MAX, INT32_MIN, UINT16_MAX, 1};
    char small[16];

    return check_json(&typical, "{\"sequenceId\":42,\"temperatureC\":42.5,\"busVoltageV\":3.3,\"hardwarePresent\":false}") &&
           check_json(&extreme, "{\"sequenceId\":4294967295,\"temperatureC\":-2147483.648,\"busVoltageV\":65.535,"
                                "\"hardwarePresent\":true}") &&
           sensor_frame_to_json(&typical, small, sizeof(small)) == -1 && /* too small: refused, not cut */
           sensor_frame_to_json(NULL, small, sizeof(small)) == -1 &&
           sensor_frame_to_json(&typical, NULL, 16) == -1 &&
           sensor_frame_to_json(&typical, small, 0) == -1 &&
           sensor_frame_to_json(&typical, small, (size_t)INT_MAX + 1) == -1;
}

int main(void) {
    sensor_frame_t* frame = (sensor_frame_t*)malloc(sizeof(sensor_frame_t));
    if (frame == NULL) {
        return 1;
    }

    /* Null pointer guard check */
    if (read_sensor_frame("/dev/i2c-1", 1, NULL) != -1) {
        free(frame);
        return 1;
    }

    /* Valid frame read (handles both physical RPi /dev/i2c-1 and CI fallback) */
    int rc = read_sensor_frame("/dev/i2c-1", 42, frame);
    if (rc != 0 || frame->sequence_id != 42 || frame->bus_voltage_mv != 3300) {
        free(frame);
        return 1;
    }

    free(frame);
    return test_json() ? 0 : 1;
}
