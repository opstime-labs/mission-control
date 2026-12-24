#ifndef SENSOR_HAL_H
#define SENSOR_HAL_H

#include <stddef.h>
#include <stdint.h>

/* Everything else is built with hidden visibility (CMakeLists.txt). */
#define SENSOR_HAL_API __attribute__((visibility("default")))

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint32_t sequence_id;
    int32_t temperature_mc;   /* Millidegrees Celsius */
    uint16_t bus_voltage_mv;  /* Millivolts */
    uint8_t hardware_present; /* 1 if /dev/i2c-1 opened, 0 if simulated */
} sensor_frame_t;

SENSOR_HAL_API int read_sensor_frame(const char* device_path, uint32_t seq, sensor_frame_t* out_frame);

/* Writes the frame as JSON text (NUL-terminated) into out. Returns the text length, or -1 if an
   argument is invalid or the buffer is too small. 256 bytes is always enough. */
SENSOR_HAL_API int sensor_frame_to_json(const sensor_frame_t* frame, char* out, size_t out_size);

#ifdef __cplusplus
}
#endif

#endif /* SENSOR_HAL_H */
