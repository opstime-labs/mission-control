# syntax=docker/dockerfile:1
# Cross-compiles src/native for the Raspberry Pi (aarch64) and exports only the results (MCO-80).
# Called by ci/scripts/build/firmware-image.sh:
#   docker buildx build -f infra/firmware/Dockerfile --output type=local,dest=<dir> .
# This is a compiler, not a service: nothing from it is pushed or deployed as an image.
FROM ubuntu:24.04@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09 AS toolchain
RUN apt-get update -qq \
    && apt-get install -y --no-install-recommends \
       binutils-aarch64-linux-gnu cmake gcc-aarch64-linux-gnu libc6-dev-arm64-cross make qemu-user-static \
    && rm -rf /var/lib/apt/lists/*

FROM toolchain AS build
WORKDIR /src
COPY src/native/ src/native/
COPY ci/scripts/in-container/firmware-cross-build.sh ci/scripts/in-container/
ARG FW_MAX_GLIBC
RUN FW_MAX_GLIBC="${FW_MAX_GLIBC}" ci/scripts/in-container/firmware-cross-build.sh /out

FROM scratch AS export
COPY --from=build /out/ /
USER 65534
