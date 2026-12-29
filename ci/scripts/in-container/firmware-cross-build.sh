#!/usr/bin/env bash
# Runs INSIDE infra/firmware/Dockerfile.
# Cross-compiles src/native for aarch64, verifies the binaries are hardened and
# compatible with the target OS's glibc, and runs a smoke test under QEMU.
#
# Usage:
#   FW_MAX_GLIBC=2.36 firmware-cross-build.sh <output dir>

set -euo pipefail

# ------------------------------------------------------------------------------
# 1. Validate inputs & prepare output directories
# ------------------------------------------------------------------------------
OUT="${1:?usage: firmware-cross-build.sh <output dir>}"
: "${FW_MAX_GLIBC:?}"  # Max glibc version allowed on the target device (e.g., 2.36)

mkdir -p "${OUT}/bin" "${OUT}/lib" "${OUT}/licenses"

# ------------------------------------------------------------------------------
# 2. Cross-compile for ARM64 (aarch64)
#    /tmp/fw-build holds both CMake config files and compiled (unstripped) outputs.
# ------------------------------------------------------------------------------
echo "--> Cross-compile for aarch64: $(aarch64-linux-gnu-gcc --version | head -1)"

# Configure out-of-source Release build using the aarch64 toolchain file
cmake -S src/native -B /tmp/fw-build -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_TOOLCHAIN_FILE="${PWD}/src/native/toolchain-aarch64.cmake"

# Compile libsensor_hal.so and test_sensor_hal
cmake --build /tmp/fw-build

# ------------------------------------------------------------------------------
# 3. Strip debug/symbol bloat & package final artifacts
# ------------------------------------------------------------------------------
aarch64-linux-gnu-strip -o "${OUT}/lib/libsensor_hal.so" /tmp/fw-build/libsensor_hal.so
aarch64-linux-gnu-strip -o "${OUT}/bin/sensor-selftest" /tmp/fw-build/test_sensor_hal

# Bundle third-party license notice alongside the binaries (MIT requirement)
cp src/native/third_party/cjson/LICENSE "${OUT}/licenses/cJSON.txt"

# ------------------------------------------------------------------------------
# 4. Binary hardening & compatibility checks (CI safety gate)
#    Catches silent cross-compile mistakes, dropped security flags, or newer
#    glibc symbols that would crash on the target device at runtime.
#
#    Note: readelf/objdump output is written to temp files first because piping
#    into `grep -q` can close the pipe early and fail the writer under pipefail.
# ------------------------------------------------------------------------------
fail() { echo "FIRMWARE CHECK FAILED: $1" >&2; exit 1; }

for f in "${OUT}/lib/libsensor_hal.so" "${OUT}/bin/sensor-selftest"; do
  aarch64-linux-gnu-readelf -hldW "$f" > /tmp/elf.txt
  aarch64-linux-gnu-objdump -T "$f" > /tmp/sym.txt

  # Right target CPU architecture (ensures toolchain wasn't accidentally ignored)
  grep -q 'Machine: *AArch64' /tmp/elf.txt    || fail "$f is not an aarch64 binary"

  # Security hardening: PIC/PIE (for ASLR), full RELRO, and non-executable stack
  grep -q 'Type: *DYN' /tmp/elf.txt           || fail "$f is not position independent"
  grep -q 'GNU_RELRO' /tmp/elf.txt            || fail "$f has no RELRO"
  grep -Eq 'BIND_NOW|Flags:.* NOW' /tmp/elf.txt || fail "$f has no BIND_NOW (full RELRO)"
  grep -Eq 'GNU_STACK.* RW +0x' /tmp/elf.txt  || fail "$f has an executable stack"

  # glibc compatibility: find highest required GLIBC_* symbol and compare to FW_MAX_GLIBC
  need="$(grep -o 'GLIBC_[0-9.]*' /tmp/sym.txt | sed 's/GLIBC_//' | sort -Vu | tail -1)"
  [ "$(printf '%s\n%s\n' "${need}" "${FW_MAX_GLIBC}" | sort -V | tail -1)" = "${FW_MAX_GLIBC}" ] \
    || fail "$f needs glibc ${need}, the target allows ${FW_MAX_GLIBC}"

  echo "    OK $(basename "$f"): aarch64, PIC/PIE, full RELRO, no executable stack, needs glibc ${need}"
done

# ------------------------------------------------------------------------------
# 5. Smoke-test the ARM64 binary using QEMU user-mode emulation
#    Note: verifies basic execution only; does not replace real Pi hardware tests.
# ------------------------------------------------------------------------------
qemu-aarch64-static -L /usr/aarch64-linux-gnu "${OUT}/bin/sensor-selftest" \
  || fail "self-test failed under QEMU"

echo "    OK self-test passed under QEMU (user mode, not on a Pi)"