# Cross-compile src/native for 64-bit ARM Linux (Raspberry Pi 400, Cortex-A72) on an amd64 machine.
#   cmake -S src/native -B build -DCMAKE_TOOLCHAIN_FILE=src/native/toolchain-aarch64.cmake
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(CMAKE_C_COMPILER aarch64-linux-gnu-gcc)

# Headers and libraries come from the ARM sysroot only; build tools come from the host.
set(CMAKE_FIND_ROOT_PATH /usr/aarch64-linux-gnu)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)

# Hardening, checked on the output by ci/scripts/in-container/firmware-cross-build.sh:
# position independent, full RELRO, non-executable stack.
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(CMAKE_SHARED_LINKER_FLAGS_INIT "-Wl,-z,relro,-z,now,-z,noexecstack")
set(CMAKE_EXE_LINKER_FLAGS_INIT "-pie -Wl,-z,relro,-z,now,-z,noexecstack")
