#!/usr/bin/env bash
# Local test of infra/nexus (MCO-95): the real Nexus and nginx, throwaway data, CA, names and ports.
#   sudo ci/tests/nexus-tls-test.sh      about 4 minutes; needs Docker, root (data of UID 200) and rsync
# Proves: the certificate script, a switch that fails and goes back by itself, the switch, HTTPS on
# the same ports, plain HTTP refused, uploads and image push/pull through nginx, the list of HTTP clients, a recreated Nexus,
# and the way back with the data written in between.
# Not covered: Docker daemon, K3s, Kyverno, NuGet restore and the CI scripts as HTTPS clients.
# Env: NEXUS_TEST_IMAGE (default sonatype/nexus3:3.99.2)
set -euo pipefail
cd "$(dirname "$0")/../.."
[ "$EUID" -eq 0 ] || { echo "Run as root." >&2; exit 1; }
pass() { echo "PASS: $*"; }; fail() { echo "FAIL: $*" >&2; exit 1; }
# shellcheck source=../scripts/lib/tool-images.sh
. ci/scripts/lib/tool-images.sh   # CRANE_IMAGE
IMAGE="${NEXUS_TEST_IMAGE:-sonatype/nexus3:3.99.2}"
HOST=nexus.homelab.local
WORK="$(mktemp -d)"; chmod 755 "$WORK"
export COMPOSE_PROJECT_NAME="nexustls$$" NEXUS_CONTAINER="nexustls$$" NEXUS_DATA="$WORK/data" NEXUS_TLS_DIR="$WORK/tls" \
  NEXUS_BACKUP="$WORK/backup" NEXUS_PORT=28081 NEXUS_DOCKER_PORT=28082 CA_CERT="$WORK/ca/ca/ca.crt" NEXUS_IP=127.0.0.1
# switch.sh writes .env next to the compose file: work on a copy, so a real one is never touched.
cp -R infra/nexus "$WORK/nexus"; N="$WORK/nexus"
cleanup() {
  ( cd "$N" && NEXUS_IMAGE=x docker compose down >/dev/null 2>&1 ) || true
  docker rm -fv "$NEXUS_CONTAINER" "$NEXUS_CONTAINER-before-tls" "$NEXUS_CONTAINER-blocker" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "=== Certificate scripts"
infra/vault/tls/make-homelab-ca.sh "$WORK/ca" >/dev/null 2>&1
SUM="$(sha256sum "$WORK/ca/ca/ca.key")"
if infra/vault/tls/make-homelab-ca.sh "$WORK/ca" >/dev/null 2>&1; then fail "a second run replaced the CA"; fi
[ "$(sha256sum "$WORK/ca/ca/ca.key")" = "$SUM" ] || fail "the CA key changed"
pass "make-homelab-ca.sh does not replace a CA"
infra/vault/tls/make-homelab-ca.sh "$WORK/otherca" >/dev/null 2>&1
if infra/tls/issue-server-cert.sh "$WORK/otherca/ca/ca.key" "$HOST" 10.0.0.182 "$WORK/x" 2>/dev/null; then fail "wrong CA key accepted"; fi
infra/tls/issue-server-cert.sh "$WORK/ca/ca/ca.key" "$HOST" 10.0.0.182 "$NEXUS_TLS_DIR"
if infra/tls/issue-server-cert.sh "$WORK/ca/ca/ca.key" "$HOST" 10.0.0.182 "$NEXUS_TLS_DIR" 2>/dev/null; then fail "key overwritten"; fi
pass "issue-server-cert.sh: refuses another CA's key and an overwrite"

echo "=== The Nexus that runs today: docker run, plain HTTP"
mkdir "$NEXUS_DATA"; chown 200:200 "$NEXUS_DATA"
docker run -d --name "$NEXUS_CONTAINER" --restart always -p 28081:8081 -p 28082:8082 -v "$NEXUS_DATA:/nexus-data" --memory=6g --cpus=4 "$IMAGE" >/dev/null
curl_() { curl -sS --noproxy "$HOST" --resolve "$HOST:28081:127.0.0.1" --resolve "$HOST:28082:127.0.0.1" "$@"; }
wait_http() { for _ in {1..90}; do curl_ -f -o /dev/null "http://$HOST:28081/service/rest/v1/status" 2>/dev/null && return; sleep 2; done; fail "Nexus did not start"; }
wait_http
PASSWORD="$(cat "$NEXUS_DATA/admin.password")"
printf 'user = "admin:%s"\n' "$PASSWORD" > "$WORK/curl.conf"
api() { curl_ -f -K "$WORK/curl.conf" -H 'Content-Type: application/json' "$@"; }
V1="http://$HOST:28081/service/rest/v1"
EULA="$(api "$V1/system/eula")"
api -X POST "$V1/system/eula" -d "$(sed -E 's/"accepted" *: *false/"accepted":true/' <<< "$EULA")"
STORAGE='"online":true,"storage":{"blobStoreName":"default","strictContentTypeValidation":false,"writePolicy":"ALLOW"}'
api "$V1/repositories/raw/hosted" -d "{\"name\":\"raw-hosted\",$STORAGE}"
api "$V1/repositories/docker/hosted" -d "{\"name\":\"docker-hosted\",$STORAGE,\"docker\":{\"v1Enabled\":false,\"forceBasicAuth\":false,\"httpPort\":8082}}"
api -X PUT "$V1/security/realms/active" -d '["NexusAuthenticatingRealm","DockerToken"]'
api -X PUT "$V1/security/anonymous" -d '{"enabled":true,"userId":"anonymous","realmName":"NexusAuthorizingRealm"}' >/dev/null
# Many setups have this one, and it holds the old address.
api -o /dev/null "$V1/capabilities" -d "{\"type\":\"baseurl\",\"enabled\":true,\"properties\":{\"url\":\"http://$HOST:28081\"}}"
echo before > "$WORK/before.txt"
api --upload-file "$WORK/before.txt" "http://$HOST:28081/repository/raw-hosted/before.txt"
crane_() {   # crane_ <args>: with the test CA, logged in
  docker run --rm --network host --add-host "$HOST:127.0.0.1" -v "$CA_CERT:/ca.crt:ro" -e SSL_CERT_FILE="${CRANE_CA-/ca.crt}" -e P="$PASSWORD" \
    --entrypoint sh "$CRANE_IMAGE" -c 'printf %s "$P" | crane auth login "$0" -u admin --password-stdin >/dev/null 2>&1; crane "$@"' "$HOST:28082" "$@"
}
docker pull -q "$CRANE_IMAGE" >/dev/null; docker save "$CRANE_IMAGE" -o "$WORK/image.tar"
push() { docker run --rm --network host --add-host "$HOST:127.0.0.1" -v "$CA_CERT:/ca.crt:ro" -v "$WORK/image.tar:/i.tar:ro" -e SSL_CERT_FILE=/ca.crt -e P="$PASSWORD" \
    --entrypoint sh "$CRANE_IMAGE" -c 'printf %s "$P" | crane auth login "$0" -u admin --password-stdin >/dev/null 2>&1; crane push "$@"' "$HOST:28082" /i.tar "$@" 2>/dev/null; }
REF="$(push --insecure "$HOST:28082/test/one:1")"
pass "test Nexus with a file and an image: ${REF##*@}"

echo "=== Switch"
if "$N/switch.sh" check 2>"$WORK/err"; then fail "a key with the wrong owner was accepted"; fi
grep -q 'chown 101:101' "$WORK/err" || fail "unexpected: $(cat "$WORK/err")"
chown 101:101 "$NEXUS_TLS_DIR" "$NEXUS_TLS_DIR/nexus.key"; chmod 400 "$NEXUS_TLS_DIR/nexus.key"
"$N/switch.sh" check
docker run -d --name "$NEXUS_CONTAINER-blocker" -p 28083:80 "$(sed -n 's/^ *image: \(nginx.*\)$/\1/p' infra/nexus/compose.yml)" >/dev/null
if NEXUS_DOCKER_PORT=28083 "$N/switch.sh" apply >"$WORK/failed.log" 2>&1; then fail "the switch passed with a blocked port"; fi
wait_http
[ "$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$NEXUS_CONTAINER")" = always ] || fail "restart policy not restored"
[ "$(curl_ "http://$HOST:28081/repository/raw-hosted/before.txt")" = before ] || fail "data lost after a failed switch"
pass "a switch that fails goes back to the old container by itself"
"$N/switch.sh" apply
[ "$(docker inspect -f '{{.State.Running}}' "$NEXUS_CONTAINER-before-tls")" = false ] || fail "both containers run"
[ -d "$NEXUS_BACKUP/db" ] || fail "backup incomplete"
pass "switch and backup"

echo "=== HTTPS on the same ports, plain HTTP refused"
S="https://$HOST:28081"
[ "$(curl_ --cacert "$CA_CERT" "$S/repository/raw-hosted/before.txt")" = before ] || fail "file over HTTPS"
pass "a file from before the switch, over HTTPS"
for url in "http://$HOST:28081/repository/raw-hosted/before.txt" "http://$HOST:28082/v2/"; do
  [ "$(curl_ -K "$WORK/curl.conf" -o "$WORK/out" -w '%{http_code}' "$url")" = 400 ] || fail "plain HTTP is answered: $url"
  grep -q 'plain HTTP request was sent to HTTPS port' "$WORK/out" || fail "not refused by nginx: $url"
done
pass "plain HTTP is refused on both ports, also with a valid login"
if curl_ -o /dev/null "$S/" 2>/dev/null; then fail "a client without the CA accepted the certificate"; fi
if curl_ --cacert "$CA_CERT" --tls-max 1.1 -o /dev/null "$S/" 2>/dev/null; then fail "TLS 1.1 accepted"; fi
pass "refused: a client without the CA, and TLS 1.1"
head -c 600000000 /dev/urandom > "$WORK/big"
api --cacert "$CA_CERT" --upload-file "$WORK/big" "$S/repository/raw-hosted/big"
curl_ -f --cacert "$CA_CERT" "$S/repository/raw-hosted/big" | cmp - "$WORK/big" || fail "a large file changed on the way"
pass "600 MB up and down over HTTPS, unchanged"
[ "$(crane_ digest "$REF")" = "${REF##*@}" ] || fail "image from before the switch over HTTPS"
if CRANE_CA=/none crane_ digest "$REF" >/dev/null 2>&1; then fail "a registry client without the CA was accepted"; fi
NEW="$(push "$HOST:28082/test/two:1")"; [ "${NEW##*@}" = "${REF##*@}" ] || fail "push over HTTPS"
pass "images: same digest over HTTPS, push works, no CA = refused"
curl_ -A old-client -o /dev/null "http://$HOST:28081/repository/raw-hosted/before.txt"
OUT="$("$N/check.sh" http-clients 10m)" && fail "HTTP clients not reported"
grep -q 'port=8081 .*GET "old-client"' <<< "$OUT" || fail "old-client is not in the list: $OUT"
pass "check.sh http-clients names the program that tried HTTP"

# Without anonymous image pulls Nexus asks for a Basic login instead (this is how the homelab runs).
api --cacert "$CA_CERT" -X PUT "$S/service/rest/v1/repositories/docker/hosted/docker-hosted" \
  -d "{\"name\":\"docker-hosted\",$STORAGE,\"docker\":{\"v1Enabled\":false,\"forceBasicAuth\":true,\"httpPort\":8082}}"
OUT="$("$N/check.sh")" || fail "check.sh refuses a registry with Basic login"
grep -q 'registry asks for a login' <<< "$OUT" || fail "Basic login not recognised: $OUT"
[ "$(crane_ digest "$REF")" = "${REF##*@}" ] || fail "image over HTTPS with Basic login"
pass "a registry with Basic login: check.sh passes, images work"

echo "=== Nexus recreated, then the way back"
( cd "$N" && docker compose up -d --force-recreate --wait --wait-timeout 300 nexus >/dev/null 2>&1 )
sleep 11   # nginx looks the address up every 10 seconds
"$N/check.sh" >/dev/null || fail "nginx does not find the recreated Nexus"
pass "a recreated Nexus is found again"
api --cacert "$CA_CERT" --upload-file "$WORK/before.txt" "$S/repository/raw-hosted/after.txt"
"$N/switch.sh" rollback; wait_http
[ "$(curl_ "http://$HOST:28081/repository/raw-hosted/after.txt")" = before ] || fail "data written after the switch is lost"
if docker container inspect "$NEXUS_CONTAINER-tls" >/dev/null 2>&1; then fail "nginx still there"; fi
pass "rollback: plain HTTP again, with the data written after the switch"
echo "ALL TESTS PASSED"
