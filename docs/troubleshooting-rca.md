# Problems solved

Real failures from building this lab, with the root cause and the fix.

## Deployment target

| Symptom | Root cause | Fix |
| :--- | :--- | :--- |
| Connections to port 80 timed out while the proxy container was running | Leftover K3s/Flannel `iptables` rules caught incoming traffic before Docker did | Removed the old network interfaces and rules, and moved the proxy to port 8085 |
| Ansible: `Cannot create container when image is not specified!` | `state: stopped` tries to create a container that doesn't exist | The role checks that the container exists before changing its state |
| Rollback failed with `Connection refused` | The slot listened only on the Docker bridge address, but the check probed `127.0.0.1` | Slots listen on all interfaces, and every playbook uses the same port variables |
| Ansible: `dict has no attribute 'quarantined_double_fault'` | After a fail-safe lock, the state file held a value the blue/green switch didn't expect | Any state other than blue or green now means recovery, and the deploy starts on blue |
| `/dev/i2c-1 is not bound` stopped the deploy | The I2C controller was off in the Pi's boot settings | Enabled the overlay and driver. The pre-flight check had done its job |

## Build and dependencies

| Symptom | Root cause | Fix |
| :--- | :--- | :--- |
| `NU1004: The packages lock file is inconsistent` | A new test package changed the dependency graph without a lock file update | Update the lock file locally and commit it; CI only restores in locked mode |
| `dotnet-sonarscanner: command not found` | The tool was installed under root's home, and the job ran with another `HOME` | Installed it in `/usr/local/bin` in the builder image |
| SonarScanner: `Permission denied` | Tools installed as root weren't executable for other users | The builder image makes the tool store readable and executable for all |

## CI runners

| Symptom | Root cause | Fix |
| :--- | :--- | :--- |
| BuildKit push: `no such host` for the private registry | BuildKit runs in its own container and ignores the host's `/etc/hosts` | The BuildKit builder uses the host network |
| BuildKit push: `server gave HTTP response to HTTPS client` | BuildKit expects TLS; the lab registry is plain HTTP | Marked this one registry as HTTP in the BuildKit configuration. Since MCO-95 Nexus has TLS, and BuildKit gets the homelab CA instead |
| `actions/checkout`: `EACCES: permission denied` | An earlier container job left files owned by root | First a `chown` when the build exited, but a killed job skipped it. Now the build container runs as the CI user, so its files never belong to root (MCO-73) |
| Trivy crashed in one pipeline while another ran | Four CI tools shared one cache volume, and one read the database while another replaced it | One cache volume per CI tool |

## Credentials

| Symptom | Root cause | Fix |
| :--- | :--- | :--- |
| Tokens could be seen in the process list | `curl -u` and `-e name=value` put secrets on the command line | Private temporary files for `curl -K`, and Ansible Vault for deploy secrets |
