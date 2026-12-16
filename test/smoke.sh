#!/bin/bash
# test/smoke.sh IMAGE -- boot the image the way Railway does and check what a deploy relies on:
# the healthcheck, the web client, the /railway-pair gate, and the credential store Orca picks.
#  1. ORCA_KEYRING_PASSWORD set: GNOME Keyring unlocks, Orca runs with gnome-libsecret, and the
#     password never reaches the logs or Orca's environment.
#  2. Restart on the same volume: the login keyring created in 1 opens again.
#  3. A different password on the same volume: the keyring stays locked and the log says so.
#  4. ORCA_KEYRING_PASSWORD unset: Orca falls back to basic and says so.
# The passwords are throwaway values made up here; no real credential is involved.
set -euo pipefail
img=${1:?usage: test/smoke.sh IMAGE}
port=18080
kpw="smoke-$RANDOM-$RANDOM-keyring"
vol=orca-smoke-$$
fail=0
pass() { echo "PASS $*"; }
bad() { echo "FAIL $*"; fail=1; }
cleanup() { docker rm -f orca-smoke >/dev/null 2>&1 || true; docker volume rm -f "$vol" >/dev/null 2>&1 || true; }
trap cleanup EXIT

since=0
logs() { if [ "$since" = 0 ]; then docker logs orca-smoke 2>&1; else docker logs --since "$since" orca-smoke 2>&1; fi; }
wait_ready() {
  for _ in $(seq 120); do
    logs | grep >/dev/null 'Orca server ready' && return 0
    sleep 2
  done
  logs | tail -40
  return 1
}
code() { curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port$1"; }
store() { docker exec orca-smoke pgrep -u orca -af 'orca-ide --no-sandbox' | grep -o -- '--password-store=[a-z-]*' | head -1; }
http_checks() {
  [ "$(code /healthcheck)" = 200 ] && pass "$1: /healthcheck 200" || bad "$1: /healthcheck $(code /healthcheck)"
  [ "$(code /)" = 200 ] && pass "$1: / 200" || bad "$1: / $(code /)"
  [ "$(code /railway-pair)" = 401 ] && pass "$1: /railway-pair asks for the setup password" || bad "$1: /railway-pair $(code /railway-pair)"
}
run() { # name, extra docker args...
  local name=$1; shift
  docker run -d --name orca-smoke -p "$port:8080" --memory 2g -v "$vol:/home/orca" \
    -e ORCA_SETUP_PASSWORD=smoke-setup "$@" "$img" >/dev/null
  wait_ready && pass "$name: Orca server ready" || bad "$name: Orca never became ready"
}

run keyring -e ORCA_KEYRING_PASSWORD="$kpw"
http_checks keyring
docker logs orca-smoke 2>&1 | grep >/dev/null 'GNOME Keyring unlocked' && pass "keyring: unlocked" || bad "keyring: not unlocked"
[ "$(store)" = --password-store=gnome-libsecret ] && pass "keyring: Orca uses gnome-libsecret" || bad "keyring: Orca uses '$(store)'"
docker exec orca-smoke test -s /home/orca/.local/share/keyrings/login.keyring && pass "keyring: login keyring on the volume" || bad "keyring: no login keyring on the volume"
docker logs orca-smoke 2>&1 | grep -F >/dev/null "$kpw" && bad "keyring: password in the logs" || pass "keyring: password not in the logs"
pid=$(docker exec orca-smoke pgrep -u orca -o -f 'orca-ide --no-sandbox')
docker exec orca-smoke grep -qzF ORCA_KEYRING_PASSWORD "/proc/$pid/environ" && bad "keyring: password in Orca's environment" || pass "keyring: password not in Orca's environment"

sleep 1; since=$(date +%s)
docker restart orca-smoke >/dev/null
wait_ready && pass "restart: Orca server ready" || bad "restart: Orca never became ready"
logs | grep >/dev/null 'GNOME Keyring unlocked' && pass "restart: existing keyring unlocked again" || { bad "restart: existing keyring did not unlock"; logs | grep -E '^== ' ; }
http_checks restart
docker rm -f orca-smoke >/dev/null

since=0
# Only the warning is checked: whether Orca then starts with a locked keyring is up to Orca.
docker run -d --name orca-smoke --memory 2g -v "$vol:/home/orca" -e ORCA_SETUP_PASSWORD=smoke-setup \
  -e ORCA_KEYRING_PASSWORD="not-$kpw" "$img" >/dev/null
for _ in $(seq 30); do logs | grep >/dev/null '== Orca ' && break; sleep 2; done
logs | grep >/dev/null 'login keyring is still locked' && pass "wrong-password: locked keyring reported" || bad "wrong-password: locked keyring not reported"
docker rm -f orca-smoke >/dev/null

since=0
run basic
http_checks basic
docker logs orca-smoke 2>&1 | grep >/dev/null 'ORCA_KEYRING_PASSWORD is not set' && pass "basic: fallback logged" || bad "basic: no fallback log line"
[ "$(store)" = --password-store=basic ] && pass "basic: Orca uses basic" || bad "basic: Orca uses '$(store)'"

exit $fail
