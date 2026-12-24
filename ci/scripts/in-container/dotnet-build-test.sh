#!/usr/bin/env bash
# Runs INSIDE the dotnet-builder image (called by ci/scripts/build/build-and-test.sh). Not for direct CI use.
set -euo pipefail

if [ "${1:-}" = "restore" ]; then
  # Restore only: build-and-test.sh runs the NuGet licence gate on the restored packages next (MCO-63).
  echo "--> Restore (locked mode, private feed) into ${NUGET_PACKAGES}"
  dotnet restore MissionControl.sln --locked-mode --configfile nuget.config
  exit 0
fi

echo "--> [Native gate] Static analysis: cppcheck, clang-tidy, gcc -fanalyzer (+ planted-bug comparison)"
bash /workspace/ci/scripts/in-container/native-static-analysis.sh   # reports in native-scan/

echo "--> [Native gate] ASan/UBSan sanitizer harness"
gcc -g -O1 -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -fno-omit-frame-pointer \
  -isystem src/native/third_party/cjson \
  src/native/test_sensor_hal.c src/native/sensor_hal.c src/native/third_party/cjson/cJSON.c -o /tmp/test_sensor_hal_asan
/tmp/test_sensor_hal_asan

echo "--> [Native gate] CMake build + Valgrind leak check"
cmake -S src/native -B /tmp/native-build -DCMAKE_BUILD_TYPE=Debug
cmake --build /tmp/native-build
valgrind --leak-check=full --show-leak-kinds=all --errors-for-leak-kinds=all --error-exitcode=1 \
  /tmp/native-build/test_sensor_hal

echo "--> Restore (locked mode; already restored by the first run, so this only re-checks the lock files)"
dotnet restore MissionControl.sln --locked-mode --configfile nuget.config

echo "--> Format check: dotnet format whitespace + style must make no changes (fix locally: dotnet format)"
# Analyzer rules are not checked here: the build below already fails on every analyzer warning
# (TreatWarningsAsErrors, AnalysisMode=All). 'dotnet format analyzers' also disagrees with the build
# (it reports CA1515 on the public xUnit test class, which must stay public), so it is left out.
dotnet format whitespace MissionControl.sln --verify-no-changes --no-restore -v minimal
dotnet format style MissionControl.sln --verify-no-changes --no-restore -v minimal

echo "--> SonarQube begin (quality gate is waited on at 'end')"
# skipJreProvisioning: use the image's Java, which we scan and sign, not one downloaded from the server (MCO-83).
dotnet-sonarscanner begin /k:"$SONAR_PROJECT_KEY" \
  /d:sonar.host.url="$SONAR_HOST_URL" /d:sonar.token="$SONAR_TOKEN" \
  /d:sonar.cs.vstest.reportsPaths="/workspace/TestResults/*.trx" \
  /d:sonar.cs.opencover.reportsPaths="/workspace/TestResults/**/coverage.opencover.xml" \
  /d:sonar.qualitygate.wait=true /d:sonar.scanner.scanAll=false \
  /d:sonar.scanner.skipJreProvisioning=true

echo "--> Build (zero warnings, deterministic)"
dotnet build MissionControl.sln -c Release --no-restore \
  /p:TreatWarningsAsErrors=true /p:ContinuousIntegrationBuild=true /p:Deterministic=true

echo "--> Test (TRX + JUnit results; coverage: OpenCover for SonarQube, Cobertura for the CI tool; generated code left out)"
# TRX is for SonarQube, Azure and the evidence bundle; JUnit is what GitLab and the Jenkins junit step read.
# Azure's agent keeps its workspace between runs: coverage left from an older run would be merged in.
rm -rf /workspace/TestResults || echo "WARNING: old TestResults could not be removed; coverage may include an older run" >&2
mkdir -p /workspace/TestResults
dotnet test tests/MissionControl.Tests/MissionControl.Tests.csproj -c Release --no-build \
  --logger "trx;LogFileName=test_results.trx" --logger "junit;LogFilePath=/workspace/TestResults/junit.xml" \
  --results-directory /workspace/TestResults \
  --collect:"XPlat Code Coverage" \
  -- DataCollectionRunSettings.DataCollectors.DataCollector.Configuration.Format=opencover,cobertura \
  'DataCollectionRunSettings.DataCollectors.DataCollector.Configuration.ExcludeByFile=**/*.g.cs'

echo "--> SonarQube end (fails here if the quality gate fails)"
dotnet-sonarscanner end /d:sonar.token="$SONAR_TOKEN"

echo "--> Publish framework-dependent release layout to publish_raw/"
rm -rf /workspace/publish_raw
dotnet publish src/MissionControl.Api/MissionControl.Api.csproj -c Release --no-restore \
  -o /workspace/publish_raw /p:ContinuousIntegrationBuild=true /p:UseAppHost=false
