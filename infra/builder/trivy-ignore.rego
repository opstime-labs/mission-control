# Whole-package accepts for the CI BUILDER image (infra/builder), MCO-53. Trivy's YAML ignore
# file matches by CVE id only, so a package with hundreds of CVEs goes here instead. Same rule as
# the YAML file: a reason and an expiry. After the date the findings fail the publish job again.
# Passed by ci/scripts/build/builder-image-publish.sh as TRIVY_IGNORE_POLICY (trivy --ignore-policy).
package trivy

import rego.v1

default ignore := false

# linux-libc-dev: 634 HIGH/CRITICAL on 2026-12-19 (GitLab job 19146101203), all "affected" with
# no Ubuntu fix. The package holds Linux kernel *headers* (/usr/include/linux) that gcc needs to
# compile src/native; it contains no kernel. Containers run on the host's kernel, so these CVEs
# belong to the homelab host's kernel patching, not to this image. Re-review on expiry.
ignore if {
	input.PkgName == "linux-libc-dev"
	time.now_ns() < time.parse_rfc3339_ns("2027-01-31T00:00:00Z")
}
