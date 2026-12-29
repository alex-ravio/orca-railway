#!/bin/bash
# test/smoke.sh IMAGE [PREVIOUS_IMAGE] -- boot the image the way Railway does and check what a
# deploy relies on. The scenarios don't share anything, so they run at the same time:
#  main     A fresh volume with ORCA_KEYRING_PASSWORD: health, web client, pairing, credential
#           store, pinned CLIs that can't be changed, sudo; then a restart; then a new container
#           on that volume with ORCA_REQUIRE_EXISTING_STATE=1, which must start; then the same
#           with a missing password, a wrong one, and a keyring without Orca's key, which must not.
#  fresh    ORCA_REQUIRE_EXISTING_STATE=1 without a volume, on an empty one, and mistyped: refused,
#           and the empty volume stays empty. Then no variables at all: Orca runs with basic.
#  upgrade  (with PREVIOUS_IMAGE) a volume made by PREVIOUS_IMAGE, opened by IMAGE.
# ORCA_VERSION, CLAUDE_CODE_VERSION, CODEX_VERSION and BUILD_ID, when set, are what IMAGE must hold.
# Every password and pairing here is a throwaway made up on the spot; no real credential is used.
set -uo pipefail
img=${1:?usage: test/smoke.sh IMAGE [PREVIOUS_IMAGE]}
prev=${2:-}
tag=orca-smoke-$$
out=$(mktemp -d)
cleanup() {
  docker ps -aq --filter "name=$tag" | xargs -r docker rm -f >/dev/null 2>&1
  docker volume ls -q --filter "name=$tag" | xargs -r docker volume rm -f >/dev/null 2>&1
  rm -rf "$out"
}
trap cleanup EXIT

pass() { echo "PASS $name: $*"; }
bad() { echo "FAIL $name: $*"; }
check() { local what=$1; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else bad "$what"; fi; }
refute() { local what=$1; shift; if "$@" >/dev/null 2>&1; then bad "$what"; else pass "$what"; fi; }
code() { curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port$1"; }
logs() { docker logs --since "$since" "$c" 2>&1; }
logged() { logs | grep -F >/dev/null -- "$1"; }
as_orca() { docker exec -u orca -e HOME=/home/orca "$c" "$@"; }
orca_pid() { docker exec "$c" pgrep -u orca -o -f 'orca-ide --no-sandbox'; }
# The environment of everything Orca runs. Read as orca, since root in a container may not read
# another user's process; and from all of them, since Chromium blanks its own.
orca_env() { as_orca bash -c 'for p in $(pgrep -u orca -f ^/opt/orca/); do cat "/proc/$p/environ"; done 2>/dev/null' | tr '\0' '\n' | sort -u; }
store() { docker exec "$c" pgrep -u orca -af 'orca-ide --no-sandbox' | grep -o -- '--password-store=[a-z-]*' | head -1; }
# A fingerprint of the key Orca seals sign-ins with (a throwaway one here), empty if unreadable.
key_print() {
  local k
  k=$(as_orca env "$(orca_env | grep -m1 ^DBUS_SESSION_BUS_ADDRESS=)" secret-tool lookup application orca)
  [ -z "$k" ] || sha256sum <<<"$k"
}
same_key() { # the fingerprint taken before
  local now; now=$(key_print)
  if [ -z "$1" ] || [ -z "$now" ]; then bad "Orca's key could not be read"
  elif [ "$now" = "$1" ]; then pass "same Orca key as before"; else bad "Orca's key changed"; fi
}

start() { # image, extra docker args... -- /home/orca is $vol, mounted empty like a Railway volume
  local image=$1; shift
  docker rm -f "$c" >/dev/null 2>&1
  since=0
  docker run -d --name "$c" -p "$port:8080" --memory 2g ${vol:+--mount "type=volume,src=$vol,dst=/home/orca,volume-nocopy"} \
    -e ORCA_SETUP_PASSWORD=smoke-setup -e ORCA_PAIRING_ADDRESS=http://127.0.0.1:8080 "$@" "$image" >/dev/null
}
ready() {
  for _ in $(seq 90); do
    logged 'Orca server ready' && { pass "Orca server ready"; return; }
    sleep 1
  done
  bad "Orca never became ready"; logs | tail -40
}
http_checks() {
  local got
  got=$(code /healthcheck); [ "$got" = 200 ] && pass "/healthcheck 200" || bad "/healthcheck $got"
  got=$(code /); [ "$got" = 200 ] && pass "/ 200" || bad "/ $got"
  got=$(code /railway-pair); [ "$got" = 401 ] && pass "/railway-pair asks for the setup password" || bad "/railway-pair $got"
}
refuses() { # expected log text, extra docker args... -- must exit non-zero, never healthy
  local want=$1 healthy=; shift
  start "$img" "$@"
  for _ in $(seq 60); do
    [ "$(code /healthcheck)" = 200 ] && healthy=1
    [ "$(docker inspect -f '{{.State.Running}}' "$c")" = true ] || break
    sleep 0.5
  done
  if [ "$(docker inspect -f '{{.State.Running}}' "$c")" = true ]; then bad "still running"
  elif [ "$(docker inspect -f '{{.State.ExitCode}}' "$c")" = 0 ]; then bad "exited 0"
  else pass "container exits with an error"; fi
  [ -z "$healthy" ] && pass "/healthcheck never passed" || bad "/healthcheck passed"
  logged "refusing to start" && logged "$want" && pass "log says why" || { bad "log does not say '$want'"; logs | tail; }
}
# A paired client, kept on the volume so a later container can reuse the same pairing.
client() { as_orca env ORCA_USER_DATA_PATH=/home/orca/projects/smoke-client orca-ide "$@"; }
pair() {
  local link
  link=$(curl -s -u "x:smoke-setup" "http://127.0.0.1:$port/railway-pair" | grep -oE 'orca://pair[^<"]*' | head -1 | sed 's/&#38;/\&/g; s/&amp;/\&/g')
  [ -n "$link" ] && pass "pairing page hands out a link" || { bad "no link on the pairing page"; return; }
  client environment add --name smoke --pairing-code "$link" >/dev/null 2>"$out/$name.pair" && pass "a device pairs with it" || { bad "pairing failed"; cat "$out/$name.pair"; }
  paired
}
paired() { client repo list --environment smoke --json >"$out/$name.paired" 2>&1 && pass "the paired device is let in" || { bad "the paired device is refused"; tail -5 "$out/$name.paired"; }; }

clis() { # when
  local cli want
  while read -r cli want; do
    as_orca bash -lc "$cli --version" </dev/null 2>/dev/null | grep -F >/dev/null -- "${want:-.}" && pass "$cli $want runs as orca $1" || bad "$cli is not ${want:-there} $1"
  done <<<"claude ${CLAUDE_CODE_VERSION:-}
codex ${CODEX_VERSION:-}
opencode"
}
agents() {
  [ -z "${ORCA_VERSION:-}" ] || check "Orca is $ORCA_VERSION" logged "== Orca $ORCA_VERSION "
  [ -z "${BUILD_ID:-}" ] || check "the boot log names build $BUILD_ID" logged "(build $BUILD_ID)"
  clis "at first"
  check "Claude Code knows claude-opus-5-6" as_orca bash -c 'grep -aqF claude-opus-5-6 "$(readlink -f "$(command -v claude)")"'
  check "Codex lists its models" as_orca bash -c 'codex debug models | jq -e ".models | length > 0"'
  check "nothing in /opt/npm belongs to anyone but root" as_orca bash -c '[ -z "$(find /opt/npm \( ! -user root -o -perm /022 \) ! -type l -print -quit)" ]'
  refute "an agent can't write to the CLI folder" as_orca touch /opt/npm/bin/x
  refute "npm can't replace a CLI" as_orca npm install -g @openai/codex@latest
  as_orca timeout 60 claude update </dev/null >/dev/null 2>&1   # judged by the versions below
  # Orca's own CLI updater reads DISABLE_AUTOUPDATER from here and stays off.
  check "updaters are off in Orca's environment" bash -c 'e=$1; grep -qx DISABLE_AUTOUPDATER=1 <<<"$e" && grep -qx OPENCODE_DISABLE_AUTOUPDATE=1 <<<"$e"' _ "$(orca_env)"
  check "what Orca starts may use sudo" docker exec "$c" grep -q 'NoNewPrivs:.*0' "/proc/$(orca_pid)/status"
  check "sudo works for orca" as_orca sudo -n true
  check "sudo apt-get installs a package" as_orca bash -c 'sudo apt-get update -qq && sudo apt-get install -y -qq --no-install-recommends sl && test -x /usr/games/sl'
  check "sudo npm installs a tool agents can run" as_orca bash -c 'sudo npm install -g --silent cowsay && cowsay ok'
  check "/tmp is writable, OpenCode's folder included" as_orca bash -c 'touch /tmp/x && { [ ! -e /tmp/opencode ] || [ -w /tmp/opencode ]; }'
  clis "after update attempts and sudo installs"
}

main() {
  name=keyring port=18081 c=$tag-main vol=$tag-main
  local kpw="smoke-$RANDOM-$RANDOM-keyring" key
  start "$img" -e ORCA_KEYRING_PASSWORD="$kpw"; ready; http_checks
  check "unlocked" logged 'GNOME Keyring unlocked'
  [ "$(store)" = --password-store=gnome-libsecret ] && pass "Orca uses gnome-libsecret" || bad "Orca uses '$(store)'"
  check "login keyring on the volume" docker exec "$c" test -s /home/orca/.local/share/keyrings/login.keyring
  refute "password not in the logs" logged "$kpw"
  check "Orca's environment is readable" grep -q ^DBUS_SESSION_BUS_ADDRESS= <<<"$(orca_env)"
  refute "passwords not in Orca's environment" grep -qE 'ORCA_KEYRING_PASSWORD|ORCA_SETUP_PASSWORD' <<<"$(orca_env)"
  pair
  name=agents; agents

  name=restart
  sleep 1; since=$(date +%s); docker restart "$c" >/dev/null; ready
  check "existing keyring unlocked again" logged 'GNOME Keyring unlocked'
  http_checks; paired; key=$(key_print)

  name=require-ok
  # A stale daemon socket and pid file, as a container that was replaced leaves them.
  docker exec -u orca "$c" sh -c 'mkdir -p ~/.config/orca/daemon; cd ~/.config/orca/daemon; echo 1 > daemon-v1.pid; echo > daemon-v1.sock' 2>/dev/null
  docker stop -t 10 "$c" >/dev/null
  start "$img" -e ORCA_KEYRING_PASSWORD="$kpw" -e ORCA_REQUIRE_EXISTING_STATE=1; ready
  check "existing state accepted" logged "== existing state: "
  http_checks; paired
  same_key "$key"
  refute "stale daemon files cleared" as_orca sh -c 'ls /home/orca/.config/orca/daemon/daemon-v1.*'
  docker stop -t 10 "$c" >/dev/null

  name=refuse-no-password; refuses 'ORCA_KEYRING_PASSWORD is not set' -e ORCA_REQUIRE_EXISTING_STATE=1
  name=refuse-wrong-password
  refuses 'did not unlock' -e ORCA_REQUIRE_EXISTING_STATE=1 -e ORCA_KEYRING_PASSWORD="not-$kpw"
  # Without the variable a wrong password still only warns; whether Orca then starts is up to Orca.
  name=wrong-password
  start "$img" -e ORCA_KEYRING_PASSWORD="not-$kpw"
  for _ in $(seq 60); do logged '== Orca ' && break; sleep 1; done
  check "locked keyring reported" logged 'login keyring is still locked'
  docker rm -f "$c" >/dev/null
  # A keyring that opens but was never Orca's.
  name=refuse-no-key
  docker run --rm -u orca -e HOME=/home/orca -e XDG_RUNTIME_DIR=/tmp --entrypoint bash \
    --mount "type=volume,src=$vol,dst=/home/orca" "$img" -c "rm ~/.local/share/keyrings/login.keyring
      dbus-run-session -- sh -c 'printf %s \"$kpw\" | gnome-keyring-daemon --unlock --components=secrets; sleep 2'" >/dev/null 2>&1
  refuses 'no readable key for Orca' -e ORCA_REQUIRE_EXISTING_STATE=1 -e ORCA_KEYRING_PASSWORD="$kpw"
  name=refuse-no-keyring
  docker run --rm --entrypoint rm --mount "type=volume,src=$vol,dst=/home/orca" "$img" /home/orca/.local/share/keyrings/login.keyring
  refuses 'no login keyring' -e ORCA_REQUIRE_EXISTING_STATE=1 -e ORCA_KEYRING_PASSWORD="$kpw"
}

fresh() {
  port=18082 c=$tag-fresh
  name=refuse-no-volume vol=
  refuses 'no volume is mounted' -e ORCA_REQUIRE_EXISTING_STATE=1 -e ORCA_KEYRING_PASSWORD=x
  vol=$tag-fresh
  name=refuse-empty; refuses 'holds no Orca data' -e ORCA_REQUIRE_EXISTING_STATE=1 -e ORCA_KEYRING_PASSWORD=x
  [ -z "$(docker run --rm --entrypoint find --mount "type=volume,src=$vol,dst=/v,volume-nocopy" "$img" /v -mindepth 1)" ] \
    && pass "the empty volume was left empty" || bad "the empty volume was written to"
  name=refuse-typo; refuses 'must be 1' -e ORCA_REQUIRE_EXISTING_STATE=yes
  name=basic
  start "$img"; ready; http_checks
  check "fallback logged" logged 'ORCA_KEYRING_PASSWORD is not set'
  [ "$(store)" = --password-store=basic ] && pass "Orca uses basic" || bad "Orca uses '$(store)'"
}

upgrade() {
  port=18083 c=$tag-upgrade vol=$tag-upgrade
  local kpw="smoke-$RANDOM-$RANDOM-upgrade" key
  name=previous
  start "$prev" -e ORCA_KEYRING_PASSWORD="$kpw"; ready; pair; key=$(key_print)
  docker stop -t 10 "$c" >/dev/null
  name=upgrade
  start "$img" -e ORCA_KEYRING_PASSWORD="$kpw" -e ORCA_REQUIRE_EXISTING_STATE=1; ready
  [ -z "${ORCA_VERSION:-}" ] || check "Orca is now $ORCA_VERSION" logged "== Orca $ORCA_VERSION "
  check "existing state accepted" logged "== existing state: "
  http_checks; paired
  same_key "$key"
}

if [ -n "$prev" ]; then scenarios="upgrade"; else scenarios="main fresh"; fi
for s in $scenarios; do "$s" >"$out/$s.log" 2>&1 & done
wait
for s in $scenarios; do echo "--- $s"; cat "$out/$s.log"; done
total=$(cat "$out"/*.log | grep -c '^PASS'); failed=$(cat "$out"/*.log | grep -c '^FAIL')
echo "=== $total passed, $failed failed"
[ "$failed" = 0 ] && [ "$total" -gt 0 ]
