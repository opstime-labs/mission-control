#include "sensor_hal.h"
#include "cJSON.h"
#include <fcntl.h>
#include <limits.h>
#include <stddef.h>
#include <string.h>
#include <unistd.h>

/* CVE-2026-16554 in cJSON 1.7.19 needs a 32-bit size_t. It is accepted in .trivyignore.yaml because
   we only build for 64-bit targets, so a 32-bit build must not compile. MCO-81. */
_Static_assert(sizeof(size_t) >= 8, "64-bit targets only: see CVE-2026-16554 in .trivyignore.yaml");

int read_sensor_frame(const char* device_path, uint32_t seq, sensor_frame_t* out_frame) {
    if (out_frame == NULL) {
        return -1;
    }

    out_frame->sequence_id = seq;
    out_frame->temperature_mc = 42500;
    out_frame->bus_voltage_mv = 3300;
    out_frame->hardware_present = 0;

    /* open() alone: an access() check first would be a check-then-use race (CWE-367), and
       open() already fails if the device is missing or not readable. MCO-52.
       The GitLab SAST rule flags every open(), so it is accepted here. MCO-77. */
    if (device_path != NULL) {
        int fd = open(device_path, O_RDONLY | O_NONBLOCK); /* nosemgrep: flawfinder.fopen-1.open-1 */
        if (fd >= 0) {
            out_frame->hardware_present = 1;
            close(fd);
        }
    }

    return 0;
}

int sensor_frame_to_json(const sensor_frame_t* frame, char* out, size_t out_size) {
    if (frame == NULL || out == NULL || out_size == 0 || out_size > INT_MAX) {
        return -1;
    }

    cJSON* json = cJSON_CreateObject();
    if (json == NULL) {
        return -1;
    }

    int length = -1;
    if (cJSON_AddNumberToObject(json, "sequenceId", frame->sequence_id) != NULL &&
        cJSON_AddNumberToObject(json, "temperatureC", frame->temperature_mc / 1000.0) != NULL &&
        cJSON_AddNumberToObject(json, "busVoltageV", frame->bus_voltage_mv / 1000.0) != NULL &&
        cJSON_AddBoolToObject(json, "hardwarePresent", frame->hardware_present == 1) != NULL &&
        cJSON_PrintPreallocated(json, out, (int)out_size, 0)) {
        /* cJSON reported success, so out is NUL-terminated within out_size. MCO-77. */
        /* nosemgrep: flawfinder.strlen-1.wcslen-1._tcslen-1._mbslen-1 */
        length = (int)strlen(out);
    }

    cJSON_Delete(json);
    return length;
}
