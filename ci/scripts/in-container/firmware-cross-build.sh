#!/usr/bin/env bash
# Runs INSIDE infra/firmware/Dockerfile. Cross-compiles src/native for aarch64, checks the binaries
# (right CPU, hardened, no C library symbol newer than the target has) and runs the self-test under QEMU.
#   FW_MAX_GLIBC=2.36 firmware-cross-build.sh <output dir>
set -euo pipefail
OUT="${1:?usage: firmware-cross-build.sh <output dir>}"
: "${FW_MAX_GLIBC:?}"
mkdir -p "${OUT}/bin" "${OUT}/lib" "${OUT}/licenses"

echo "--> Cross-compile for aarch64: $(aarch64-linux-gnu-gcc --version | head -1)"
cmake -S src/native -B /tmp/fw-build -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_TOOLCHAIN_FILE="${PWD}/src/native/toolchain-aarch64.cmake"
cmake --build /tmp/fw-build
aarch64-linux-gnu-strip -o "${OUT}/lib/libsensor_hal.so" /tmp/fw-build/libsensor_hal.so
aarch64-linux-gnu-strip -o "${OUT}/bin/sensor-selftest" /tmp/fw-build/test_sensor_hal
cp src/native/third_party/cjson/LICENSE "${OUT}/licenses/cJSON.txt"   # MIT: the notice travels with the binary

# readelf output goes to a file first: grep -q on a pipe can fail the writer under pipefail.
fail() { echo "FIRMWARE CHECK FAILED: $1" >&2; exit 1; }
for f in "${OUT}/lib/libsensor_hal.so" "${OUT}/bin/sensor-selftest"; do
  aarch64-linux-gnu-readelf -hldW "$f" > /tmp/elf.txt
  aarch64-linux-gnu-objdump -T "$f" > /tmp/sym.txt
  grep -q 'Machine: *AArch64' /tmp/elf.txt    || fail "$f is not an aarch64 binary"
  grep -q 'Type: *DYN' /tmp/elf.txt           || fail "$f is not position independent"
  grep -q 'GNU_RELRO' /tmp/elf.txt            || fail "$f has no RELRO"
  grep -Eq 'BIND_NOW|Flags:.* NOW' /tmp/elf.txt || fail "$f has no BIND_NOW (full RELRO)"
  grep -Eq 'GNU_STACK.* RW +0x' /tmp/elf.txt  || fail "$f has an executable stack"
  need="$(grep -o 'GLIBC_[0-9.]*' /tmp/sym.txt | sed 's/GLIBC_//' | sort -Vu | tail -1)"
  [ "$(printf '%s\n%s\n' "${need}" "${FW_MAX_GLIBC}" | sort -V | tail -1)" = "${FW_MAX_GLIBC}" ] \
    || fail "$f needs glibc ${need}, the target allows ${FW_MAX_GLIBC}"
  echo "    OK $(basename "$f"): aarch64, PIC/PIE, full RELRO, no executable stack, needs glibc ${need}"
done
qemu-aarch64-static -L /usr/aarch64-linux-gnu "${OUT}/bin/sensor-selftest" || fail "self-test failed under QEMU"
echo "    OK self-test passed under QEMU (user mode, not on a Pi)"
