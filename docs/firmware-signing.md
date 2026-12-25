# Signed firmware-style image for the Raspberry Pi (MCO-80, MCO-90)

GitLab cross-compiles the C code for the Pi, packs it into one image, and signs it with a key that stays in Vault. A script on the Pi checks the image and installs it only if every check passes.

**This is not hardware secure boot.** It is a signed update, checked by a program on a running Linux system. Section 5 says what that does and doesn't protect.

**Status (2026-12-24):** signed in [GitLab #172](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3245300061) ([`firmware_sign`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19300568012)) and checked on the real Raspberry Pi 400 ([`firmware_verify_on_pi`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19300568013)): it accepted the image and refused a copy with one added byte. An earlier signed image, from GitLab #155, was installed on that Pi by hand. Wrong board and rollback are tested only on emulated ARM Debian 12. The SBOM (MCO-90) came with [GitLab #176](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3246935618) on 2026-12-25: [`firmware_sign`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19309748128) checked and uploaded it, and the same [Pi check](https://gitlab.com/opstime-labs/mission-control/-/jobs/19309748133) passed.

## 1. Image format

| Bytes | Content |
| :--- | :--- |
| 0 to 63 | Ed25519 signature of the header |
| 64 to 1087 | Header: `key=value` text, padded to 1024 bytes |
| 1088 to end | Payload: tar.gz with `lib/libsensor_hal.so`, `bin/sensor-selftest` (aarch64) and `licenses/` |

The header holds the payload's size and SHA-256, so one small signature covers the whole file. It also holds the SHA-256 of the SBOM, and names the product, the board, the version, the Git commit and a security version.

The signature sits at a fixed position, so the Pi checks it before it parses or unpacks anything. Code that parses untrusted input first can be attacked before the signature check is reached.

**The SBOM** is a separate file next to the image, `<image>.cdx.json` (CycloneDX), made by [`firmware_sbom.py`](../ci/scripts/lib/firmware_sbom.py). It lists:

* both binaries, each with its SHA-256;
* cJSON, copied from the reviewed inventory with version, licence, purl and CPE ([native-dependencies.md](native-dependencies.md)). Both binaries contain it;
* a note that `libc.so.6` comes from the Pi, not from the image.

It names the payload by SHA-256, and the signed header names the SBOM by SHA-256. So the two belong together, and the image's signature also protects the SBOM. `verify-firmware-sbom.sh` checks this. The Pi doesn't read the SBOM: its script ignores the extra header line, so nothing on the Pi has to change.

## 2. In the pipeline (GitLab only)

| Job | What it does |
| :--- | :--- |
| `firmware_build` | Cross-compiles with `aarch64-linux-gnu-gcc` in [`infra/firmware/Dockerfile`](../infra/firmware/Dockerfile). Fails unless the binaries are aarch64, PIE/PIC, full RELRO, have no executable stack and need glibc 2.36 or older. Runs the self-test under QEMU. Writes the SBOM. Has no access to Vault |
| `firmware_sign` | Vault signs the header (key `firmware`), then the SBOM must match the image, then five changed images and a changed SBOM must be refused, then both are uploaded to Nexus, the SBOM first |
| `firmware_verify_on_pi` | Started by hand. The Pi checks the real image and must refuse a changed copy |

**When they run (MCO-84).** On `main`, when a push changes a firmware input: the C code, `infra/firmware/`, the public key or a firmware script (the list is `.firmware_inputs` in [`.gitlab-ci.yml`](../.gitlab-ci.yml)). Other pushes skip all three jobs, because the deployed container doesn't use this image. To run them anyway, start a pipeline on `main` with the input `ENABLE_FIRMWARE=true`. Do that after a firmware change whose pipeline was cancelled or failed before `firmware_sign`, because the next push doesn't build it again. Do it also after changing the firmware jobs in `.gitlab-ci.yml`, which isn't on the list.

The last two jobs appear only when `ci/keys/firmware.pub` exists. The signing key is separate from `release-blob` and `cosign`, so a token for those can't sign something the Pi accepts as firmware.

## 3. What the Pi checks, in order

[`infra/firmware/fw-update.sh`](../infra/firmware/fw-update.sh):

1. The signature is valid for the public key in `/etc/mission-control-fw/firmware.pub`.
2. The file size and the payload hash match the signed header.
3. The product and the board match (`/proc/device-tree/compatible`).
4. The security version isn't lower than the highest one installed before. An old image with a known bug still has a valid signature, so the signature alone doesn't stop a downgrade.

`install` also copies the image to a root-only folder before checking it, so it can't be swapped between check and use. It then runs the self-test, switches the `current` link and raises the counter. Any failure before the switch leaves the installed release as it was.

To block downgrades after a security fix, raise `FW_SECURITY_VERSION` in [`firmware.conf`](../infra/firmware/firmware.conf) in the same PR.

## 4. Setup (once)

**Vault key.** Get a temporary root token ([break-glass](../infra/vault/README.md#break-glass-root-re-run-bootstrap-rotate-keys)) and run `bootstrap.sh` with the same variables as in step 4 of that README. Then export the public key, commit it as `ci/keys/firmware.pub` and revoke the token:

```bash
TRANSIT_KEY=firmware ci/scripts/sign/vault-export-pubkey.sh /tmp/firmware.pub
```

**Pi.** As an admin, from a checkout you trust. The script and the key never come from an image:

```bash
sudo install -D -o root -g root -m 755 infra/firmware/fw-update.sh /opt/mission-control-fw/bin/fw-update.sh
sudo install -D -o root -g root -m 644 ci/keys/firmware.pub /etc/mission-control-fw/firmware.pub
tr '\0' '\n' < /proc/device-tree/compatible      # must list raspberrypi,400
```

**Demo on the Pi:**

```bash
FW=/opt/mission-control-fw/bin/fw-update.sh
$FW verify mission-control-fw-<version>.img             # VERIFIED
cp mission-control-fw-<version>.img bad.img && printf x >> bad.img
$FW verify bad.img                                      # REFUSED: file size does not match the signed header
sudo $FW install mission-control-fw-<version>.img && $FW status
```

## 5. What this is not

| | This project | Hardware secure boot |
| :--- | :--- | :--- |
| Who checks | A script on a running system | The chip's boot ROM, before any other code |
| Where trust starts | A public key file that root can replace | A key hash in one-time-programmable (OTP) memory |
| What is checked | One update image, when it is installed | Each boot stage, at every power-on |
| Rollback counter | A file that root can edit | Ideally hardware, such as fuses or RPMB |

* **It protects against** a changed, swapped or wrong image in Nexus or on the way to the Pi, and against installing an old vulnerable one.
* **It doesn't protect against** someone who is root on the Pi, or who can take out the SD card. They can replace the script, the key or the counter.
* **Installed files aren't checked again** at boot or at run time.
* The gateway container doesn't use this library; it ships its own copy in the signed container image.

Real secure boot is possible on this chip family: the BCM2711 boot flow can check a customer RSA-2048 key whose hash is stored in OTP ([Raspberry Pi security architecture](https://www.raspberrypi.com/documentation/security/security-architecture.html)). It isn't done here, because OTP can't be undone and a mistake can make the only test device unusable.

## 6. Limits

* GitLab only. No provenance for this image yet, and it isn't part of the evidence bundle.
* The SBOM says what was compiled. It isn't read back from the binaries, and it doesn't list the compiler or the small startup code that the compiler links in.
* The SBOM isn't sent to Dependency-Track. The CVE and licence gates check the same cJSON source in the same pipeline.
* The cross-compiler comes from Ubuntu packages at build time, on a base image pinned by digest. It isn't part of the signed builder image.
* Compiling the same commit twice gives identical bytes only while Ubuntu ships the same compiler version.
* One key and no revocation list. To rotate, install the new public key on the Pi by hand.

## 7. Tests

* `ci/tests/firmware-image-test.sh`: compiles twice and compares, six tamper cases, signed but untrue SBOMs (without cJSON, without a binary, of another image), an image that names no SBOM, unsigned image, wrong board, downgrade, broken counter, then a real install inside an emulated arm64 Debian 12 container.
* `ci/tests/vault-gitlab-jwt-test.sh --throwaway`: the GitLab token can sign with the `firmware` key and can't read it.
