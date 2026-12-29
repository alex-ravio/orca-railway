#!/bin/bash
set -e
: "${ORCA_SETUP_PASSWORD:?ORCA_SETUP_PASSWORD is required - it gates the pairing page}"
H=/home/orca   # the Railway volume

# ORCA_REQUIRE_EXISTING_STATE=1 is for a server that already has data: start only on that data,
# never on an empty or half-readable volume. Any failed check ends the container before nginx
# starts, so /healthcheck never passes and Railway keeps the deploy as failed. Unset (a new
# install, CI), an empty volume is set up from scratch.
refuse() { echo "== refusing to start (ORCA_REQUIRE_EXISTING_STATE=1): $*"; exit 1; }
case "${ORCA_REQUIRE_EXISTING_STATE:-0}" in
  0) require= ;;
  1) require=1 ;;
  *) echo "== refusing to start: ORCA_REQUIRE_EXISTING_STATE must be 1, or 0 or unset"; exit 1 ;;
esac
if [ -n "$require" ]; then
  # Checked before anything is written, so a wrong or empty volume is left as it was found.
  mountpoint -q "$H" || refuse "no volume is mounted at $H"
  found=
  for db in "$H"/.config/orca/profiles/*/profile-state.db; do
    [ "$(head -c 15 "$db" 2>/dev/null)" = "SQLite format 3" ] && found=1
  done
  [ -n "$found" ] || refuse "the volume at $H holds no Orca data (.config/orca/profiles/*/profile-state.db)"
  [ -n "${ORCA_KEYRING_PASSWORD:-}" ] || refuse "ORCA_KEYRING_PASSWORD is not set, so sealed sign-ins could not be read"
  [ -s "$H/.local/share/keyrings/login.keyring" ] || refuse "the volume holds no login keyring (.local/share/keyrings/login.keyring)"
fi

# Orca idles at ~500 MB on Railway, so on the Free plan (0.5 GB) it's OOM-killed
# before anyone pairs, and Railway counts each kill as a failed deploy. On a
# service under ~1 GB serve a page saying what's needed instead of starting Orca.
mem=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || echo max)
if [ "$mem" != max ] && [ "$mem" -lt $((900 * 1024 * 1024)) ] 2>/dev/null; then
  # The page below answers /healthcheck, which would pass a deploy that isn't running Orca.
  [ -z "$require" ] || refuse "the memory limit is $((mem / 1024 / 1024)) MB and Orca needs 1 GB"
  mkdir -p /run/gate
  cat > /run/gate/index.html <<HTML
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Orca needs more memory</title><style>body{font:16px/1.5 system-ui,sans-serif;max-width:40rem;margin:3rem auto;padding:0 1rem}</style></head>
<body><h1>Orca needs at least 1 GB of memory</h1>
<p>This service is limited to $((mem / 1024 / 1024)) MB, which is Railway's Free plan. Orca alone uses about 500 MB idle, so it hasn't been started.</p>
<p>The Trial plan (1 GB) starts it, and Hobby gives the agents room to work. Upgrade, then redeploy this service.</p></body></html>
HTML
  cat > /etc/nginx/conf.d/orca.conf <<CFG
server {
  listen ${PORT} default_server;
  listen [::]:${PORT} default_server;
  root /run/gate;
  location = /healthcheck { return 200 "ok"; }
  location / { try_files /index.html =404; }
}
CFG
  echo "== memory limit $((mem / 1024 / 1024)) MB is under the 1 GB Orca needs; serving instructions on :${PORT} instead"
  exec nginx -g 'daemon off;'
fi

# The volume is empty (bar lost+found) and root-owned on first boot.
S=$H/.config/orca-railway   # pairing offers for the /railway-pair page (credentials: 0700)
[ -f "$H/.bashrc" ] || cp -a --update=none /etc/skel/. "$H/"
mkdir -p "$H/projects" "$S"
[ "$(stat -c %u "$H")" = 1000 ] && [ "$(stat -c %u "$H/projects")" = 1000 ] || chown -R orca:orca "$H"
chown orca:orca "$S" && chmod 700 "$S"

as_orca() { setpriv --reuid=1000 --regid=1000 --init-groups env HOME="$H" USER=orca LOGNAME=orca SHELL=/bin/bash "$@"; }

# Credential storage. With ORCA_KEYRING_PASSWORD set, Orca seals credentials (bot tool
# sign-ins among them) through GNOME Keyring: a user D-Bus session, and the login keyring in
# $H/.local/share/keyrings on the volume, unlocked (or created, on a fresh volume) with that
# password. The same password must be set on every boot, or the sealed sign-ins can't be read.
# Without it Orca stores them unencrypted (basic). The password reaches the daemon on stdin
# only, and is unset before anything else starts.
if [ -n "${ORCA_KEYRING_PASSWORD:-}" ]; then
  export XDG_RUNTIME_DIR=/run/orca-keyring
  # A restart in the same container leaves the last boot's keyring sockets here: start clean.
  rm -rf "$XDG_RUNTIME_DIR" && install -d -o orca -g orca -m 700 "$XDG_RUNTIME_DIR"
  DBUS_SESSION_BUS_ADDRESS=$(as_orca dbus-daemon --session --fork --print-address)
  export DBUS_SESSION_BUS_ADDRESS
  printf '%s' "$ORCA_KEYRING_PASSWORD" \
    | as_orca env -u ORCA_KEYRING_PASSWORD gnome-keyring-daemon --unlock --components=secrets >/dev/null
  unset ORCA_KEYRING_PASSWORD
  # Read only the login collection's Locked flag: a wrong password leaves it locked.
  if as_orca dbus-send --session --print-reply --dest=org.freedesktop.secrets \
      /org/freedesktop/secrets/collection/login org.freedesktop.DBus.Properties.Get \
      string:org.freedesktop.Secret.Collection string:Locked 2>/dev/null | grep -q 'boolean false'; then
    echo "== keyring: GNOME Keyring unlocked; Orca uses --password-store=gnome-libsecret"
  else
    [ -z "$require" ] || refuse "the login keyring did not unlock (wrong ORCA_KEYRING_PASSWORD?)"
    echo "== keyring: WARNING the login keyring is still locked (wrong ORCA_KEYRING_PASSWORD?); sealed sign-ins will not open"
  fi
  # Unlocked is not enough: without Orca's own key in it, Orca would make a new key and every
  # existing sign-in would stay sealed under the old one. Only the key's length is looked at.
  if [ -n "$require" ]; then
    [ "$(as_orca timeout 20 secret-tool lookup application orca 2>/dev/null | wc -c)" -gt 0 ] \
      || refuse "the keyring unlocked but holds no readable key for Orca"
    echo "== existing state: volume, Orca data, keyring and Orca's key all present"
  fi
  PASSWORD_STORE=gnome-libsecret
else
  echo "== keyring: ORCA_KEYRING_PASSWORD is not set; Orca uses --password-store=basic and stores credentials unencrypted"
  PASSWORD_STORE=basic
fi

# Codex 0.168+ copies itself (~420 MB) into ~/.codex/packages on first start, which takes
# about 1 GB of memory and gets it killed on a 0.5 GB service. Off unless the config says otherwise.
as_orca codex-no-daemon "$H/.codex/config.toml" || echo "codex: could not write daemon_auto_start"

# Optional keys, applied once so a login done in Orca is never overwritten.
if [ -n "${OPENAI_API_KEY:-}" ] && [ ! -f "$H/.codex/auth.json" ]; then
  printenv OPENAI_API_KEY | as_orca codex login --with-api-key >/dev/null 2>&1 || echo "codex: API-key login failed"
fi
[ -n "${GH_TOKEN:-}" ] && { as_orca gh auth setup-git >/dev/null 2>&1 || true; }
# Orca will not create a worktree without a commit identity; set a placeholder once.
as_orca git config --global user.name >/dev/null || as_orca git config --global user.name "Orca on Railway"
as_orca git config --global user.email >/dev/null || as_orca git config --global user.email "orca@railway.invalid"

# nginx on $PORT. /railway-pair (password page) hands out pairing links; everything else
# is Orca: the web client's static files and the WebSocket, which needs a paired device token.
cat > /etc/nginx/conf.d/orca.conf <<CFG
server {
  listen ${PORT} default_server;
  listen [::]:${PORT} default_server;
  client_max_body_size 200m;
  location = /healthcheck { proxy_pass http://127.0.0.1:6768/web-index.html; }
  location = /railway-pair { proxy_pass http://127.0.0.1:6769; proxy_set_header Host \$http_host; }
  location / {
    proxy_pass http://127.0.0.1:6768;
    proxy_http_version 1.1;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$http_connection;
    proxy_set_header Host \$http_host;
    proxy_buffering off;
    proxy_read_timeout 1d;
    proxy_send_timeout 1d;
  }
}
CFG
nginx

as_orca env ORCA_RAILWAY_STATE="$S" node /opt/railway-pair.mjs &
unset ORCA_SETUP_PASSWORD

# Railway counts the kernel cache of files this container touched as its memory and
# never frees it without pressure (one npm install = hundreds of MB). Drop it every 15 min.
( while sleep 900; do nice -n 19 drop-file-cache "$H" /tmp || true; done ) &

ADDR="${ORCA_PAIRING_ADDRESS:-https://${RAILWAY_PUBLIC_DOMAIN:-localhost}}"
echo "== Orca ${ORCA_VERSION} (build ${ORCA_IMAGE_BUILD:-local}) on :${PORT}. Pair a device at ${ADDR}/railway-pair"
cd "$H/projects"
# Orca's data-root lock names the container that wrote it. After a redeploy that container
# is gone, and Orca 1.4.254+ refuses to start on a lock "from another machine" (it can't
# check a remote pid). A Railway volume attaches to one container, so the lock is stale here.
# Once per boot only: on a restart inside this container Orca checks the pid itself.
rm -f "$H/.config/orca/orcad.lock"
# Same for the terminal daemon's pid files and sockets. After an update that changes the daemon's
# version, Orca takes the old ones for a second daemon it can't reach, and every terminal opened
# before the redeploy says "couldn't safely reconnect". Their scrollback is in terminal-history.
rm -f "$H/.config/orca/daemon"/*.pid "$H/.config/orca/daemon"/*.sock
# Orca prints its pairing offer (a credential) as one JSON line at startup: keep it out of
# the logs and hand it to the pairing page. The page restarts Orca through this loop.
while :; do
  args=(--password-store="$PASSWORD_STORE" --serve --serve-json --serve-port 6768 --serve-pairing-address "$ADDR")
  mode=$(cat "$S/next" 2>/dev/null || true); rm -f "$S/next"
  [ "$mode" = reset ] && rm -f "$H/.config/orca/orca-devices.json" "$S"/*.json
  [ "$mode" = mobile ] && args+=(--serve-mobile-pairing)
  # Chromium's profile lock names the old container's hostname; nothing else runs Orca here.
  rm -f "$H/.config/orca"/Singleton*
  # Orca's terminal daemon outlives the main process (so agents survive restarts) and
  # inherits stdout, so wait on Orca itself, never on the pipe reaching EOF.
  # ponytail: each restart leaves the old filter attached to the daemon (~2 MB bash).
  as_orca /opt/orca/orca-ide --no-sandbox "${args[@]}" > >(while IFS= read -r line; do
    case $line in
      '{"type":"orca_server_ready"'*)
        scope=$(printf '%s' "$line" | jq -r '.pairing.scope // "runtime"')
        printf '%s\n' "$line" | as_orca tee "$S/$scope.json.tmp" >/dev/null && mv "$S/$scope.json.tmp" "$S/$scope.json"
        echo "Orca server ready ($(printf '%s' "$line" | jq -r '.advertisedEndpoint')). Pairing links: ${ADDR}/railway-pair" ;;
      *) printf '%s\n' "$line" ;;
    esac
  done) 2>&1 &
  wait $!
  echo "orca exited; restarting"
  sleep 2
done
