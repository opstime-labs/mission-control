# syntax=docker/dockerfile:1

# Stage 1: Build & Publish via .NET 10 SDK
FROM mcr.microsoft.com/dotnet/sdk:10.0-noble AS build
WORKDIR /src

RUN apt-get update -qq \
    && apt-get install -y --no-install-recommends cmake make gcc libc6-dev \
    && rm -rf /var/lib/apt/lists/*

COPY Directory.Build.props nuget.config ./
COPY src/MissionControl.Api/MissionControl.Api.csproj src/MissionControl.Api/
COPY src/MissionControl.Api/packages.lock.json src/MissionControl.Api/

# Mount the Nexus URL and the CA of its certificate as BuildKit secrets, only for the restore step
RUN --network=host \
    --mount=type=secret,id=nuget_source_url \
    --mount=type=secret,id=nexus_ca,target=/run/nexus-ca/ca.crt \
    NUGET_SOURCE_URL="$(cat /run/secrets/nuget_source_url 2>/dev/null || echo 'https://api.nuget.org/v3/index.json')" && \
    export NUGET_SOURCE_URL SSL_CERT_DIR=/etc/ssl/certs:/run/nexus-ca && \
    dotnet restore "src/MissionControl.Api/MissionControl.Api.csproj" \
    --configfile nuget.config \
    --locked-mode

COPY src/native/ src/native/
COPY src/MissionControl.Api/ src/MissionControl.Api/
WORKDIR /src/src/MissionControl.Api

RUN dotnet publish MissionControl.Api.csproj \
    -c Release \
    --no-restore \
    -o /app/publish \
    /p:ContinuousIntegrationBuild=true \
    /p:UseAppHost=false

# Stage 2: Distroless Chiseled Runtime (.NET 10)
FROM mcr.microsoft.com/dotnet/aspnet:10.0-noble-chiseled AS final
WORKDIR /app

# The .NET base image sets APP_UID to 1654, so the user id in the built image is a number.
# hadolint ignore=DL3066
USER $APP_UID
COPY --from=build --chown=$APP_UID:$APP_UID /app/publish .

ENV ASPNETCORE_HTTP_PORTS=8080 \
    DOTNET_EnableDiagnostics=0 \
    DOTNET_CLI_TELEMETRY_OPTOUT=1

EXPOSE 8080
ENTRYPOINT ["dotnet", "MissionControl.Api.dll"]