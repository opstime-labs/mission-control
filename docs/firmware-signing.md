# Signed firmware-style image for the Raspberry Pi (MCO-80, MCO-90, MCO-97)

GitLab cross-compiles the C code for the Pi, packs it into one image, and signs it with a certificate from Vault that lives 10 minutes. A script on the Pi checks the image and installs it only if every check passes.

**This is not hardware secure boot.** It is a signed update, checked by a program on a running Linux system. Section 5 says what that does and doesn't protect.

**Status (2026-12-28):** signed with a certificate in [GitLab #187](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3257522408) ([`firmware_sign`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19370770822)) and checked on the real Raspberry Pi 400 ([`firmware_verify_on_pi`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19370770827)): it accepted the image and refused a copy with one added byte. A [second check](https://gitlab.com/opstime-labs/mission-control/-/jobs/19371212438) started four minutes after the certificate had expired, and the Pi still accepted the image, because the timestamp proves when it was signed. The job [`firmware_install_on_pi`](https://gitlab.com/opstime-labs/mission-control/-/jobs/19375461908) in [GitLab #189](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3258299424) then installed a certificate-signed image on that Pi: it checked the image again, the self-test passed, and the active release changed from `155-a3edfcf` to `189-b107d16`. Wrong board and rollback are tested only on emulated ARM Debian.

**Two ways of signing.** Since MCO-97 the image is signed with certificates: section 8. Sections 1 to 4 describe the older way, with the key `firmware`, and everything both ways share: header, payload, SBOM, jobs and the later checks. The older way last ran in [GitLab #186](https://gitlab.com/opstime-labs/mission-control/-/pipelines/3257396115). CI has no access to that key any more.

## 1. Image format

The older way. With certificates, a larger block replaces the first row (section 8).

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
| `firmware_sign` | Signs the header with a certificate from Vault and gets a timestamp, then the SBOM must match the image, then seven changed images and a changed SBOM must be refused, then both are uploaded to Nexus, the SBOM first |
| `firmware_verify_on_pi` | Starts by itself. The Pi checks the real image and must refuse a changed copy. Changes nothing. If the Pi is off, this is a warning and the pipeline goes on |
| `firmware_install_on_pi` | Started by hand (section 9). The Pi checks the image again, installs it, and the job reads back which release is active |

**When they run (MCO-84).** On `main`, when a push changes a firmware input: the C code, `infra/firmware/`, a pinned key or certificate, or a firmware script (the list is `.firmware_inputs` in [`.gitlab-ci.yml`](../.gitlab-ci.yml)). Other pushes skip all four jobs, because the deployed container doesn't use this image. To run them anyway, start a pipeline on `main` with the input `ENABLE_FIRMWARE=true`. Do that after a firmware change whose pipeline was cancelled or failed before `firmware_sign`, because the next push doesn't build it again. Do it also after changing the firmware jobs in `.gitlab-ci.yml`, which isn't on the list.

The last three jobs appear only when `ci/keys/firmware.pub` exists. The login role for firmware is separate from the one for `release-blob` and `cosign`, so a token for those can't sign something the Pi accepts as firmware.

## 3. What the Pi checks, in order

[`infra/firmware/fw-update.sh`](../infra/firmware/fw-update.sh):

1. The signature is valid: with certificates, the four checks in section 8; the older way, for the public key in `/etc/mission-control-fw/firmware.pub`.
2. The file size and the payload hash match the signed header.
3. The product and the board match (`/proc/device-tree/compatible`).
4. The security version isn't lower than the highest one installed before. An old image with a known bug still has a valid signature, so the signature alone doesn't stop a downgrade.

`install` also copies the image to a root-only folder before checking it, so it can't be swapped between check and use. It then runs the self-test, switches the `current` link and raises the counter. Any failure before the switch leaves the installed release as it was.

To block downgrades after a security fix, raise `FW_SECURITY_VERSION` in [`firmware.conf`](../infra/firmware/firmware.conf) in the same PR.

## 4. Setup of the older way

Kept for reference. For a new Pi, use section 8.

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
| Where trust starts | A root certificate file that root can replace | A key hash in one-time-programmable (OTP) memory |
| What is checked | One update image, when it is installed | Each boot stage, at every power-on |
| Rollback counter | A file that root can edit | Ideally hardware, such as fuses or RPMB |

* **It protects against** a changed, swapped or wrong image in Nexus or on the way to the Pi, and against installing an old vulnerable one.
* **It doesn't protect against** someone who is root on the Pi, or who can take out the SD card. They can replace the script, the root certificate or the counter. That includes whoever holds the SSH key of `deployer`: the user is in the `docker` group, and anyone in that group can become root through a container.
* **Installed files aren't checked again** at boot or at run time.
* The gateway container doesn't use this library; it ships its own copy in the signed container image.

Real secure boot is possible on this chip family: the BCM2711 boot flow can check a customer RSA-2048 key whose hash is stored in OTP ([Raspberry Pi security architecture](https://www.raspberrypi.com/documentation/security/security-architecture.html)). It isn't done here, because OTP can't be undone and a mistake can make the only test device unusable.

## 6. Limits

* GitLab only. No provenance for this image yet, and it isn't part of the evidence bundle.
* The SBOM says what was compiled. It isn't read back from the binaries, and it doesn't list the compiler or the small startup code that the compiler links in.
* The SBOM isn't sent to Dependency-Track. The CVE and licence gates check the same cJSON source in the same pipeline.
* The cross-compiler comes from Ubuntu packages at build time, on a base image pinned by digest. It isn't part of the signed builder image.
* Compiling the same commit twice gives identical bytes only while Ubuntu ships the same compiler version.

## 7. Tests

* `ci/tests/firmware-image-test.sh`: compiles twice and compares, tamper cases for both ways of signing, signed but untrue SBOMs (without cJSON, without a binary, of another image), an image that names no SBOM, unsigned image, wrong board, downgrade, broken counter, then a real install inside an emulated arm64 Debian 12 container.
* `ci/tests/vault-gitlab-jwt-test.sh --throwaway`: the token for images and releases can't use the older `firmware` key.
* `ci/tests/vault-firmware-pki-test.sh --throwaway`: section 8 against a real Vault, with a local timestamp server.

## 8. Signing with certificates (MCO-97)

Each build gets its own P-256 key and a 10-minute certificate from Vault. The Pi pins only a root certificate, so the signer can change without touching the Pi.

| Certificate | Key lives in | Lifetime |
| :--- | :--- | :--- |
| Firmware root, separate from the homelab CA used for TLS | Offline | 10 years |
| Firmware signing CA, code signing only | Vault (`pki-firmware`), can't be read out | 3 years |
| Build certificate, name `mission-control-firmware` | The memory of the `firmware_sign` job, deleted after one signature | 10 minutes |

**The trade-off.** With the key `firmware`, the private key never leaves Vault. Here a private key exists in the CI job for a moment. In return there is no long-lived firmware signing key to steal or rotate.

**The timestamp.** The certificate expires long before most installs, so an independent server (DigiCert, RFC 3161) confirms when the signature was made. The Pi checks the certificate at that time, not at the current time. A key stolen from a job is useless after 10 minutes, because the thief can't get a timestamp from the past. The Pi's own clock isn't used. The server sees only a hash. If it is down, `firmware_sign` fails and nothing is uploaded.

**Image.** A block of 25600 bytes replaces the 64-byte signature. It holds the signature, both certificates and the timestamp in fixed slots ([`firmware-x509.sh`](../ci/scripts/lib/firmware-x509.sh)). Header and payload are the same as before.

**What the Pi checks**, before the size, hash, board and rollback checks of section 3:

1. The timestamp is valid for this signature and leads to the pinned timestamp root.
2. The certificate leads to the pinned firmware root and was valid at that time.
3. The certificate is for code signing only and names `mission-control-firmware`. A TLS certificate from the same CA passes step 2, so this check is needed.
4. That certificate's key signed the header.

### Switching it on

The order matters. Until the last step, the pipeline signs as before. This is also how to set it up again with a new root.

**1. Can the CI runner reach the timestamp server, and does it lead to the root we pin?** On the mini PC, from a checkout:

```bash
echo test > /tmp/t && openssl ts -query -data /tmp/t -sha256 -cert -out /tmp/t.req
curl -sS -f -H 'Content-Type: application/timestamp-query' --data-binary @/tmp/t.req -o /tmp/t.resp http://timestamp.digicert.com
openssl ts -verify -queryfile /tmp/t.req -in /tmp/t.resp -CAfile ci/keys/timestamp-root.crt      # Verification: OK
```

**2. Root and Vault.** Get a temporary root token ([break-glass](../infra/vault/README.md#break-glass-root-re-run-bootstrap-rotate-keys)) and set `VAULT_ADDR`, `VAULT_CACERT`, `VAULT_CLI` and `GITLAB_PROJECT_ID` as in step 4 of that README. `bootstrap.sh` doesn't have to run again.

```bash
R=~/mc-firmware-root
infra/vault/firmware-root.sh create "$R"                            # asks for a new passphrase
infra/vault/setup-firmware-pki.sh csr /tmp/fw-int.csr
infra/vault/firmware-root.sh sign "$R" /tmp/fw-int.csr /tmp/fw-int.crt
infra/vault/setup-firmware-pki.sh install /tmp/fw-int.crt "$R/root.crt"
docker exec -e VAULT_TOKEN vault vault token revoke -self; unset VAULT_TOKEN
```

Vault warns that no authority information access is configured. That is fine: every image carries its intermediate. Then move `root.key` offline and keep `root.crt`.

**3. Pi**, as an admin, from a checkout you trust. Compare the fingerprint of `root.crt` with the one that `create` printed. From here on the Pi accepts only certificates, even if `firmware.pub` is still there:

```bash
sudo install -D -o root -g root -m 755 infra/firmware/fw-update.sh /opt/mission-control-fw/bin/fw-update.sh
sudo install -D -o root -g root -m 644 ci/keys/timestamp-root.crt /etc/mission-control-fw/timestamp-root.crt
sudo install -D -o root -g root -m 644 root.crt /etc/mission-control-fw/root-ca.crt
```

**4. Git.** Commit `root.crt` as `ci/keys/firmware-root.crt` in a PR. Its merge runs the firmware jobs with certificates.

**5. Close the old way.** With a Vault admin token: `vault policy delete ci-sign-firmware`. The key `firmware` stays in Vault, but no CI job can use it.

**To go back**, revert the PRs of MCO-97, run `bootstrap.sh` again and remove `/etc/mission-control-fw/root-ca.crt` from the Pi.

### Limits of this way

* No revocation check on the Pi. If the signing CA in Vault is compromised, the Pi needs a new root, installed by hand.
* Any job on protected `main` can ask for the login role. The role limits what its token can do, not which job asks.
* The Pi's `openssl` has to read certificates and a timestamp before anything is trusted. The old format had only a fixed 64-byte signature there.
* On the real Pi, only a copy with one added byte was tried as a bad image. Self-made certificates and a missing timestamp are refused in `firmware_sign`; a key used after its certificate expired is refused in local tests.

## 9. Installing from the pipeline (MCO-98)

The job `firmware_install_on_pi` is a button in GitLab. It sends the image over SSH to `fw-update.sh install -`. The Pi decides: it copies the image to a root-only folder, makes every check of section 3, runs the self-test and only then switches. A failed check in the pipeline can't let a bad image in.

**Setup on the Pi**, once, as an admin, from a checkout you trust:

```bash
sudo install -D -o root -g root -m 755 infra/firmware/fw-update.sh /opt/mission-control-fw/bin/fw-update.sh
sudo visudo -cf infra/firmware/sudoers && sudo install -o root -g root -m 440 infra/firmware/sudoers /etc/sudoers.d/mission-control-fw
```

[`infra/firmware/sudoers`](../infra/firmware/sudoers) lets `deployer` run exactly one command as root, `fw-update.sh install -`, with no other argument and without choosing the root certificate. It is not a wall around `deployer`: see the limit about the `docker` group in section 5.

**To go back to an older build**, press the button in that build's pipeline (images are kept for 90 days). The Pi accepts it if its security version isn't lower than the device minimum.

**To switch this off**, delete `/etc/sudoers.d/mission-control-fw` on the Pi. The job then fails and nothing changes.
