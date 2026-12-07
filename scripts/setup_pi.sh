#!/usr/bin/env bash
# provision a Raspberry Pi 5 running Debian 13 as a Supertext server
#
# manual use:      sudo bash scripts/setup_pi.sh
# first-boot use:  scripts/first_boot.sh runs this with POGO_APP_USER and POGO_AP_PASSWORD set
#
# installs the latest Supertext server release from GitHub so the Pi does not need Go
# POGO_RELEASE_TAG picks a specific release, and
# sudo bash scripts/setup_pi.sh ~/supertext_server installs
# a server built on a laptop instead
#
# safe to re-run, if the hotspot profile already exists and no password is
# supplied, the existing hotspot password is kept
set -Eeuo pipefail

SSID="${POGO_SSID:-POGOSupertext}"
AP_CONNECTION="${POGO_AP_CONNECTION:-POGOSupertext}"
WIFI_IF="${POGO_WIFI_IF:-wlan0}"
AP_ADDRESS="10.42.0.1/22"
APP_PORT=8081
BINARY_NAME="supertext_server"
DNSMASQ_SOURCE="config/dnsmasq/captive.conf"
SERVICE_TEMPLATE="systemd/supertext.service.in"

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ "$EUID" -eq 0 ]] || die "Run as root, normally with: sudo bash scripts/setup_pi.sh"

# a normal user owns the application folder and runs the server
# first_boot.sh passes POGO_APP_USER because cloud-init runs as root
APP_USER="${POGO_APP_USER:-${SUDO_USER:-}}"
[[ -n "$APP_USER" && "$APP_USER" != root ]] || \
    die "Could not identify the normal project user. Use sudo from that user's account, or set POGO_APP_USER."
APP_HOME="$(getent passwd "$APP_USER" | cut -d: -f6)"
[[ -n "$APP_HOME" && -d "$APP_HOME" ]] || die "Could not determine the home directory for $APP_USER."
APP_GROUP="$(id -gn "$APP_USER")"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
HW_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/release.sh"
LOCAL_BINARY="${1:-}"
[[ -z "$LOCAL_BINARY" ]] || check_server_file "$LOCAL_BINARY"
APP_DIR="${POGO_APP_DIR:-$APP_HOME/Supertext}"
[[ -f "$HW_DIR/$DNSMASQ_SOURCE" ]] || die "Missing $DNSMASQ_SOURCE in the hardware repo ($HW_DIR)."
[[ -f "$HW_DIR/$SERVICE_TEMPLATE" ]] || die "Missing $SERVICE_TEMPLATE in the hardware repo ($HW_DIR)."

# server keeps its database in $XDG_CONFIG_HOME/Supertext
# service sets XDG_CONFIG_HOME to /etc, where the service user can't create that folder itself
CONFIG_HOME="$(sed -n 's/^Environment=XDG_CONFIG_HOME=//p' "$HW_DIR/$SERVICE_TEMPLATE")"
[[ -n "$CONFIG_HOME" ]] || die "$SERVICE_TEMPLATE has no Environment=XDG_CONFIG_HOME= line."
DATA_DIR="$CONFIG_HOME/Supertext"

[[ -r /etc/os-release ]] || die "Cannot identify the operating system."
. /etc/os-release
[[ "${ID:-}" == debian && "${VERSION_ID:-}" == 13 ]] || \
    die "This script targets Debian 13 (found ${PRETTY_NAME:-unknown})."
ARCH="$(dpkg --print-architecture)"
[[ "$ARCH" == arm64 ]] || die "Supertext needs the 64-bit Raspberry Pi OS (this one is $ARCH)."

validate_password() {
    local p="$1"
    (( ${#p} >= 8 && ${#p} <= 63 )) || die "The hotspot passphrase must be between 8 and 63 characters."
    LC_ALL=C grep -q '^[ -~]*$' <<<"$p" || die "The hotspot passphrase may only contain basic letters, numbers, and symbols."
}

# hotspot password comes from first_boot.sh or a prompt
# it is never stored in the Git repository
# if the hotspot profile already exists, no password is needed and the existing one is kept
AP_PASSWORD="${POGO_AP_PASSWORD:-}"
HAVE_AP_PROFILE=0
if command -v nmcli >/dev/null 2>&1 && nmcli connection show "$AP_CONNECTION" >/dev/null 2>&1; then
    HAVE_AP_PROFILE=1
fi
if [[ -z "$AP_PASSWORD" && "$HAVE_AP_PROFILE" -eq 0 ]]; then
    [[ -t 0 ]] || die "No hotspot password supplied and no terminal to ask on. Set POGO_AP_PASSWORD."
    read -r -s -p "Enter the hotspot password for $SSID (8-63 characters): " AP_PASSWORD
    printf '\n'
    read -r -s -p "Confirm the hotspot password: " AP_PASSWORD_CONFIRM
    printf '\n'
    [[ "$AP_PASSWORD" == "$AP_PASSWORD_CONFIRM" ]] || die "The two passwords did not match."
    unset AP_PASSWORD_CONFIRM
fi
[[ -z "$AP_PASSWORD" ]] || validate_password "$AP_PASSWORD"

log "Checking internet access"
getent hosts github.com >/dev/null 2>&1 || \
    die "Cannot resolve github.com. Connect this Pi to the internet (Wi-Fi client or Ethernet). If wlan0 is already the Supertext hotspot, the Pi has no internet."

log "Installing required packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y \
    ca-certificates \
    curl \
    dnsmasq \
    git \
    iptables \
    iptables-persistent \
    iw \
    network-manager

log "Checking Wi-Fi hardware and access-point support"
[[ -d "/sys/class/net/$WIFI_IF" ]] || die "Wireless interface $WIFI_IF does not exist."
command -v nmcli >/dev/null 2>&1 || die "nmcli is not installed."
command -v iw >/dev/null 2>&1 || die "iw is not installed."
WIPHY="$(iw dev "$WIFI_IF" info 2>/dev/null | awk '$1 == "wiphy" {print $2}')" || true
[[ -n "$WIPHY" ]] || die "Could not find the Wi-Fi device behind $WIFI_IF."
PHY_INFO="$(iw "phy$WIPHY" info)"
grep -Eq '^[[:space:]]*\*[[:space:]]+AP([[:space:]]|$)' <<<"$PHY_INFO" || \
    die "The Wi-Fi adapter behind $WIFI_IF does not report AP mode support."

log "Installing the Supertext server"
install -d -o "$APP_USER" -g "$APP_GROUP" "$APP_DIR" "$APP_DIR/build"
BUILD_TMP="$APP_DIR/build/$BINARY_NAME.new.$$"
trap 'rm -f "${BUILD_TMP:-}"' EXIT
get_server "$BUILD_TMP" "$LOCAL_BINARY"
chown "$APP_USER:$APP_GROUP" "$BUILD_TMP"
chmod 0755 "$BUILD_TMP"
mv -f "$BUILD_TMP" "$APP_DIR/build/$BINARY_NAME"
# remember what is installed: cat build/RELEASE in the application folder
printf '%s\n' "$RELEASE_TAG" > "$APP_DIR/build/RELEASE"
chown "$APP_USER:$APP_GROUP" "$APP_DIR/build/RELEASE"

log "Configuring the NetworkManager hotspot profile '$AP_CONNECTION'"
systemctl enable NetworkManager
systemctl start NetworkManager
nmcli device set "$WIFI_IF" managed yes

# new profile starts with autoconnect off so the hotspot cannot take wlan0
# away from the install connection before everything else has succeeded
if ! nmcli connection show "$AP_CONNECTION" >/dev/null 2>&1; then
    nmcli connection add type wifi ifname "$WIFI_IF" \
        con-name "$AP_CONNECTION" ssid "$SSID" connection.autoconnect no
fi

PSK_ARGS=()
if [[ -n "$AP_PASSWORD" ]]; then
    PSK_ARGS=(802-11-wireless-security.psk "$AP_PASSWORD")
fi

nmcli connection modify "$AP_CONNECTION" \
    connection.interface-name "$WIFI_IF" \
    connection.autoconnect-priority 100 \
    802-11-wireless.ssid "$SSID" \
    802-11-wireless.mode ap \
    802-11-wireless-security.key-mgmt wpa-psk \
    802-11-wireless-security.proto rsn \
    802-11-wireless-security.pairwise ccmp \
    802-11-wireless-security.group ccmp \
    802-11-wireless-security.pmf 0 \
    "${PSK_ARGS[@]}" \
    ipv4.method manual \
    ipv4.addresses "$AP_ADDRESS" \
    ipv4.gateway "" \
    ipv4.dns "" \
    ipv6.method ignore
unset AP_PASSWORD POGO_AP_PASSWORD PSK_ARGS || true

log "Installing the dnsmasq configuration"
install -d -m 0755 /etc/dnsmasq.d
install -m 0644 "$HW_DIR/$DNSMASQ_SOURCE" /etc/dnsmasq.d/captive.conf
rm -f /etc/dnsmasq.d/supertext.conf

# add an include only when the main config has none
if ! grep -Eq '^[[:space:]]*conf-dir=/etc/dnsmasq\.d' /etc/dnsmasq.conf; then
    printf '\n# Load local dnsmasq configuration snippets.\nconf-dir=/etc/dnsmasq.d/,*.conf\n' >> /etc/dnsmasq.conf
fi

dnsmasq --test
systemctl enable dnsmasq
systemctl restart dnsmasq

log "Installing the persistent HTTP redirect (port 80 -> $APP_PORT on $WIFI_IF)"
iptables -w -t nat -C PREROUTING -i "$WIFI_IF" -p tcp --dport 80 \
    -j REDIRECT --to-ports "$APP_PORT" 2>/dev/null || \
iptables -w -t nat -A PREROUTING -i "$WIFI_IF" -p tcp --dport 80 \
    -j REDIRECT --to-ports "$APP_PORT"
systemctl enable netfilter-persistent
netfilter-persistent save

log "Preparing the database folder $DATA_DIR"
install -d -o "$APP_USER" -g "$APP_GROUP" -m 0750 "$DATA_DIR"
OLD_DB="$APP_HOME/.config/Supertext/database.db"
if [[ -f "$OLD_DB" && ! -e "$DATA_DIR/database.db" ]]; then
    log "Copying the existing database from $OLD_DB"
    systemctl stop supertext.service 2>/dev/null || true
    install -o "$APP_USER" -g "$APP_GROUP" -m 0600 "$OLD_DB" "$DATA_DIR/database.db"
fi

log "Installing the systemd service"
SERVICE_TMP="$(mktemp)"
trap 'rm -f "${BUILD_TMP:-}" "${SERVICE_TMP:-}"' EXIT
sed \
    -e "s|@APP_USER@|$APP_USER|g" \
    -e "s|@APP_DIR@|$APP_DIR|g" \
    -e "s|@APP_HOME@|$APP_HOME|g" \
    "$HW_DIR/$SERVICE_TEMPLATE" > "$SERVICE_TMP"
install -m 0644 "$SERVICE_TMP" /etc/systemd/system/supertext.service
systemctl daemon-reload
systemctl enable supertext.service

# the service is Type=notify: restart waits until the server reports that it is
# ready and fails if it doesn't, so no fixed sleep is needed before checking
log "Starting and verifying Supertext"
if ! systemctl restart supertext.service; then
    systemctl --no-pager --full status supertext.service || true
    journalctl -u supertext.service -n 60 --no-pager || true
    die "Supertext did not start. See the status and log above."
fi
systemctl --no-pager --full status supertext.service || true
if ! curl -fsS -o /dev/null --max-time 5 "http://127.0.0.1:$APP_PORT/" 2>/dev/null; then
    journalctl -u supertext.service -n 60 --no-pager || true
    die "Supertext started but its home page did not load. $RELEASE_TAG may not have the web pages built in yet."
fi

rm -f "$APP_DIR/build/supertext"

# enable automatic hotspot activation
# may activate profile immediately if wlan0 is available, so run provision
# over ethernet or local console when possible
nmcli connection modify "$AP_CONNECTION" connection.autoconnect yes

cat <<SUMMARY

Provisioning completed.

Hotspot SSID:           $SSID
Hotspot interface:      $WIFI_IF
Hotspot address:        $AP_ADDRESS
Application folder:     $APP_DIR
Application executable: $APP_DIR/build/$BINARY_NAME
Release:                $RELEASE_TAG
Application HTTP port:  $APP_PORT
Hardware repo:          $HW_DIR
Systemd service:        supertext.service

The hotspot profile is set to autoconnect at boot. NetworkManager may start it
right away if $WIFI_IF is not in use, and that would disconnect an SSH session
that is using $WIFI_IF. Reboot from a local console or over Ethernet:
    sudo reboot

After reboot, check:
    nmcli connection show --active
    systemctl is-active dnsmasq supertext netfilter-persistent
    sudo iptables -t nat -S PREROUTING
SUMMARY