cmake_minimum_required(VERSION 3.19)   # 3.19: string(JSON) in check-third-party.cmake
project(sensor_hal C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

# Hidden by default: only the functions marked SENSOR_HAL_API are exported. With one section per function,
# the linker then drops every third-party function that we never call.
add_compile_options(-Wall -Wextra -Werror -fstack-protector-strong
                    -fvisibility=hidden -ffunction-sections -fdata-sections)
add_link_options(-Wl,--gc-sections)

# Third-party C source, pinned in third_party/dependencies.cdx.json (MCO-81). Not the approved files: no build.
include(check-third-party.cmake)
add_library(cjson OBJECT third_party/cjson/cJSON.c)

# Shared library for .NET P/Invoke runtime binding
add_library(sensor_hal SHARED sensor_hal.c $<TARGET_OBJECTS:cjson>)
target_include_directories(sensor_hal SYSTEM PRIVATE third_party/cjson)

# Standalone test harness for Valgrind memory-leak verification
add_executable(test_sensor_hal test_sensor_hal.c sensor_hal.c $<TARGET_OBJECTS:cjson>)
target_include_directories(test_sensor_hal SYSTEM PRIVATE third_party/cjson)

# Accepted CVEs in .trivyignore.yaml rest on this: the vulnerable functions are not in the library.
add_custom_command(TARGET sensor_hal POST_BUILD VERBATIM
  COMMAND ${CMAKE_COMMAND} -DNM=${CMAKE_NM} -DLIB=$<TARGET_FILE:sensor_hal>
          -P ${CMAKE_CURRENT_SOURCE_DIR}/check-symbols.cmake)
