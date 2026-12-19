#=================================================================================================================
# Build Agent Dockerfile for .NET Development + SonarScanner              
# Build and push this image with the following tagging convention:
# Tag : <dotnet-version>.<java-version>-sonar<scanner-version>-<image-revision>
# For example, for .NET 10.0, Java 21, SonarScanner 9.0.1, and image revision 1:
# docker build -t nexus.homelab.local:8082/infrastructure/dotnet-builder:10.0-jdk21-sonar9.0.1-r3 infra/builder/
# docker push nexus.homelab.local:8082/infrastructure/dotnet-builder:10.0-jdk21-sonar9.0.1-r3
#==================================================================================================================
FROM mcr.microsoft.com/dotnet/sdk:10.0-noble

ENV DEBIAN_FRONTEND=noninteractive \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 \
    PATH="/usr/local/bin:${PATH}"

# Java 21 LTS headless for the SonarQube scanner; native toolchain + gates for src/native:
# gcc/cmake (build), valgrind (leaks), cppcheck + clang-tidy (static analysis, r3, MCO-52)
RUN apt-get update -qq \
    && apt-get install -y --no-install-recommends openjdk-21-jre-headless cmake make gcc libc6-dev valgrind \
       cppcheck clang-tidy \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Install dotnet-sonarscanner into the global system binary path
RUN dotnet tool install --tool-path /usr/local/bin dotnet-sonarscanner --version 9.0.1

# Ensure both the shim and the .store directory are readable and executable by non-root users
RUN chmod -R a+rx /usr/local/bin/dotnet-sonarscanner /usr/local/bin/.store