#!/usr/bin/env bash
# install a Supertext server release on this Raspberry Pi
# use as the normal project user (NOT with sudo):
#   bash scripts/deploy.sh                          the latest release on GitHub
#   POGO_RELEASE_TAG=<tag> bash scripts/deploy.sh   a specific release, e.g. an older one
#   bash scripts/deploy.sh ~/supertext_server       a server built and copied to the Pi
#
# while wlan0 is the Supertext hotspot the Pi has no internet, so use ethernet
# or a Wi-Fi adapter to download a release
# a server file needs no internet: build it on a laptop (GOOS=linux GOARCH=arm64 go build -o
# supertext_server ./cmd) and copy it over
# with a file nothing is downloaded and the hardware repo is used as it is
#
# with a release, switches the hardware repo to main if needed and fast-forwards it
# then syncs the dnsmasq and systemd files if they changed, installs the
# server as build/supertext_server, restarts supertext.service, and rolls back
# to the previous executable (and service file) if the new one does not come up
set -Eeuo pipefail

BINARY_NAME="supertext_server"
SERVICE_NAME="supertext.service"
APP_PORT=8081
DNSMASQ_SOURCE="config/dnsmasq/captive.conf"
SERVICE_TEMPLATE="systemd/supertext.service.in"

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ "$EUID" -ne 0 ]] || die "Run as the normal project user, without sudo."

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
HW_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/release.sh"
APP_USER="$(id -un)"
APP_HOME="$(getent passwd "$APP_USER" | cut -d: -f6)"

LOCAL_BINARY="${1:-}"
[[ -z "$LOCAL_BINARY" ]] || check_server_file "$LOCAL_BINARY"

# the application folder: POGO_APP_DIR if set, otherwise wherever the
# installed service runs, otherwise ~/Supertext
APP_DIR="${POGO_APP_DIR:-}"
if [[ -z "$APP_DIR" ]]; then
    APP_DIR="$(systemctl show -p WorkingDirectory --value "$SERVICE_NAME" 2>/dev/null || true)"
fi
APP_DIR="${APP_DIR:-$APP_HOME/Supertext}"

[[ -d "$HW_DIR/.git" ]] || die "$HW_DIR is not a Git checkout."
[[ -d "$APP_DIR" ]] || die "The application folder $APP_DIR was not found. Run scripts/setup_pi.sh first, or set POGO_APP_DIR."
[[ -f "$HW_DIR/$DNSMASQ_SOURCE" && -f "$HW_DIR/$SERVICE_TEMPLATE" ]] || die "Missing $DNSMASQ_SOURCE or $SERVICE_TEMPLATE in $HW_DIR."
for tool in git sudo curl; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is not installed. Run scripts/setup_pi.sh again, or: sudo apt-get install $tool"
done

BUILD_TMP=""
SERVICE_NEW=""
SERVICE_PREV=""
cleanup() { rm -f "${BUILD_TMP:-}" "${SERVICE_NEW:-}" "${SERVICE_PREV:-}"; }
trap cleanup EXIT

sync_repo() {
    local dir="$1" label="$2" current untracked
    git -C "$dir" remote get-url origin >/dev/null 2>&1 || die "$label: the checkout has no 'origin' remote."

    # don't discard work done directly on the Pi
    if ! git -C "$dir" diff --quiet || ! git -C "$dir" diff --cached --quiet; then
        die "$label ($dir): tracked files have local modifications. Commit, stash, or save them before deploying."
    fi
    untracked="$(git -C "$dir" ls-files --others --exclude-standard)"
    if [[ -n "$untracked" ]]; then
        warn "$label: untracked files will be left alone:"
        printf '%s\n' "$untracked" >&2
    fi

    log "Fetching $label (origin/main)"
    if ! git -C "$dir" fetch origin +refs/heads/main:refs/remotes/origin/main; then
        die "Could not reach GitHub. While wlan0 is the Supertext hotspot the Pi has no internet; connect Ethernet or a second Wi-Fi adapter and retry."
    fi

    current="$(git -C "$dir" branch --show-current)"
    if [[ "$current" != main ]]; then
        log "$label: switching from '${current:-detached HEAD}' to main"
        if git -C "$dir" show-ref --verify --quiet refs/heads/main; then
            git -C "$dir" checkout main
        else
            git -C "$dir" checkout -b main --track origin/main
        fi
    fi
    git -C "$dir" branch --set-upstream-to=origin/main main >/dev/null 2>&1 || true

    # fast-forward only, never overwrite local-only commits or merge a divergent branch
    git -C "$dir" merge-base --is-ancestor HEAD origin/main || \
        die "$label: local main has commits that are not on origin/main (or has diverged). Resolve that, then retry."
    git -C "$dir" merge --ff-only origin/main
}

if [[ -n "$LOCAL_BINARY" ]]; then
    log "Installing $LOCAL_BINARY: nothing is downloaded and the hardware repo is used as it is"
else
    sync_repo "$HW_DIR" "hardware repo"
fi

# check the system files now but install them later, after the new executable
# is in place, so a failure here changes nothing
log "Checking system configuration files"
DNSMASQ_SRC="$HW_DIR/$DNSMASQ_SOURCE"
DNSMASQ_LIVE="/etc/dnsmasq.d/captive.conf"
SERVICE_LIVE="/etc/systemd/system/$SERVICE_NAME"
DNSMASQ_CHANGED=0
SERVICE_CHANGED=0

if ! cmp -s "$DNSMASQ_SRC" "$DNSMASQ_LIVE"; then
    if ! DNSMASQ_CHECK="$(sudo dnsmasq --test --conf-file="$DNSMASQ_SRC" 2>&1)"; then
        die "New dnsmasq configuration failed its syntax check and was not installed: $DNSMASQ_CHECK"
    fi
    DNSMASQ_CHANGED=1
fi

SERVICE_NEW="$(mktemp)"
sed \
    -e "s|@APP_USER@|$APP_USER|g" \
    -e "s|@APP_DIR@|$APP_DIR|g" \
    -e "s|@APP_HOME@|$APP_HOME|g" \
    "$HW_DIR/$SERVICE_TEMPLATE" > "$SERVICE_NEW"
if ! cmp -s "$SERVICE_NEW" "$SERVICE_LIVE"; then
    SERVICE_CHANGED=1
fi

install -d -m 0755 "$APP_DIR/build"
BUILD_TMP="$APP_DIR/build/$BINARY_NAME.new.$$"
get_server "$BUILD_TMP" "$LOCAL_BINARY"
chmod 0755 "$BUILD_TMP"

LIVE="$APP_DIR/build/$BINARY_NAME"
PREV="$LIVE.prev"
rm -f "$PREV"
[[ ! -f "$LIVE" ]] || cp -p "$LIVE" "$PREV"
mv -f "$BUILD_TMP" "$LIVE"
BUILD_TMP=""

if [[ "$DNSMASQ_CHANGED" -eq 1 ]]; then
    log "Installing updated dnsmasq configuration"
    sudo install -m 0644 "$DNSMASQ_SRC" "$DNSMASQ_LIVE"
    sudo systemctl restart dnsmasq || die "dnsmasq failed to restart. See: journalctl -u dnsmasq"
fi
if [[ "$SERVICE_CHANGED" -eq 1 ]]; then
    log "Installing updated $SERVICE_NAME"
    # keep the current service file so a failed deploy can put it back
    if [[ -f "$SERVICE_LIVE" ]]; then
        SERVICE_PREV="$(mktemp)"
        cp "$SERVICE_LIVE" "$SERVICE_PREV"
    fi
    sudo install -m 0644 "$SERVICE_NEW" "$SERVICE_LIVE"
    sudo systemctl daemon-reload
    sudo systemctl enable "$SERVICE_NAME"
fi

# the service is Type=notify, so "systemctl restart" waits until the new server
# reports that it is ready (database open, port listening) and fails if it exits
# first or is not ready within TimeoutStartSec
# systemd does the waiting, so there is no polling loop here
# the curl is one end-to-end check that the home page loads
log "Restarting $SERVICE_NAME"
if ! sudo systemctl restart "$SERVICE_NAME" || \
   ! curl -fsS -o /dev/null --max-time 5 "http://127.0.0.1:$APP_PORT/"; then
    warn "$SERVICE_NAME did not start correctly."
    sudo systemctl --no-pager --full status "$SERVICE_NAME" || true
    sudo journalctl -u "$SERVICE_NAME" -n 60 --no-pager || true

    # systemd restarts a server that crashes or stops answering its watchdog,
    # but it cannot go back to an older version. that part stays here: put back
    # the previous executable, and the previous service file if this deploy
    # changed it, so the two always match
    if [[ -f "$PREV" ]]; then
        warn "Rolling back to the previous executable."
        mv -f "$PREV" "$LIVE"
    fi
    if [[ -n "$SERVICE_PREV" ]]; then
        warn "Rolling back to the previous service file."
        sudo install -m 0644 "$SERVICE_PREV" "$SERVICE_LIVE"
        sudo systemctl daemon-reload
    fi
    sudo systemctl restart "$SERVICE_NAME" || true
    die "Deployment failed; see the log above."
fi
rm -f "$PREV"

printf '%s\n' "$RELEASE_TAG" > "$APP_DIR/build/RELEASE"

log "Deployment successful"
printf 'Hardware repo:  %s\nRelease:        %s\nExecutable:     %s\n' \
    "$(git -C "$HW_DIR" rev-parse --short HEAD)" "$RELEASE_TAG" "$LIVE"
