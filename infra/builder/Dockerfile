#=================================================================================================================
# CI builder image: .NET SDK + SonarScanner + native C toolchain and gates (gcc, cmake, valgrind, cppcheck,
# clang-tidy). Every pipeline runs build-and-test inside it, so it gets the same supply-chain controls as the
# release image (MCO-53):
#
#   Generated   GitLab job publish_builder_image (.gitlab-ci.yml) runs ci/scripts/builder-image-publish.sh on
#               main when infra/builder/** changes (or by hand). Name + tag live in infra/builder/image.env.
#   Pushed      once, to Nexus as <repo>:<tag>; an existing tag is refused (bump -rN, never re-push).
#   Scanned     Trivy on the pushed DIGEST; HIGH/CRITICAL fail. Accepted findings, each with a reason and an
#               expiry: by CVE in infra/builder/.trivyignore.yaml, by whole package (linux-libc-dev kernel
#               headers) in infra/builder/trivy-ignore.rego.
#   SBOM        CycloneDX of the same digest (ci/scripts/sbom-image.sh), kept as a job artifact.
#   Signed      cosign with the Vault transit key (hashivault://cosign, ci/scripts/sign-image.sh), and the
#               SBOM attested onto the digest (ci/scripts/attest-sbom.sh). The private key never leaves Vault.
#   Verified    by the publish job right away, and by every pipeline before use: DOTNET_BUILDER_IMAGE is
#               pinned as <repo>:<tag>@sha256:<digest>; build-and-test verifies the signature + SBOM with
#               ci/keys/cosign.pub before running anything in it (enabled in the follow-up to MCO-53).
#
# Do not build and push this by hand: an unsigned image will not pass verification.
#=================================================================================================================
FROM mcr.microsoft.com/dotnet/sdk:10.0-noble

ENV DEBIAN_FRONTEND=noninteractive \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 \
    PATH="/usr/local/bin:${PATH}"

# Java 21 LTS headless for the SonarQube scanner; native toolchain + gates for src/native:
# gcc/cmake (build), valgrind (leaks), cppcheck + clang-tidy (static analysis, MCO-52)
RUN apt-get update -qq \
    && apt-get install -y --no-install-recommends openjdk-21-jre-headless cmake make gcc libc6-dev valgrind \
       cppcheck clang-tidy \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Install dotnet-sonarscanner into the global system binary path
RUN dotnet tool install --tool-path /usr/local/bin dotnet-sonarscanner --version 9.0.1

# Ensure both the shim and the .store directory are readable and executable by non-root users
RUN chmod -R a+rx /usr/local/bin/dotnet-sonarscanner /usr/local/bin/.store