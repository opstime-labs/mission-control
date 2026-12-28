#!/usr/bin/env bash
# Move the running Nexus container behind nginx with TLS (MCO-95). Run on the mini PC with sudo.
#   sudo infra/nexus/switch.sh check      can the switch run? changes nothing
#   sudo infra/nexus/switch.sh apply      backup while Nexus runs, stop it, copy the rest, start it with nginx
#   sudo infra/nexus/switch.sh rollback   back to the container that ran before, on plain HTTP only
# If apply fails or is interrupted, it goes back by itself. Same data folder and same Nexus image before and
# after, so nothing written in between is lost. The old container is kept, stopped, as nexus-before-tls.
# Env (defaults fit the homelab): NEXUS_CONTAINER nexus, NEXUS_DATA /opt/nexus-data, NEXUS_TLS_DIR
#      /opt/nexus-tls, NEXUS_BACKUP /opt/nexus-backup, NEXUS_PORT 8081, NEXUS_DOCKER_PORT 8082, CA_CERT
set -euo pipefail
cd "$(dirname "$0")"
export NEXUS_CONTAINER="${NEXUS_CONTAINER:-nexus}" NEXUS_DATA="${NEXUS_DATA:-/opt/nexus-data}"
export NEXUS_TLS_DIR="${NEXUS_TLS_DIR:-/opt/nexus-tls}"
BACKUP="${NEXUS_BACKUP:-/opt/nexus-backup}"
OLD="${NEXUS_CONTAINER}-before-tls"
CA_CERT="${CA_CERT:-../../ci/keys/homelab-ca.crt}"
HOST=nexus.homelab.local
die() { echo "STOP: $*" >&2; exit 1; }
exists() { docker container inspect "$1" >/dev/null 2>&1; }
[ "$EUID" -eq 0 ] || die "run with sudo: the data belongs to UID 200."

preflight() {
  local crt="$NEXUS_TLS_DIR/nexus.crt" key="$NEXUS_TLS_DIR/nexus.key" image need free
  command -v rsync >/dev/null || die "rsync is missing: apt-get install rsync"
  docker compose version >/dev/null 2>&1 || die "the docker compose plugin is missing"
  if exists "$OLD"; then die "$OLD exists: the switch was already done. To go back: switch.sh rollback"; fi
  [ "$(docker container inspect -f '{{.State.Running}}' "$NEXUS_CONTAINER" 2>/dev/null)" = true ] || die "container $NEXUS_CONTAINER is not running"
  [ "$(docker container inspect -f '{{range .Mounts}}{{if eq .Destination "/nexus-data"}}{{.Source}}{{end}}{{end}}' "$NEXUS_CONTAINER")" = "$NEXUS_DATA" ] \
    || die "$NEXUS_CONTAINER does not keep its data in $NEXUS_DATA"

  if [ ! -s "$crt" ] || [ ! -s "$key" ]; then die "no certificate in $NEXUS_TLS_DIR (docs/nexus-tls.md, step 1)"; fi
  openssl verify -CAfile "$CA_CERT" -verify_hostname "$HOST" "$crt" >/dev/null 2>&1 || die "$crt is not from the homelab CA, or not for $HOST"
  [ "$(openssl x509 -in "$crt" -noout -pubkey)" = "$(openssl pkey -in "$key" -pubout)" ] || die "nexus.key does not belong to nexus.crt"
  [ "$(stat -c '%u %a' "$key")" = "101 400" ] || die "run: chown 101:101 $key && chmod 400 $key"
  if [ -e "$NEXUS_TLS_DIR/ca.key" ]; then die "the CA key does not belong on this server: remove $NEXUS_TLS_DIR/ca.key"; fi

  # The same image, by digest. ":latest" may be a newer one by now, and that would upgrade the database.
  image="$(docker image inspect -f '{{if .RepoDigests}}{{index .RepoDigests 0}}{{end}}' \
    "$(docker container inspect -f '{{.Image}}' "$NEXUS_CONTAINER")")"
  [ -n "$image" ] || die "cannot read the digest of the running Nexus image"
  export NEXUS_IMAGE="$image"
  need="$(du -sk "$NEXUS_DATA" | cut -f1)"; mkdir -p "$BACKUP"; chmod 700 "$BACKUP"
  free="$(df -Pk "$BACKUP" | awk 'NR==2{print $4}')"
  [ "$free" -gt $((need + need / 10)) ] || die "not enough space in $BACKUP: $((need / 1048576)) GB needed"

  docker compose pull -q tls
  docker compose run --rm --no-deps -T --entrypoint nginx tls -t -q || die "nginx refuses its configuration or the certificate"
  echo "Ready: $NEXUS_CONTAINER runs $(docker container inspect -f '{{index .Config.Labels "version"}}' "$NEXUS_CONTAINER") ($NEXUS_IMAGE), data $((need / 1048576)) GB"
}

go_back() {
  docker compose down --timeout 120 || true
  if exists "$OLD"; then docker rename "$OLD" "$NEXUS_CONTAINER"; fi
  docker update --restart=always "$NEXUS_CONTAINER" >/dev/null
  docker start "$NEXUS_CONTAINER" >/dev/null
  echo "Back on the old container, plain HTTP only: clients that use https:// stop working. Nexus needs a minute or two to start."
}

case "${1:-}" in
  check) preflight ;;
  apply)
    preflight
    umask 022
    printf '# Written by switch.sh: the Nexus image that ran before the switch. Not a secret.\nNEXUS_IMAGE=%s\n' "$NEXUS_IMAGE" > .env
    echo "--> Backup, first pass (Nexus keeps running)"
    # Files can disappear while Nexus runs (exit 24). The second pass, with Nexus stopped, is the real one.
    rsync -a --delete "$NEXUS_DATA/" "$BACKUP/" || [ $? -eq 24 ]
    trap 'echo "Not finished: going back." >&2; go_back' EXIT
    trap 'exit 130' INT TERM HUP
    echo "--> Stop Nexus ($(date +%T)) and copy what changed"
    docker update --restart=no "$NEXUS_CONTAINER" >/dev/null   # else it comes back after a reboot, on the same data
    docker stop --timeout 120 "$NEXUS_CONTAINER" >/dev/null
    rsync -a --delete "$NEXUS_DATA/" "$BACKUP/"
    docker rename "$NEXUS_CONTAINER" "$OLD"
    echo "--> Start Nexus behind nginx"
    docker compose up -d --wait --wait-timeout 300
    NEXUS_IP=127.0.0.1 ./check.sh
    trap - EXIT INT TERM HUP
    echo "Done ($(date +%T)). Backup: $BACKUP. Nexus answers on HTTPS only now (docs/nexus-tls.md)."
    ;;
  rollback)
    exists "$OLD" || die "no $OLD container: there is nothing to go back to"
    go_back
    ;;
  *) echo "usage: switch.sh check | apply | rollback" >&2; exit 64 ;;
esac
