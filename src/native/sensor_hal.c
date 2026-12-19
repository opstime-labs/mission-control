#include "sensor_hal.h"
#include <fcntl.h>
#include <stddef.h>
#include <unistd.h>

int read_sensor_frame(const char* device_path, uint32_t seq, sensor_frame_t* out_frame) {
    if (out_frame == NULL) {
        return -1;
    }

    out_frame->sequence_id = seq;
    out_frame->temperature_mc = 42500;
    out_frame->bus_voltage_mv = 3300;
    out_frame->hardware_present = 0;

    /* open() alone: an access() check first would be a check-then-use race (CWE-367), and
       open() already fails if the device is missing or not readable. MCO-52. */
    if (device_path != NULL) {
        int fd = open(device_path, O_RDONLY | O_NONBLOCK);
        if (fd >= 0) {
            out_frame->hardware_present = 1;
            close(fd);
        }
    }

    return 0;
}