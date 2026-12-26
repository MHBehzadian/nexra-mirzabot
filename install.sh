#!/bin/bash
# =============================================================================
# Nexra bot (nexrabot, the Go rewrite of the Mirza bot) — install / migrate
#
#   New bot (same variables as the old PHP installer; EXTRA_ADMINS adds more
#   admins, e.g. the seller, whose panel account then gets the bot):
#     N=$(bash install.sh free-number) TOKEN='123:abc' DOMAIN='bot7.example.com' ADMIN='123456789' \
#     NEXRA_SECRET='secret' CERT_EMAIL='you@example.com' EXTRA_ADMINS='987654321' bash install.sh
#   NEXRA_PANEL_OWNER='reseller' gives the bot to that Nexra Panel admin by
#   username instead of finding the owner by Telegram id, and makes them an
#   admin of the bot (their Telegram id is read from the panel).
#
#   A domain bot needs only TOKEN, ADMIN and DOMAIN too: NEXRA_SECRET is random
#   when not given, CERT_EMAIL is optional, nginx/certbot/MariaDB are installed.
#
#   New bot with NO domain (runs on this server's IP and polls Telegram, so
#   no DNS, nginx or certbot; MariaDB is installed if it is missing):
#     N=$(bash install.sh free-number) TOKEN='123:abc' ADMIN='123456789' bash install.sh
#
#   Move a running PHP bot to Go (same database, same webhook, no downtime):
#     N=7 bash install.sh migrate          # PHP_DIR=/var/www/html/botmirzapanel7 by default
#
#   Undo a migration (back to PHP exactly as it was):
#     N=7 bash install.sh rollback
#
#   Update every Go bot on this server to the latest release:
#     bash install.sh update
#
#   Show the keys Nexra Panel needs:
#     N=7 bash install.sh keys
#
#   Everything on one server, nothing to type: update the Nexra Panel that
#   runs here (found by itself, credentials read from it), then move every
#   PHP bot to Go and connect each to the panel under its owner:
#     bash /root/nexrabot-install.sh all
#
#   Move a bot (users, services, settings) onto another Telegram bot:
#     bash install.sh change-token <bot username> <new token>
#
#   Copy the shop of one bot (settings, servers, products, prices, card,
#   texts, buttons) into a second bot of the same seller; customers, wallets
#   and services are not copied:
#     bash install.sh copy-settings <from bot> <to bot>
#
#   See every bot on this server, its state and whether it is in Nexra Panel:
#     bash install.sh status
#
#   Move EVERY PHP bot on this server (any folder under /var/www) to Go,
#   one by one, and connect each to Nexra Panel under its owner:
#     curl -sLo /root/nexrabot-install.sh <raw url of this file>
#     NEXRA_PANEL_URL=https://panel.example.com/dashboard NEXRA_PANEL_USER=admin \
#     NEXRA_PANEL_PASS='...' bash /root/nexrabot-install.sh migrate-all
#   A bot that fails is put back on PHP by itself and the others carry on.
#   Without the NEXRA_PANEL_* variables the Nexra Panel on this server is
#   used; with none, the bots are migrated but not connected (on the panel's
#   server, "bash install.sh panel-link" prints the command for this one).
#
#   Update only the Nexra Panel running here (data backed up first, the old
#   version comes back by itself if the new one doesn't start):
#     bash install.sh panel-update
#
# Optional: NEXRABOT_BIN=/path/to/nexrabot uses a local binary instead of
# downloading the latest release; RELEASE=v6.0.12 pins a release.
# =============================================================================
set -Eeuo pipefail

REPO="${REPO:-MHBehzadian/nexra-mirzabot}"
RELEASE="${RELEASE:-latest}"
RAW_URL="https://raw.githubusercontent.com/$REPO/main/install.sh"
BIN=/usr/local/bin/nexrabot
ETC=/etc/nexrabot
BACKUPS=/root/nexrabot-backups
UNIT=/etc/systemd/system/nexrabot@.service

say()  { printf '\033[1;34m>>>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31mxxx\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root"

port_for() { echo $((18000 + $1)); }

# ----------------------------------------------------------------- binary

# A private repository needs a GitHub token (read-only "Contents" access to
# this repo is enough): GITHUB_TOKEN=…, or saved once in /root/.nexrabot-github-token.
gh_token() {
    if [ -n "${GITHUB_TOKEN:-}" ]; then echo "$GITHUB_TOKEN"; return; fi
    [ -s /root/.nexrabot-github-token ] && tr -d ' \n\r' < /root/.nexrabot-github-token
}

# gh_asset TAG NAME OUT — a release file through the API (works for a
# private repo with a token); TAG "latest" is the newest stable release
gh_asset() {
    local tok rel url
    tok=$(gh_token)
    [ -n "$tok" ] || return 1
    if [ "$1" = latest ]; then rel="releases/latest"; else rel="releases/tags/$1"; fi
    url=$(curl -fsSL -H "Authorization: Bearer $tok" "https://api.github.com/repos/$REPO/$rel" |
        NAME="$2" python3 -c 'import json,os,sys
d=json.load(sys.stdin)
print(next((a["url"] for a in d.get("assets",[]) if a["name"]==os.environ["NAME"]),""))' 2>/dev/null) || return 1
    [ -n "$url" ] || return 1
    curl -fsSL -H "Authorization: Bearer $tok" -H "Accept: application/octet-stream" "$url" -o "$3"
}

install_binary() {
    if [ -n "${NEXRABOT_BIN:-}" ]; then
        install -m 0755 "$NEXRABOT_BIN" "$BIN.new"
    else
        local arch
        case "$(uname -m)" in
            x86_64|amd64) arch=amd64 ;;
            aarch64|arm64) arch=arm64 ;;
            *) die "unsupported CPU $(uname -m)" ;;
        esac
        local base="https://github.com/$REPO/releases/latest/download"
        [ "$RELEASE" != latest ] && base="https://github.com/$REPO/releases/download/$RELEASE"
        if [ -n "$(gh_token)" ]; then
            # private repository: through the API with the token
            say "downloading nexrabot ($arch), release $RELEASE, with the GitHub token"
            gh_asset "$RELEASE" "nexrabot-linux-$arch" "$BIN.new" ||
                die "download failed: is the token valid and allowed to read $REPO?"
            if gh_asset "$RELEASE" SHA256SUMS /tmp/nexrabot.sums; then
                local want got
                want=$(grep " nexrabot-linux-$arch\$" /tmp/nexrabot.sums | awk '{print $1}')
                got=$(sha256sum "$BIN.new" | awk '{print $1}')
                rm -f /tmp/nexrabot.sums
                [ -n "$want" ] && [ "$want" != "$got" ] && { rm -f "$BIN.new"; die "checksum mismatch"; }
            fi
            chmod 0755 "$BIN.new"
        else
        say "downloading nexrabot ($arch) from $base"
        if ! curl -fsSL "$base/nexrabot-linux-$arch" -o "$BIN.new"; then
            # no stable release yet: take the newest one (pre-releases too)
            local tag
            tag=$(curl -fsSL "https://api.github.com/repos/$REPO/releases?per_page=1" | grep -m1 '"tag_name"' | cut -d'"' -f4 || true)
            [ "$RELEASE" = latest ] && [ -n "$tag" ] || die "download failed (is there a release on github.com/$REPO?)"
            base="https://github.com/$REPO/releases/download/$tag"
            say "no stable release; using $tag"
            curl -fsSL "$base/nexrabot-linux-$arch" -o "$BIN.new" || die "download failed"
        fi
        if curl -fsSL "$base/SHA256SUMS" -o /tmp/nexrabot.sums 2>/dev/null; then
            local want got
            want=$(grep " nexrabot-linux-$arch\$" /tmp/nexrabot.sums | awk '{print $1}')
            got=$(sha256sum "$BIN.new" | awk '{print $1}')
            [ -n "$want" ] && [ "$want" != "$got" ] && { rm -f "$BIN.new"; die "checksum mismatch"; }
            rm -f /tmp/nexrabot.sums
        fi
        chmod 0755 "$BIN.new"
        fi
    fi
    "$BIN.new" version >/dev/null || { rm -f "$BIN.new"; die "the downloaded binary does not run"; }
    mv -f "$BIN.new" "$BIN"
    say "nexrabot $("$BIN" version) installed at $BIN"
}

install_unit() {
    id nexrabot >/dev/null 2>&1 || useradd --system --home-dir /var/lib/nexrabot --shell /usr/sbin/nologin nexrabot
    mkdir -p "$ETC" "$BACKUPS" /var/lib/nexrabot
    chown nexrabot:nexrabot /var/lib/nexrabot
    chmod 700 "$BACKUPS"
    cat > "$UNIT" <<'EOF'
[Unit]
Description=Nexra Telegram bot %i
After=network-online.target mysql.service mariadb.service
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/nexrabot serve -c /etc/nexrabot/bot%i.env
User=nexrabot
Group=nexrabot
StateDirectory=nexrabot
Restart=always
RestartSec=2
TimeoutStopSec=30
LimitNOFILE=65536
NoNewPrivileges=yes
ProtectSystem=full
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
}

secure_config() {
    chown root:nexrabot "$1"
    chmod 0640 "$1"
}

# get_cert DOMAIN EMAIL-ARGS… — certbot, waiting (up to 5 minutes) while
# another certbot (the renewal timer) holds its lock
get_cert() {
    local d=$1 i out
    shift
    for i in $(seq 1 30); do
        out=$(certbot --nginx -d "$d" --agree-tos --redirect --no-eff-email --non-interactive "$@" 2>&1) && { echo "$out" | tail -3; return 0; }
        if echo "$out" | grep -q "Another instance of Certbot"; then
            [ "$i" = 1 ] && say "another certbot is running (certificate renewal); waiting for it"
            sleep 10
            continue
        fi
        echo "$out" | tail -8
        return 1
    done
    echo "$out" | tail -3
    return 1
}

wait_healthy() { # url, seconds — passes only when the Go bot itself answers
    local i
    for i in $(seq 1 "$2"); do
        curl -fsS -m 3 "$1" 2>/dev/null | grep -q '^ok nexrabot' && return 0
        sleep 1
    done
    return 1
}

proxy_snippet() { # N
    cat > "/etc/nginx/snippets/nexrabot$1.conf" <<EOF
# nexrabot $1 (written by install.sh)
location / {
    proxy_pass http://127.0.0.1:$(port_for "$1");
    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_read_timeout 120s;
    client_max_body_size 20m;
}
EOF
}

print_keys() { # N
    echo
    "$BIN" keys -c "$ETC/bot$1.env"
    echo
    echo "Nexra Panel → Bot → افزودن ربات: address $(bot_url "$1"), and the two keys above."
}

# ----------------------------------------------------------------- Nexra Panel

PANEL_REPO="${PANEL_REPO:-https://github.com/MHBehzadian/nexra-panel}"
PANEL_BRANCH="${PANEL_BRANCH:-main}"
PANEL_SRC="${PANEL_SRC:-/opt/nexra-panel-src}"

# find_panel: the Nexra Panel container on this server, if there is one
find_panel() {
    command -v docker >/dev/null 2>&1 || return 1
    PANEL_C=$(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null |
        awk '$1 ~ /^(nexra-panel|whale-panel|walpanel)$/ || $2 ~ /(nexra-panel|whale-panel)/ {print $1; exit}')
    [ -n "$PANEL_C" ] || return 1
    local label='{{ index .Config.Labels "%s" }}'
    PANEL_DIR=$(docker inspect -f "$(printf "$label" com.docker.compose.project.working_dir)" "$PANEL_C")
    PANEL_FILES=$(docker inspect -f "$(printf "$label" com.docker.compose.project.config_files)" "$PANEL_C")
    PANEL_SERVICE=$(docker inspect -f "$(printf "$label" com.docker.compose.service)" "$PANEL_C")
    PANEL_IMAGE=$(docker inspect -f '{{.Config.Image}}' "$PANEL_C")
    PANEL_DATA=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/app/data"}}{{.Source}}{{end}}{{end}}' "$PANEL_C")
}

panel_var() { # NAME [default] — from the panel container's environment (its .env)
    local v
    v=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$PANEL_C" | sed -n "s/^$1=//p" | head -1)
    v="${v%\"}"; v="${v#\"}"; v="${v%\'}"; v="${v#\'}"
    echo "${v:-${2:-}}"
}

# panel_env: fill NEXRA_PANEL_* from the local panel unless they were given
panel_env() {
    [ -n "${NEXRA_PANEL_URL:-}" ] && return 0
    find_panel || return 0
    local scheme=http
    [ -n "$(panel_var SSL_CERTFILE)" ] && { scheme=https; export NEXRA_PANEL_INSECURE=1; }
    export NEXRA_PANEL_URL="$scheme://127.0.0.1:$(panel_var PORT 8000)/$(panel_var URLPATH dashboard)"
    export NEXRA_PANEL_USER="$(panel_var ADMIN_USERNAME)"
    export NEXRA_PANEL_PASS="$(panel_var ADMIN_PASSWORD)"
    say "using the Nexra Panel on this server ($PANEL_C, $NEXRA_PANEL_URL)"
}

panel_up() { # wait for the panel's login page
    local i
    for i in $(seq 1 "${PANEL_WAIT:-60}"); do
        curl -fsk -o /dev/null -m 3 "$1/login" && return 0
        [ $((i % 10)) = 0 ] && echo "    … still starting ($((i * 3))s)"
        sleep 2
    done
    return 1
}

cmd_panel_update() {
    if ! find_panel; then
        warn "no Nexra Panel container runs on this server; update it on its own server with: bash install.sh panel-update"
        return 0
    fi
    [ -n "$PANEL_DIR" ] && [ -n "$PANEL_SERVICE" ] || die "$PANEL_C was not started with docker compose; update it by hand"
    local ts old url
    ts=$(date +%Y%m%d_%H%M%S)
    old="nexra-panel-previous:$ts" # kept so a failed update can go back
    mkdir -p "$BACKUPS"; chmod 700 "$BACKUPS"
    if [ -n "$PANEL_DATA" ] && [ -d "$PANEL_DATA" ]; then
        tar -czf "$BACKUPS/panel-data-$ts.tar.gz" -C "$PANEL_DATA" .
        say "panel data backed up to $BACKUPS/panel-data-$ts.tar.gz"
    fi
    say "getting Nexra Panel ($PANEL_BRANCH)"
    if [ -d "$PANEL_SRC/.git" ]; then
        git -C "$PANEL_SRC" fetch -q --depth 1 origin "$PANEL_BRANCH" && git -C "$PANEL_SRC" checkout -q -f FETCH_HEAD
    else
        rm -rf "$PANEL_SRC"
        git clone -q --depth 1 -b "$PANEL_BRANCH" "$PANEL_REPO" "$PANEL_SRC"
    fi
    # the database must be at a migration the new code knows, or the new
    # panel cannot start (it would be older than the one running here)
    local rev=""
    if [ -n "$PANEL_DATA" ] && [ -f "$PANEL_DATA/walpanel.db" ]; then
        rev=$(python3 -c 'import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute("SELECT version_num FROM alembic_version").fetchone()[0])' \
            "$PANEL_DATA/walpanel.db" 2>/dev/null) || rev=""
    fi
    if [ -n "$rev" ] && ! grep -rqs "$rev" "$PANEL_SRC/backend/alembic/versions"; then
        die "the panel running here is newer than $PANEL_BRANCH (its database is at migration $rev, which $PANEL_BRANCH does not have); nothing was changed. Merge that version into $PANEL_BRANCH first, or set PANEL_BRANCH= to the branch it came from."
    fi
    say "building the panel image $PANEL_IMAGE (a few minutes)"
    docker tag "$(docker inspect -f '{{.Image}}' "$PANEL_C")" "$old" 2>/dev/null ||
        docker tag "$PANEL_IMAGE" "$old"
    if ! docker build -q -t "$PANEL_IMAGE" "$PANEL_SRC" >/dev/null; then
        docker rmi "$old" >/dev/null 2>&1 || true
        die "building the new panel failed; the panel was not touched"
    fi
    # keep a clone of the panel in its own folder on the same version, so a
    # later "docker compose up --build" there doesn't bring the old one back
    if [ -d "$PANEL_DIR/.git" ]; then
        git -C "$PANEL_DIR" fetch -q origin "$PANEL_BRANCH" 2>/dev/null &&
            git -C "$PANEL_DIR" checkout -q "$PANEL_BRANCH" 2>/dev/null &&
            git -C "$PANEL_DIR" merge -q --ff-only FETCH_HEAD 2>/dev/null ||
            warn "$PANEL_DIR has local changes; left it on its current version"
    fi
    say "restarting the panel"
    local files=() f
    IFS=, read -ra f <<< "$PANEL_FILES"
    for x in "${f[@]}"; do files+=(-f "$x"); done
    # from here on the old panel is gone: going back is automatic on a
    # failed start and on Ctrl+C, so the panel is never left down
    panel_back() {
        trap - INT TERM
        local log="$BACKUPS/panel-failed-$ts.log"
        docker logs --tail 200 "$PANEL_C" > "$log" 2>&1 || true
        warn "$1 — going back to the previous panel (the new one's log: $log)"
        tail -n 20 "$log" | sed 's/^/    | /'
        docker tag "$old" "$PANEL_IMAGE"
        (cd "$PANEL_DIR" && docker compose "${files[@]}" up -d --no-build --force-recreate "$PANEL_SERVICE")
        if panel_up "$url"; then
            die "panel update failed; the previous panel runs again. Send $log to support."
        fi
        die "panel update failed and the previous panel is not answering yet either; check: docker logs $PANEL_C"
    }
    url="http://127.0.0.1:$(panel_var PORT 8000)/$(panel_var URLPATH dashboard)"
    [ -n "$(panel_var SSL_CERTFILE)" ] && url="https${url#http}"
    trap 'panel_back "interrupted"' INT TERM
    (cd "$PANEL_DIR" && docker compose "${files[@]}" up -d --no-build --force-recreate "$PANEL_SERVICE")
    find_panel || true # still the same container name if it already stopped
    say "waiting for the new panel to answer at $url (up to 3 minutes; please don't stop it)"
    if ! panel_up "$url"; then
        panel_back "the new panel did not come up"
    fi
    trap - INT TERM
    # only the newest previous image is kept, so updates don't fill the disk
    docker images --format '{{.Repository}}:{{.Tag}}' | grep '^nexra-panel-previous:' | grep -vxF "$old" |
        xargs -r docker rmi >/dev/null 2>&1 || true
    # and only the last 3 panel data backups
    ls -1t "$BACKUPS"/panel-data-*.tar.gz 2>/dev/null | tail -n +4 | xargs -r rm -f
    say "Nexra Panel updated (previous image kept as $old)"
}

php_bots() { # numbers of the PHP bots on this server
    local dir n
    for dir in /var/www/html/botmirzapanel*/; do
        n=${dir%/}; n=${n##*botmirzapanel}
        case "$n" in ''|*[!0-9]*) continue ;; esac
        [ -f "$dir/config.php" ] && echo "$n"
    done
}

# panel_link: the command that connects bots on ANOTHER server to the panel
# running here, with its address and superadmin login filled in
cmd_panel_link() {
    find_panel || die "no Nexra Panel container runs on this server"
    local host port path cert
    port=$(panel_var PORT 8000); path=$(panel_var URLPATH dashboard); cert=$(panel_var SSL_CERTFILE)
    if [ -n "$cert" ]; then
        host=$(docker exec "$PANEL_C" cat "$cert" 2>/dev/null | openssl x509 -noout -ext subjectAltName 2>/dev/null |
            grep -o 'DNS:[^,]*' | head -1 | cut -d: -f2 | tr -d ' ')
        host="https://${host:-$(hostname -f)}"
    else
        host="http://$(ip -4 route get 1.1.1.1 2>/dev/null | grep -o 'src [0-9.]*' | cut -d' ' -f2)"
    fi
    echo
    echo "On the server with the bots, run:"
    echo
    echo "curl -sLo /root/nexrabot-install.sh $RAW_URL"
    printf "NEXRA_PANEL_URL=%q NEXRA_PANEL_USER=%q NEXRA_PANEL_PASS=%q bash /root/nexrabot-install.sh migrate-all\n" \
        "$host:$port/$path" "$(panel_var ADMIN_USERNAME)" "$(panel_var ADMIN_PASSWORD)"
    echo
}

cmd_all() {
    cmd_panel_update
    if [ -z "$(php_bots)" ] && ! ls "$ETC"/bot*.env >/dev/null 2>&1; then
        say "no MirzaBot on this server"
        find_panel && cmd_panel_link
        return 0
    fi
    cmd_migrate_all
}

register_with_panel() { # N — NEXRA_PANEL_* given, or a Nexra Panel on this server
    [ "${NEXRABOT_DEFER_REGISTER:-}" = 1 ] && return 0 # migrate-all connects them all at the end
    panel_env
    shared_ids_env
    if [ -z "${NEXRA_PANEL_URL:-}" ] || [ -z "${NEXRA_PANEL_USER:-}" ] || [ -z "${NEXRA_PANEL_PASS:-}" ]; then
        warn "bot $1 is not connected to Nexra Panel (no panel on this server); see: bash install.sh panel-link on the panel's server"
        return 0
    fi
    say "connecting bot $1 to Nexra Panel"
    if ! "$BIN" panel-register -c "$ETC/bot$1.env"; then
        warn "bot $1 runs, but connecting it to Nexra Panel failed; retry with: N=$1 bash install.sh register"
        return 1
    fi
}

cmd_register() {
    N="${N:?set N= (bot number)}"
    [ -f "$ETC/bot$N.env" ] || die "$ETC/bot$N.env not found"
    panel_env
    [ -n "${NEXRA_PANEL_URL:-}" ] && [ -n "${NEXRA_PANEL_USER:-}" ] && [ -n "${NEXRA_PANEL_PASS:-}" ] ||
        die "set NEXRA_PANEL_URL, NEXRA_PANEL_USER and NEXRA_PANEL_PASS"
    register_with_panel "$N"
}

# shared_admin_ids N... — the Telegram ids that are admin on every one of these
# bots (with two or more bots): the server owner's own id, which says nothing
# about whose bot it is. NEXRA_OWNER_ID adds ids by hand.
shared_admin_ids() {
    local common="" n ids
    if [ $# -ge 2 ]; then
        for n in "$@"; do
            ids=$("$BIN" admin-ids -c "$ETC/bot$n.env" 2>/dev/null | sort -u) && [ -n "$ids" ] || continue # unreadable: left out
            if [ -z "$common" ]; then common="$ids"; else common=$(comm -12 <(echo "$common") <(echo "$ids")); fi
            [ -n "$common" ] || break
        done
    fi
    local extra="${NEXRA_OWNER_ID:-}"
    printf '%s\n' $common ${extra//,/ } | grep -E '^[0-9]+$' | sort -u | paste -sd, - || true
}

running_bots() { # numbers of the Go bots running here
    local f n
    for f in "$ETC"/bot*.env; do
        [ -f "$f" ] || continue
        n=${f##*/bot}; n=${n%.env}
        case "$n" in ''|*[!0-9]*) continue ;; esac
        systemctl is-active --quiet "nexrabot@$n" && echo "$n"
    done
}

shared_ids_env() { # once: NEXRA_PANEL_IGNORE_IDS from every bot running here
    [ -n "${NEXRA_PANEL_IGNORE_IDS+x}" ] && return 0
    NEXRA_PANEL_IGNORE_IDS=$(shared_admin_ids $(running_bots))
    export NEXRA_PANEL_IGNORE_IDS
    if [ -n "$NEXRA_PANEL_IGNORE_IDS" ]; then
        say "admin on every bot, so not used to find whose bot it is: $NEXRA_PANEL_IGNORE_IDS"
    fi
}

# register_all N... — connect these bots to Nexra Panel, each to its owner
register_all() {
    [ $# -gt 0 ] || return 0
    panel_env
    local n
    shared_ids_env
    for n in "$@"; do
        register_with_panel "$n" || true
    done
}

# mirza_dirs: every MirzaBot (PHP) install on this server, whatever its folder
# is called — a config.php with the bot token and the admin id in it
mirza_dirs() {
    local f d tok go_tokens
    # tokens of the bots already on Go: a PHP folder with one of them is a copy
    go_tokens=$(sed -n 's/^BOT_TOKEN=//p' "$ETC"/bot*.env 2>/dev/null | tr -d '"') || true
    for f in /var/www/html/*/config.php /var/www/html/*/*/config.php /var/www/*/config.php; do
        [ -f "$f" ] || continue
        grep -q '^\$APIKEY *=' "$f" && grep -q '^\$adminnumber *=' "$f" || continue
        grep -q '{BOT_TOKEN}' "$f" && continue # an unfilled template
        d=$(dirname "$f")
        case "${d##*/}" in *backup* | *_bak* | *.bak | *_old* | *.old) continue ;; esac # a backup copy
        if ! grep -qx "LEGACY_PHP_DIR=$d" "$ETC"/bot*.env 2>/dev/null; then
            tok=$(sed -n 's/^\$APIKEY *= *["'\'']\([^"'\'']*\).*/\1/p' "$f" | head -1)
            [ -n "$tok" ] && grep -qxF "$tok" <<< "$go_tokens" && continue # a copy of a bot already on Go
        fi
        echo "$d"
    done | sort -u
}

# bot_for_dir DIR: the Go bot number whose config came from DIR, if any
bot_for_dir() {
    local f n
    f=$(grep -lx "LEGACY_PHP_DIR=$1" "$ETC"/bot*.env 2>/dev/null | head -1)
    [ -n "$f" ] || return 1
    n=${f##*/bot}; echo "${n%.env}"
}

# next_bot_number: one past the highest bot number in use anywhere here
# (Go configs, PHP folders, databases, nginx sites), for a new bot
cmd_free_number() {
    local max=0 n x
    for x in "$ETC"/bot*.env /var/www/html/botmirzapanel*/ /etc/nginx/sites-available/bot*; do
        n=${x%/}; n=${n##*/}; n=${n%.env}; n=${n#botmirzapanel}; n=${n#bot}
        case "$n" in '' | *[!0-9]*) continue ;; esac
        [ "$n" -gt "$max" ] && max=$n
    done
    for n in $(mysql -N -e "SHOW DATABASES LIKE 'mirzabot%'" 2>/dev/null | sed 's/^mirzabot//'); do
        case "$n" in '' | *[!0-9]*) continue ;; esac
        [ "$n" -gt "$max" ] && max=$n
    done
    n=$((max + 1))
    while ss -ltn 2>/dev/null | grep -q ":$(port_for "$n") "; do n=$((n + 1)); done
    echo "$n"
}

free_bot_number() { # the smallest number with no config, unit or port
    local n=1
    while [ -e "$ETC/bot$n.env" ] || systemctl is-active --quiet "nexrabot@$n" ||
        ss -ltn 2>/dev/null | grep -q ":$(port_for "$n") "; do
        n=$((n + 1))
    done
    echo "$n"
}

cmd_migrate_all() {
    local self ok=() failed=() skipped=() dir n base
    self=$(readlink -f "$0")
    [ -f "$self" ] || die "save this script to a file first (curl -sLo /root/nexrabot-install.sh …) and run that file"
    install_binary
    install_unit
    panel_env
    export NEXRABOT_BIN="$BIN" # every bot below uses the binary just installed
    for dir in $(mirza_dirs); do
        n=$(bot_for_dir "$dir") || n=""
        if [ -n "$n" ] && systemctl is-active --quiet "nexrabot@$n"; then
            say "bot $n ($dir) already runs on Go"
            skipped+=("$n")
            continue
        fi
        if [ -z "$n" ]; then
            base=${dir##*/}; n=${base#botmirzapanel}
            case "$base" in botmirzapanel*) ;; *) n="" ;; esac
            case "$n" in ''|*[!0-9]*) n=$(free_bot_number) ;; esac
            [ -e "$ETC/bot$n.env" ] && n=$(free_bot_number)
        fi
        echo
        say "======== bot $n ($dir) ========"
        set +e
        NEXRABOT_DEFER_REGISTER=1 N="$n" PHP_DIR="$dir" bash "$self" migrate 2>&1 | tee "$BACKUPS/migrate-bot$n.log"
        local rc=${PIPESTATUS[0]}
        set -e
        if [ "$rc" = 0 ]; then ok+=("$n"); else failed+=("$n ($dir)"); fi
    done
    # every Go bot here goes into the panel, also the ones made with "new"
    register_all $(running_bots)
    echo
    echo "=========================================="
    echo "moved to Go:        ${ok[*]:-—}"
    echo "already on Go:      ${skipped[*]:-—}"
    echo "failed (still PHP): ${failed[*]:-—}"
    [ ${#failed[@]} -gt 0 ] && echo "logs:               $BACKUPS/migrate-bot<N>.log"
    echo "=========================================="
    [ ${#failed[@]} -eq 0 ]
}

# ----------------------------------------------------------------- change token

# change-token USERNAME NEW_TOKEN: the same bot (users, services, products,
# settings) moves to another Telegram bot by swapping its token
cmd_change_token() {
    local old_user="${1#@}" new="${2:-}" f n old new_user tg="${NEXRABOT_TELEGRAM_API:-https://api.telegram.org}"
    [ -n "$old_user" ] && [ -n "$new" ] || die "usage: bash $0 change-token <bot username> <new token>"
    [[ "$new" =~ ^[0-9]{6,12}:[A-Za-z0-9_-]{30,45}$ ]] || die "that does not look like a bot token; nothing was changed"
    f=$(grep -lix "BOT_USERNAME=$old_user" "$ETC"/bot*.env 2>/dev/null | head -1) || true
    [ -n "$f" ] || die "no Go bot @$old_user on this server (see: bash $0 status)"
    n=${f##*/bot}; n=${n%.env}
    old=$(sed -n 's/^BOT_TOKEN=//p' "$f" | tr -d '"')
    say "@$old_user is bot $n ($f)"
    new_user=$(curl -s -m 20 "$tg/bot$new/getMe" | json_get 'd["result"]["username"]') || true
    [ -n "$new_user" ] || die "the new token is not valid (getMe failed); nothing was changed"
    [ "$new" = "$old" ] && die "that is already this bot's token"
    grep -qx "BOT_TOKEN=$new" "$ETC"/bot*.env && die "another bot here already uses the new token"
    say "new bot: @$new_user"
    mkdir -p "$BACKUPS"; chmod 700 "$BACKUPS"
    cp -p "$f" "$BACKUPS/bot$n.env.before-token-$(date +%Y%m%d_%H%M%S)"
    # the old bot must stop sending here, or its users would get answers from the new one
    curl -s -m 20 "$tg/bot$old/deleteWebhook" >/dev/null || true
    say "old bot @$old_user no longer sends its updates here"
    sed -i "s|^BOT_TOKEN=.*|BOT_TOKEN=$new|; s|^BOT_USERNAME=.*|BOT_USERNAME=$new_user|" "$f"
    secure_config "$f"
    [ -f "/root/bot${n}_backup.sh" ] && sed -i "s|$old|$new|g" "/root/bot${n}_backup.sh"
    systemctl restart "nexrabot@$n"
    wait_healthy "http://127.0.0.1:$(port_for "$n")/healthz" 30 || die "nexrabot@$n did not start; see: journalctl -u nexrabot@$n -n 50"
    "$BIN" check -c "$f"
    "$BIN" set-webhook -c "$f"
    register_with_panel "$n" || true
    echo
    echo "done: bot $n now runs as @$new_user (same users, services and settings)"
    echo "backup of the old settings: $BACKUPS/bot$n.env.before-token-*"
}

# ----------------------------------------------------------------- reset

# reset <bot username> DELETE-ALL-DATA — the bot starts over with an empty
# database (a full backup is kept). TOKEN= moves it to another Telegram bot
# too, ADMIN= sets the main admin, EXTRA_ADMINS= adds more (the seller).
# copy-settings <from bot> <to bot>: the shop of one bot into another one on
# this server (a second bot for the same seller): settings, texts, buttons,
# servers, products, categories, payment methods, discount codes, admins,
# channels and help. Users, services, invoices and payments stay where they
# are, and so does the auto-confirm phone pairing (one phone app, one bot).
# bot_config NAME|NUMBER — the config file of one bot; a username that two
# configs carry (the same bot installed twice) has to be given by number
bot_config() {
    local q="${1#@}" m n
    if [[ "$q" =~ ^[0-9]+$ ]]; then
        [ -f "$ETC/bot$q.env" ] || { warn "no bot $q (no $ETC/bot$q.env)" >&2; return 1; }
        echo "$ETC/bot$q.env"; return 0
    fi
    m=$(grep -lix "BOT_USERNAME=$q" "$ETC"/bot*.env 2>/dev/null) || true
    n=$(printf '%s\n' $m | grep -c . || true)
    [ "$n" -gt 0 ] || { warn "no Go bot @$q on this server (see: bash $0 status)" >&2; return 1; }
    if [ "$n" -gt 1 ]; then
        warn "@$q is in $n configs; give the bot number instead:" >&2
        local f
        for f in $m; do
            local db; db=$(sed -n 's/^DB_NAME=//p' "$f" | tr -d '"')
            warn "  $(basename "$f" .env | sed 's/^bot//')  $(sed -n 's/^DOMAIN=//p' "$f")  products=$(mysql -N -e "SELECT COUNT(*) FROM product" "$db" 2>/dev/null) users=$(mysql -N -e "SELECT COUNT(*) FROM user" "$db" 2>/dev/null)" >&2
        done
        return 1
    fi
    echo "$m"
}

COPY_TABLES="setting textbot PaySetting marzban_panel product category Discount DiscountSell admin channels help affiliates"
COPY_KV="buttons label_styles emoji_allowed autopay_amount_mode cron_card cron_remove cron_test cron_time cron_volume"
cmd_copy_settings() {
    local from="${1#@}" to="${2#@}" ff ft dbf dbt nt t cols k
    [ -n "$from" ] && [ -n "$to" ] || die "usage: bash $0 copy-settings <from bot username or number> <to bot username or number>"
    ff=$(bot_config "$from") || exit 1
    ft=$(bot_config "$to") || exit 1
    from=$(sed -n 's/^BOT_USERNAME=//p' "$ff"); to=$(sed -n 's/^BOT_USERNAME=//p' "$ft")
    [ "$ff" != "$ft" ] || die "that is the same bot"
    dbf=$(sed -n 's/^DB_NAME=//p' "$ff" | tr -d '"'); dbt=$(sed -n 's/^DB_NAME=//p' "$ft" | tr -d '"')
    [ -n "$dbf" ] && [ -n "$dbt" ] && [ "$dbf" != "$dbt" ] || die "could not tell the two databases apart ($dbf / $dbt)"
    nt=${ft##*/bot}; nt=${nt%.env}
    mkdir -p "$BACKUPS"; chmod 700 "$BACKUPS"
    "$BIN" db-dump -c "$ft" --out "$BACKUPS/bot$nt-before-copy-$(date +%Y%m%d_%H%M%S).sql.gz"
    say "copying the shop of @$from into @$to"
    systemctl stop "nexrabot@$nt"
    for t in $COPY_TABLES; do
        # only the columns both have, in case one schema is newer
        cols=$(mysql -N -e "SELECT GROUP_CONCAT(CONCAT('\`',a.column_name,'\`') ORDER BY a.ordinal_position)
            FROM information_schema.columns a JOIN information_schema.columns b
              ON b.table_schema='$dbt' AND b.table_name=a.table_name AND b.column_name=a.column_name
            WHERE a.table_schema='$dbf' AND a.table_name='$t'")
        if [ -z "$cols" ] || [ "$cols" = NULL ]; then warn "  $t: not in both databases, skipped"; continue; fi
        mysql -e "DELETE FROM \`$dbt\`.\`$t\`; INSERT INTO \`$dbt\`.\`$t\` ($cols) SELECT $cols FROM \`$dbf\`.\`$t\`" ||
            die "copying $t failed; @$to is stopped, its backup is in $BACKUPS"
        echo "    $t: $(mysql -N -e "SELECT COUNT(*) FROM \`$dbt\`.\`$t\`")"
    done
    # a copied discount code starts unused in the new shop
    mysql -e "UPDATE \`$dbt\`.DiscountSell SET usedDiscount = 0" 2>/dev/null || true
    for k in $COPY_KV; do
        mysql -e "DELETE FROM \`$dbt\`.nexra_kv WHERE k = '$k';
            INSERT INTO \`$dbt\`.nexra_kv SELECT * FROM \`$dbf\`.nexra_kv WHERE k = '$k'" 2>/dev/null || warn "  setting $k not copied"
    done
    systemctl start "nexrabot@$nt"
    wait_healthy "http://127.0.0.1:$(port_for "$nt")/healthz" 30 || die "nexrabot@$nt did not start; see: journalctl -u nexrabot@$nt -n 50"
    "$BIN" check -c "$ft"
    say "done: @$to has the shop of @$from (its users and services start empty)"
}

cmd_reset() {
    local user="${1#@}" confirm="${2:-}" f n db other tables ts
    [ -n "$user" ] || die "usage: TOKEN=… ADMIN=… EXTRA_ADMINS=… bash $0 reset <bot username> DELETE-ALL-DATA"
    [ "$confirm" = "DELETE-ALL-DATA" ] || die "this deletes every user, service and payment of @$user; add DELETE-ALL-DATA to confirm"
    f=$(grep -lix "BOT_USERNAME=$user" "$ETC"/bot*.env 2>/dev/null | head -1) || true
    [ -n "$f" ] || die "no Go bot @$user on this server (see: bash $0 status)"
    n=${f##*/bot}; n=${n%.env}
    db=$(sed -n 's/^DB_NAME=//p' "$f" | tr -d '"')
    [ -n "$db" ] || die "no DB_NAME in $f"
    for other in "$ETC"/bot*.env; do
        [ "$other" = "$f" ] && continue
        grep -qx "DB_NAME=$db" "$other" && die "$db is also the database of $other; not touching it"
    done
    case "${ADMIN:-}" in '' | *[!0-9]*) [ -z "${ADMIN:-}" ] || die "ADMIN must be a numeric Telegram id" ;; esac
    # NEXRA_PANEL_OWNER=<panel admin>: they become an admin of the bot too
    EXTRA_ADMINS="${EXTRA_ADMINS:-}"
    owner_admin_id

    install_binary
    ts=$(date +%Y%m%d_%H%M%S)
    mkdir -p "$BACKUPS"; chmod 700 "$BACKUPS"
    say "backing up everything of bot $n first"
    "$BIN" db-dump -c "$f" --out "$BACKUPS/bot$n-before-reset-$ts.sql.gz"
    cp -p "$f" "$BACKUPS/bot$n.env.before-reset-$ts"

    if [ -n "${TOKEN:-}" ]; then
        NEXRABOT_DEFER_REGISTER=1 cmd_change_token "$user" "$TOKEN"
    fi

    say "emptying database $db"
    systemctl stop "nexrabot@$n"
    tables=$(mysql -N -e "SELECT table_name FROM information_schema.tables WHERE table_schema='$db'")
    { echo "SET FOREIGN_KEY_CHECKS=0;"; for t in $tables; do echo "DROP TABLE \`$db\`.\`$t\`;"; done; } | mysql
    if [ -n "${ADMIN:-}" ]; then
        sed -i "s|^ADMIN_ID=.*|ADMIN_ID=$ADMIN|" "$f"
        secure_config "$f"
    fi
    "$BIN" schema -c "$f" >/dev/null
    local a
    for a in ${EXTRA_ADMINS//,/ }; do
        case "$a" in '' | *[!0-9]*) warn "skipping admin id '$a' (not a number)"; continue ;; esac
        mysql "$db" -e "INSERT IGNORE INTO admin (id_admin) VALUES ('$a')"
        say "admin $a added"
    done

    systemctl start "nexrabot@$n"
    wait_healthy "http://127.0.0.1:$(port_for "$n")/healthz" 30 || die "nexrabot@$n did not start; see: journalctl -u nexrabot@$n -n 50"
    "$BIN" check -c "$f"
    "$BIN" set-webhook -c "$f"
    # a bot that starts over gets its owner picked again, not the old one kept
    export NEXRA_PANEL_REASSIGN=1
    register_with_panel "$n" || true
    unset NEXRA_PANEL_REASSIGN
    echo
    echo "done: bot $n starts over as @$(sed -n 's/^BOT_USERNAME=//p' "$f") with an empty database"
    echo "the old data is in $BACKUPS/bot$n-before-reset-$ts.sql.gz"
}

# ----------------------------------------------------------------- status

json_get() { # PYTHON-EXPRESSION — reads JSON on stdin as d, prints the expression (empty on any error)
    command -v python3 >/dev/null || return 0
    python3 -c "import json,sys
try:
    d=json.load(sys.stdin); v=$1
    print('\n'.join(v) if isinstance(v,list) else v)
except Exception: pass" 2>/dev/null
}

tg_name() { # TOKEN [API] — the bot's name in Telegram
    [ -n "$1" ] || return 0
    { curl -s -m 10 "${2:-https://api.telegram.org}/bot$1/getMe" | json_get 'd["result"]["first_name"]'; } || true
}

# owner_admin_id: with NEXRA_PANEL_OWNER=<panel admin username>, that admin
# also becomes an admin of the new bot: their Telegram id is read from Nexra
# Panel and added to EXTRA_ADMINS. A name the panel does not know stops the
# install before anything is made.
owner_admin_id() {
    [ -n "${NEXRA_PANEL_OWNER:-}" ] || return 0
    panel_env
    if [ -z "${NEXRA_PANEL_URL:-}" ] || [ -z "${NEXRA_PANEL_USER:-}" ]; then
        warn "NEXRA_PANEL_OWNER: no Nexra Panel here and no NEXRA_PANEL_*; add the owner's Telegram id with EXTRA_ADMINS="
        return 0
    fi
    local k=() tok out id
    [ "${NEXRA_PANEL_INSECURE:-}" = 1 ] && k=(-k)
    tok=$(curl -s "${k[@]}" -m 15 -X POST --data-urlencode "username=$NEXRA_PANEL_USER" --data-urlencode "password=$NEXRA_PANEL_PASS" \
        "$NEXRA_PANEL_URL/login" | json_get 'd["data"]["access_token"]') || true
    [ -n "$tok" ] || die "could not log in to Nexra Panel to look up $NEXRA_PANEL_OWNER; nothing was installed"
    out=$(curl -s "${k[@]}" -m 15 -H "Authorization: Bearer $tok" "$NEXRA_PANEL_URL/superadmin/admins" |
        OWNER="$NEXRA_PANEL_OWNER" json_get '[ "%s %s" % (a["username"], a.get("telegram_id") or "-") for a in d["data"] if a["username"].lower() == __import__("os").environ["OWNER"].lower()]') || true
    [ -n "$out" ] || die "Nexra Panel has no admin called $NEXRA_PANEL_OWNER; check the name (nothing was installed)"
    NEXRA_PANEL_OWNER=${out%% *}; id=${out##* }
    export NEXRA_PANEL_OWNER
    if [[ "$id" =~ ^[0-9]+$ ]]; then
        case ",$EXTRA_ADMINS," in *",$id,"*) ;; *) EXTRA_ADMINS="${EXTRA_ADMINS:+$EXTRA_ADMINS,}$id" ;; esac
        say "$NEXRA_PANEL_OWNER (Telegram id $id) will be an admin of the bot and its owner in Nexra Panel"
    else
        warn "$NEXRA_PANEL_OWNER has no Telegram id in Nexra Panel: the bot goes to them, but add them as a bot admin with EXTRA_ADMINS="
    fi
}

panel_urls() { # the bot addresses Nexra Panel has, one per line ("?" if the login fails)
    [ -n "${NEXRA_PANEL_URL:-}" ] || return 0
    local k=() tok
    [ "${NEXRA_PANEL_INSECURE:-}" = 1 ] && k=(-k)
    tok=$(curl -s "${k[@]}" -m 15 -X POST --data-urlencode "username=$NEXRA_PANEL_USER" --data-urlencode "password=$NEXRA_PANEL_PASS" \
        "$NEXRA_PANEL_URL/login" | json_get 'd["data"]["access_token"]') || true
    [ -n "$tok" ] || { echo "?"; return 0; }
    { curl -s "${k[@]}" -m 15 -H "Authorization: Bearer $tok" "$NEXRA_PANEL_URL/sales-bots" | json_get '[b["url"].rstrip("/") for b in d["data"]]'; } || true
}

cmd_status() {
    panel_env >/dev/null 2>&1 || true
    local urls f n dom user state inpanel name token dir
    urls=$(panel_urls)
    echo
    for f in "$ETC"/bot*.env; do
        [ -f "$f" ] || continue
        n=${f##*/bot}; n=${n%.env}
        case "$n" in ''|*[!0-9]*) continue ;; esac
        dom=$(bot_url "$n"); user=$(sed -n 's/^BOT_USERNAME=//p' "$f")
        token=$(sed -n 's/^BOT_TOKEN=//p' "$f" | tr -d '"')
        state="Go, stopped"; systemctl is-active --quiet "nexrabot@$n" && state="Go, running"
        inpanel="no panel here"
        if [ "$urls" = "?" ]; then inpanel="panel login failed"
        elif [ -n "$urls" ]; then grep -qx "$dom" <<< "$urls" && inpanel="yes" || inpanel="NO"; fi
        name=$(tg_name "$token" "$(sed -n 's/^TELEGRAM_API=//p' "$f")")
        printf '  bot %-3s %s (@%s)  %s  [%s]  in Nexra Panel: %s\n' "$n" "${name:-?}" "$user" "$dom" "$state" "$inpanel"
    done
    for dir in $(mirza_dirs); do
        bot_for_dir "$dir" >/dev/null && systemctl is-active --quiet "nexrabot@$(bot_for_dir "$dir")" && continue
        token=$(sed -n 's/^\$APIKEY *= *["'\'']\([^"'\'']*\).*/\1/p' "$dir/config.php" | head -1)
        dom=$(sed -n 's/^\$domainhosts *= *["'\'']\([^"'\'']*\).*/\1/p' "$dir/config.php" | head -1)
        name=$(tg_name "$token")
        printf '  PHP     %s  https://%s  [still PHP: %s]\n' "${name:-?}" "$dom" "$dir"
    done
    echo
    echo "To move every PHP bot and put every bot into Nexra Panel:  bash $0 migrate-all"
}

# ----------------------------------------------------------------- new bot

# public_ip: this server's public IPv4 address (PUBLIC_IP= overrides it)
public_ip() {
    local ip="${PUBLIC_IP:-}" u
    if [ -z "$ip" ]; then
        for u in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
            ip=$(curl -4 -fsS -m 8 "$u" 2>/dev/null | tr -d '[:space:]') || true
            [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && break
            ip=""
        done
    fi
    [ -n "$ip" ] || ip=$(hostname -I 2>/dev/null | awk '{print $1}')
    [ -n "$ip" ] || die "could not find this server's IP; set PUBLIC_IP="
    echo "$ip"
}

# ensure_mysql: MariaDB, installed and running, if there is no MySQL yet
ensure_mysql() {
    if ! command -v mysql >/dev/null; then
        command -v apt-get >/dev/null || die "mysql is not installed (and no apt-get to install MariaDB)"
        say "installing MariaDB"
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq mariadb-server >/dev/null
    fi
    systemctl is-active --quiet mariadb || systemctl is-active --quiet mysql ||
        systemctl enable --now mariadb 2>/dev/null || systemctl enable --now mysql 2>/dev/null || true
    mysql -N -e "SELECT 1" >/dev/null 2>&1 || die "mysql does not answer as root (is the database running?)"
}

# ensure_web: nginx and certbot, installed if missing (for a bot on a domain)
ensure_web() {
    command -v nginx >/dev/null && command -v certbot >/dev/null && return 0
    command -v apt-get >/dev/null || die "nginx/certbot are not installed (and no apt-get to install them)"
    say "installing nginx and certbot"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx certbot python3-certbot-nginx >/dev/null
    systemctl enable --now nginx 2>/dev/null || true
}

# bot_url N: the address Nexra Panel and the Android app reach the bot at
bot_url() {
    local f="$ETC/bot$1.env" u
    u=$(sed -n 's/^PUBLIC_URL=//p' "$f" | tail -1)
    if [ -n "$u" ]; then echo "$u"; return; fi
    echo "https://$(sed -n 's/^DOMAIN=//p' "$f" | tail -1)"
}

# cmd_new_ip: a new bot with no domain. It polls Telegram for its updates, so
# no webhook, nginx or certificate is needed; Nexra Panel reaches it at
# http://<server ip>:<port>. The auto-confirm Android app and the online
# payment gateways need HTTPS, so a bot that uses them goes on a domain.
cmd_new_ip() {
    N="${N:?set N= (bot number, e.g. 7)}"
    TOKEN="${TOKEN:?set TOKEN= (bot token from @BotFather)}"
    ADMIN="${ADMIN:?set ADMIN= (your numeric Telegram id)}"
    NEXRA_SECRET="${NEXRA_SECRET:-$(openssl rand -hex 8)}"
    DBPASS="${DBPASS:-$(openssl rand -hex 12)}"
    BACKUP_MINUTE="${BACKUP_MINUTE:-$((RANDOM % 60))}"
    EXTRA_ADMINS="${EXTRA_ADMINS:-}"
    owner_admin_id
    local DBNAME="mirzabot${N}" DBUSER="mirza${N}user" CFG="$ETC/bot${N}.env" PORT IP URL
    PORT=$(port_for "$N")
    [[ "$ADMIN" =~ ^[0-9]+$ ]] || die "ADMIN must be a numeric Telegram id"
    [[ "$TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] || die "TOKEN does not look like a bot token"

    [ -e "$CFG" ] && die "$CFG already exists; bot $N is installed"
    grep -qxF "BOT_TOKEN=$TOKEN" "$ETC"/bot*.env 2>/dev/null && die "this token is already used by another bot here"
    ss -ltn 2>/dev/null | grep -q ":$PORT " && die "port $PORT is already in use; pick another N"
    ensure_mysql
    [ -n "$(mysql -N -e "SHOW DATABASES LIKE '$DBNAME'")" ] && die "database $DBNAME already exists; pick another N (bash $0 free-number)"
    [ -n "$(mysql -N -e "SELECT 1 FROM mysql.user WHERE User='$DBUSER'")" ] && die "database user $DBUSER already exists; pick another N"
    IP=$(public_ip)
    URL="http://$IP:$PORT"

    install_binary
    install_unit

    say "resolving the bot username"
    local BOT_USER
    BOT_USER=$(curl -fsS "${NEXRABOT_TELEGRAM_API:-https://api.telegram.org}/bot$TOKEN/getMe" | grep -oP '"username":\s*"\K[^"]+' || true)
    [ -n "$BOT_USER" ] || die "could not resolve the bot username; check the token (and that Telegram is reachable from this server)"

    say "creating database $DBNAME"
    mysql <<SQL
CREATE DATABASE IF NOT EXISTS \`$DBNAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
CREATE USER IF NOT EXISTS '$DBUSER'@'localhost' IDENTIFIED BY '$DBPASS';
GRANT ALL PRIVILEGES ON \`$DBNAME\`.* TO '$DBUSER'@'localhost';
FLUSH PRIVILEGES;
SQL

    say "writing $CFG"
    NEXRABOT_INIT_DB_PASS="$DBPASS" "$BIN" init-config --out "$CFG" --token "$TOKEN" --admin "$ADMIN" \
        --domain "$IP:$PORT" --public-url "$URL" --polling --bot-username "$BOT_USER" --secret "$NEXRA_SECRET" \
        --db-name "$DBNAME" --db-user "$DBUSER" --listen "0.0.0.0:$PORT"
    secure_config "$CFG"
    "$BIN" schema -c "$CFG" >/dev/null
    "$BIN" check -c "$CFG"
    local a
    for a in ${EXTRA_ADMINS//,/ }; do
        case "$a" in '' | *[!0-9]*) warn "skipping admin id '$a' (not a number)"; continue ;; esac
        mysql "$DBNAME" -e "INSERT IGNORE INTO admin (id_admin) VALUES ('$a')"
        say "admin $a added"
    done

    say "starting nexrabot@$N"
    systemctl enable --now "nexrabot@$N"
    wait_healthy "http://127.0.0.1:$PORT/healthz" 20 || die "the bot did not start; see: journalctl -u nexrabot@$N"
    "$BIN" set-webhook -c "$CFG" >/dev/null || warn "deleteWebhook failed; the bot clears it itself on start"
    if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
        ufw allow "$PORT/tcp" >/dev/null && say "firewall: port $PORT opened"
    fi

    say "hourly database backup to your Telegram"
    cat > "/root/bot${N}_backup.sh" <<BACKUP
#!/bin/bash
FILE="/root/mirzabot${N}_\$(date +%Y%m%d_%H%M%S).sql.gz"
$BIN db-dump -c $CFG --out "\$FILE" >/dev/null
curl -s -F chat_id="$ADMIN" -F document=@"\$FILE" -F caption="بکاپ خودکار $BOT_USER 🗄" \\
  "${NEXRABOT_TELEGRAM_API:-https://api.telegram.org}/bot$TOKEN/sendDocument" >/dev/null
rm -f "\$FILE"
BACKUP
    chmod 700 "/root/bot${N}_backup.sh"
    { crontab -l 2>/dev/null | grep -v "bot${N}_backup" || true; echo "$BACKUP_MINUTE * * * * bash /root/bot${N}_backup.sh"; } | crontab -

    echo
    echo "=========================================="
    echo "done: @$BOT_USER on $URL (no domain: the bot polls Telegram)"
    echo "database: $DBNAME / $DBUSER / $DBPASS"
    print_keys "$N"
    echo "=========================================="
    register_with_panel "$N" || true
}

cmd_new() {
    N="${N:?set N= (bot number, e.g. 7)}"
    TOKEN="${TOKEN:?set TOKEN= (bot token from @BotFather)}"
    # no domain: run on this server's IP instead
    if [ -z "${DOMAIN:-}" ]; then cmd_new_ip; return; fi
    DOMAIN="${DOMAIN:?set DOMAIN= (domain of this bot, A record must already point here)}"
    ADMIN="${ADMIN:?set ADMIN= (your numeric Telegram id)}"
    NEXRA_SECRET="${NEXRA_SECRET:-$(openssl rand -hex 8)}"
    CERT_EMAIL="${CERT_EMAIL:-}" # optional: without it the certificate is registered with no email
    DBPASS="${DBPASS:-$(openssl rand -hex 12)}"
    BACKUP_MINUTE="${BACKUP_MINUTE:-$((RANDOM % 60))}"
    EXTRA_ADMINS="${EXTRA_ADMINS:-}"
    owner_admin_id
    local DBNAME="mirzabot${N}" DBUSER="mirza${N}user" CFG="$ETC/bot${N}.env" PORT
    PORT=$(port_for "$N")

    [ -e "$CFG" ] && die "$CFG already exists; bot $N is installed"
    getent hosts "$DOMAIN" >/dev/null || die "DNS for $DOMAIN is not set yet; point the A record here first"
    ensure_mysql
    ensure_web
    # never build on top of something another bot already uses
    [ -n "$(mysql -N -e "SHOW DATABASES LIKE '$DBNAME'")" ] && die "database $DBNAME already exists; pick another N (bash $0 free-number)"
    [ -n "$(mysql -N -e "SELECT 1 FROM mysql.user WHERE User='$DBUSER'")" ] && die "database user $DBUSER already exists; pick another N"
    [ -e "/etc/nginx/sites-available/bot${N}" ] && die "/etc/nginx/sites-available/bot${N} already exists; pick another N"
    [ -d "/var/www/html/botmirzapanel${N}" ] && [ -f "/var/www/html/botmirzapanel${N}/config.php" ] && die "a PHP bot ${N} exists; pick another N"
    grep -qx "DOMAIN=$DOMAIN" "$ETC"/bot*.env 2>/dev/null && die "another bot already uses $DOMAIN"
    ss -ltn 2>/dev/null | grep -q ":$PORT " && die "port $PORT is already in use; pick another N"

    install_binary
    install_unit

    say "resolving the bot username"
    local BOT_USER
    BOT_USER=$(curl -fsS "${NEXRABOT_TELEGRAM_API:-https://api.telegram.org}/bot$TOKEN/getMe" | grep -oP '"username":\s*"\K[^"]+' || true)
    [ -n "$BOT_USER" ] || die "could not resolve the bot username; check the token"

    say "creating database $DBNAME"
    mysql <<EOF
CREATE DATABASE IF NOT EXISTS \`$DBNAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
CREATE USER IF NOT EXISTS '$DBUSER'@'localhost' IDENTIFIED BY '$DBPASS';
GRANT ALL PRIVILEGES ON \`$DBNAME\`.* TO '$DBUSER'@'localhost';
FLUSH PRIVILEGES;
EOF

    say "writing $CFG"
    NEXRABOT_INIT_DB_PASS="$DBPASS" "$BIN" init-config --out "$CFG" --token "$TOKEN" --admin "$ADMIN" \
        --domain "$DOMAIN" --bot-username "$BOT_USER" --secret "$NEXRA_SECRET" \
        --db-name "$DBNAME" --db-user "$DBUSER" --listen "127.0.0.1:$PORT"
    secure_config "$CFG"
    "$BIN" schema -c "$CFG" >/dev/null
    "$BIN" check -c "$CFG"
    # more admins (the seller): the bot goes to the panel admin with one of these Telegram ids
    local a
    for a in ${EXTRA_ADMINS//,/ }; do
        case "$a" in '' | *[!0-9]*) warn "skipping admin id '$a' (not a number)"; continue ;; esac
        mysql "$DBNAME" -e "INSERT IGNORE INTO admin (id_admin) VALUES ('$a')"
        say "admin $a added"
    done

    say "starting nexrabot@$N"
    systemctl enable --now "nexrabot@$N"
    wait_healthy "http://127.0.0.1:$PORT/healthz" 20 || die "the bot did not start; see: journalctl -u nexrabot@$N"

    say "nginx site for $DOMAIN"
    proxy_snippet "$N"
    cat > "/etc/nginx/sites-available/bot${N}" <<EOF
server {
    listen 80;
    server_name $DOMAIN;
    include /etc/nginx/snippets/nexrabot${N}.conf;
}
EOF
    ln -sf "/etc/nginx/sites-available/bot${N}" "/etc/nginx/sites-enabled/bot${N}"
    nginx -t && systemctl reload nginx

    say "SSL certificate"
    local email=(--register-unsafely-without-email)
    [ -n "$CERT_EMAIL" ] && email=(-m "$CERT_EMAIL")
    get_cert "$DOMAIN" "${email[@]}" ||
        die "the SSL certificate for $DOMAIN was refused; check that its A record points at this server and port 80 is open"
    wait_healthy "https://$DOMAIN/healthz" 20 || die "https://$DOMAIN/healthz does not answer"

    say "webhook"
    "$BIN" set-webhook -c "$CFG"

    say "hourly database backup to your Telegram"
    cat > "/root/bot${N}_backup.sh" <<EOF
#!/bin/bash
FILE="/root/mirzabot${N}_\$(date +%Y%m%d_%H%M%S).sql.gz"
$BIN db-dump -c $CFG --out "\$FILE" >/dev/null
curl -s -F chat_id="$ADMIN" -F document=@"\$FILE" -F caption="بکاپ خودکار $BOT_USER 🗄" \\
  "${NEXRABOT_TELEGRAM_API:-https://api.telegram.org}/bot$TOKEN/sendDocument" >/dev/null
rm -f "\$FILE"
EOF
    chmod 700 "/root/bot${N}_backup.sh"
    { crontab -l 2>/dev/null | grep -v "bot${N}_backup" || true; echo "$BACKUP_MINUTE * * * * bash /root/bot${N}_backup.sh"; } | crontab -

    echo
    echo "=========================================="
    echo "done: @$BOT_USER on https://$DOMAIN"
    echo "database: $DBNAME / $DBUSER / $DBPASS"
    print_keys "$N"
    echo "=========================================="
    # into Nexra Panel too, when it runs here or NEXRA_PANEL_* are given
    register_with_panel "$N" || true
}

# ----------------------------------------------------------------- migrate a PHP bot

nginx_site_for() { # php dir -> site file that serves it with php-fpm
    local f
    for f in /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf; do
        [ -f "$f" ] || continue
        if grep -Eq "^\s*root\s+${1%/}/?;" "$f" && grep -q "fastcgi_pass" "$f"; then
            readlink -f "$f"
            return 0
        fi
    done
    return 1
}

# Replace "location / {...}" with the proxy include and drop the php-fpm
# location, in every server block of the site file (certbot copies them into
# the 443 block). Only the flat blocks install.sh/certbot write are handled;
# anything else aborts before nginx is touched.
rewrite_nginx_site() { # file N
    local out="$1.nexrabot.tmp"
    N_SNIPPET="/etc/nginx/snippets/nexrabot$2.conf" perl -0777 -pe '
        my $inc = $ENV{N_SNIPPET};
        my $n = s{location\s+/\s*\{[^{}]*\}}{include $inc;}g;
        s{location\s+~\s+\\\.php\$\s*\{[^{}]*\}\s*}{}g;
        die "no \"location /\" block\n" unless $n;
    ' "$1" > "$out" || { rm -f "$out"; return 1; }
    grep -q "fastcgi_pass" "$out" && { rm -f "$out"; warn "fastcgi_pass left in the site file"; return 1; }
    mv -f "$out" "$1"
}

cmd_migrate() {
    N="${N:?set N= (bot number)}"
    local PHP_DIR="${PHP_DIR:-/var/www/html/botmirzapanel${N}}"
    PHP_DIR="${PHP_DIR%/}"
    local CFG="$ETC/bot${N}.env" PORT TS SITE DOMAIN
    PORT=$(port_for "$N")
    TS=$(date +%Y%m%d_%H%M%S)

    [ -f "$PHP_DIR/config.php" ] || die "$PHP_DIR/config.php not found (set PHP_DIR=)"
    command -v nginx >/dev/null || die "nginx is not installed"
    SITE=$(nginx_site_for "$PHP_DIR") || die "no nginx site serves $PHP_DIR with php-fpm; migrate this one by hand (see docs/MIGRATION.md)"
    # dry-run the nginx rewrite on a copy, so an unusual layout stops us here
    cp "$SITE" "/tmp/nexrabot-site-check.$$"
    rewrite_nginx_site "/tmp/nexrabot-site-check.$$" "$N" || { rm -f "/tmp/nexrabot-site-check.$$"; die "$SITE has a layout this script can't rewrite safely; migrate by hand (see docs/MIGRATION.md)"; }
    rm -f "/tmp/nexrabot-site-check.$$"
    if systemctl is-active --quiet "nexrabot@$N"; then die "nexrabot@$N is already running; nothing to migrate"; fi
    if ss -ltn 2>/dev/null | grep -q ":$PORT "; then die "port $PORT is already in use"; fi

    install_binary
    install_unit

    say "reading $PHP_DIR/config.php"
    "$BIN" migrate-php --php-dir "$PHP_DIR" --out "$CFG" --listen "127.0.0.1:$PORT" --skip-db
    secure_config "$CFG"
    DOMAIN=$(grep '^DOMAIN=' "$CFG" | cut -d= -f2)
    case "$DOMAIN" in */*) die "the PHP bot runs under a path ($DOMAIN); migrate it by hand (see docs/MIGRATION.md)";; esac

    mkdir -p "$BACKUPS"
    say "backing up the database (before anything changes)"
    "$BIN" db-dump -c "$CFG" --out "$BACKUPS/bot${N}-${TS}.sql.gz"

    say "checking the database and the token"
    "$BIN" check -c "$CFG"

    say "upgrading the schema (adds only what is missing; the PHP bot keeps working)"
    "$BIN" migrate-php --php-dir "$PHP_DIR" --out "$CFG" --listen "127.0.0.1:$PORT" --clean-crontab=false
    secure_config "$CFG"

    say "trial run on 127.0.0.1:$PORT (crons off)"
    runuser -u nexrabot -- env NEXRABOT_DISABLE_CRONS=1 "$BIN" serve -c "$CFG" > "$BACKUPS/bot${N}-${TS}.trial.log" 2>&1 &
    local TRIAL=$!
    if ! wait_healthy "http://127.0.0.1:$PORT/healthz" 20; then
        kill "$TRIAL" 2>/dev/null || true
        cat "$BACKUPS/bot${N}-${TS}.trial.log"
        die "the Go bot did not start; the PHP bot was not touched"
    fi
    kill "$TRIAL"; wait "$TRIAL" 2>/dev/null || true

    # ---- cut over: from here on, any failure puts PHP back
    cp -a "$SITE" "$ETC/bot${N}.nginx.bak"
    echo "$SITE" > "$ETC/bot${N}.nginx.path"
    crontab -l > "$ETC/bot${N}.crontab.bak" 2>/dev/null || true
    trap 'warn "migration failed — restoring the PHP bot"; restore_php "$N"; exit 1' ERR

    say "stopping the PHP bot's cron jobs (the Go bot runs them itself)"
    grep -v -F "$DOMAIN/cron/" "$ETC/bot${N}.crontab.bak" | crontab - || true

    say "starting nexrabot@$N"
    systemctl enable --now "nexrabot@$N"
    wait_healthy "http://127.0.0.1:$PORT/healthz" 20

    say "switching nginx from php-fpm to the Go bot"
    proxy_snippet "$N"
    rewrite_nginx_site "$SITE" "$N"
    nginx -t
    systemctl reload nginx
    wait_healthy "https://$DOMAIN/healthz" 20

    trap - ERR
    say "securing the webhook with a secret token"
    "$BIN" set-webhook -c "$CFG" || warn "set-webhook failed; the bot still works (updates are accepted from Telegram's addresses)"

    register_with_panel "$N" || true

    # the hourly backup script of the PHP installer keeps working as it is
    echo
    echo "=========================================="
    echo "bot $N now runs on Go: https://$DOMAIN"
    echo "database backup: $BACKUPS/bot${N}-${TS}.sql.gz"
    echo "logs:            journalctl -u nexrabot@$N -f"
    echo "undo:            N=$N bash install.sh rollback"
    print_keys "$N"
    echo "=========================================="
}

restore_php() { # N
    local N="$1" SITE DOMAIN i
    DOMAIN=$(grep '^DOMAIN=' "$ETC/bot${N}.env" | cut -d= -f2)
    # nginx first, so requests go straight from Go to PHP with no gap
    if [ -f "$ETC/bot${N}.nginx.bak" ] && [ -f "$ETC/bot${N}.nginx.path" ]; then
        SITE=$(cat "$ETC/bot${N}.nginx.path")
        cp -a "$ETC/bot${N}.nginx.bak" "$SITE"
        nginx -t && systemctl reload nginx
        for i in $(seq 1 15); do
            curl -fsS -m 3 "https://$DOMAIN/healthz" 2>/dev/null | grep -q '^ok nexrabot' || break
            sleep 1
        done
    fi
    systemctl disable --now "nexrabot@$N" 2>/dev/null || true
    if [ -f "$ETC/bot${N}.crontab.bak" ]; then
        # put back the PHP bot's cron lines, keep everything added since
        { crontab -l 2>/dev/null | grep -v -F "$DOMAIN/cron/" || true; grep -F "$DOMAIN/cron/" "$ETC/bot${N}.crontab.bak" || true; } | crontab -
    fi
}

cmd_rollback() {
    N="${N:?set N= (bot number)}"
    [ -f "$ETC/bot${N}.nginx.bak" ] || die "no migration backup for bot $N in $ETC"
    say "putting bot $N back on PHP"
    restore_php "$N"
    # Telegram keeps sending to the same URL; a webhook secret is simply ignored by PHP.
    say "done. The PHP bot serves https://$(grep '^DOMAIN=' "$ETC/bot${N}.env" | cut -d= -f2) again with the same database."
    echo "To try the migration again later: N=$N bash install.sh migrate"
}

# ----------------------------------------------------------------- update

cmd_update() {
    local units
    units=$(systemctl list-units --type=service --all --plain --no-legend 'nexrabot@*' | awk '{print $1}')
    install_binary
    install_unit
    for u in $units; do
        local n=${u#nexrabot@}; n=${n%.service}
        say "restarting $u"
        systemctl restart "$u"
        wait_healthy "http://127.0.0.1:$(port_for "$n")/healthz" 30 || warn "$u is not healthy; see: journalctl -u $u"
    done
    say "all bots run $("$BIN" version)"
}

case "${1:-new}" in
    new) cmd_new ;;
    migrate) cmd_migrate ;;
    rollback) cmd_rollback ;;
    update) cmd_update ;;
    keys) N="${N:?set N=}"; print_keys "$N" ;;
    register) cmd_register ;;
    migrate-all) cmd_migrate_all ;;
    panel-update) cmd_panel_update ;;
    panel-link) cmd_panel_link ;;
    status) cmd_status ;;
    free-number) cmd_free_number ;;
    change-token) cmd_change_token "${2:-}" "${3:-}" ;;
    reset) cmd_reset "${2:-}" "${3:-}" ;;
    copy-settings) cmd_copy_settings "${2:-}" "${3:-}" ;;
    all) cmd_all ;;
    *) die "usage: install.sh [all|new|migrate|migrate-all|register|status|free-number|change-token|reset|panel-update|panel-link|rollback|update|keys]" ;;
esac
