#!/bin/bash

# ═══════════════════════════════════════════════════════════════
#       VLESS + XTLS-Reality  +  Telegram MTProto Proxy
#                     AUTO-SETUP
# ═══════════════════════════════════════════════════════════════

set -uo pipefail

# ── Colors ────────────────────────────────────────────────────
if [ -t 1 ]; then
  RED='\033[0;31m'
  GREEN='\033[0;32m'
  YELLOW='\033[1;33m'
  CYAN='\033[0;36m'
  BOLD='\033[1m'
  NC='\033[0m'
else
  RED=''; GREEN=''; YELLOW=''; CYAN=''; BOLD=''; NC=''
fi

# ── Paths & defaults ─────────────────────────────────────────
CONFIG="/usr/local/etc/xray/config.json"
STATE_FILE="/root/.vless-state"
INFO_FILE="/root/vpn-info.txt"
LOG_FILE="/root/setup.log"
XRAY_CMD=""
SELF_PATH="$(realpath "${BASH_SOURCE[0]}" 2>/dev/null || echo "$0")"
DEFAULT_PORT=443
PORT_MIN=47000
PORT_MAX=60000

MTPROTO_BIN="/usr/local/bin/mtproto-proxy"
MTPROTO_PREV_BIN="/usr/local/bin/mtproto-proxy.prev"
MTPROTO_ENV="/etc/mtproto/mtproto.env"
MTPROTO_DIR="/var/lib/mtproto"
MTPROTO_ETC_DIR="/etc/mtproto"
MTPROTO_SECRET_FILE="${MTPROTO_DIR}/proxy-secret"
MTPROTO_CONFIG_FILE="${MTPROTO_DIR}/proxy-multi.conf"
MTPROTO_SERVICE="/etc/systemd/system/mtproto-proxy.service"
MTPROTO_UPDATE_SCRIPT="/usr/local/sbin/mtproto-update-config"
MTPROTO_UPDATE_SERVICE="/etc/systemd/system/mtproto-config-update.service"
MTPROTO_UPDATE_TIMER="/etc/systemd/system/mtproto-config-update.timer"
MTPROTO_INFO_FILE="/root/mtproto-info.txt"
MTPROTO_USER="mtproxy"
MTPROTO_REPO="https://github.com/TelegramMessenger/MTProxy.git"
MTPROTO_DEFAULT_PORT=8443
MTPROTO_PORT_SCAN_END=9000
MTPROTO_STATS_DEFAULT_PORT=8888
MTPROTO_DEFAULT_DOMAIN="www.cloudflare.com"
MTPROTO_PROXY_SECRET_URL="https://core.telegram.org/getProxySecret"
MTPROTO_PROXY_CONFIG_URL="https://core.telegram.org/getProxyConfig"

LOGROTATE_FILE="/etc/logrotate.d/vpn-mtproto-setup"
JOURNALD_DROPIN="/etc/systemd/journald.conf.d/50-vpn-mtproto.conf"

# ── Variables (filled at runtime) ─────────────────────────────
SERVER_IP=""
PORT=""
UUID=""
TARGET=""
PRIVATE_KEY=""
PUBLIC_KEY=""
SHORT_ID=""

MTPROTO_PORT=""
MTPROTO_STATS_PORT=""
MTPROTO_SECRET=""
MTPROTO_FAKE_TLS=""
MTPROTO_DOMAIN=""
MTPROTO_WORKERS=""
MTPROTO_PROXY_TAG=""

TEMP_DIRS=()

# ══════════════════════════════════════════════════════════════
#   TRAPS, LOGGING & SMALL HELPERS
# ══════════════════════════════════════════════════════════════

cleanup_temp_dirs() {
  local d
  for d in "${TEMP_DIRS[@]:-}"; do
    case "$d" in
      /tmp/*|/run/*) rm -rf -- "$d" 2>/dev/null || true ;;
      *) rm -f -- "$d" 2>/dev/null || true ;;
    esac
  done
  rm -rf /tmp/mtproto-build.* /tmp/vpn-keys-backup.* /tmp/vpn-port-backup.* 2>/dev/null || true
  rm -f /usr/local/bin/.mtproto-proxy.* /etc/mtproto/.* /etc/mtproto/mtproto.env.tmp.* \
    /etc/systemd/system/.mtproto* /usr/local/sbin/mtproto-update-config.tmp.* \
    /usr/local/etc/xray/.config.* /root/.vless-state.tmp.* /root/vpn-info.txt.tmp.* \
    /root/mtproto-info.txt.tmp.* 2>/dev/null || true
}

register_temp_dir() {
  [ -n "${1:-}" ] && TEMP_DIRS+=("$1")
}

log() {
  [ -d "$(dirname "$LOG_FILE")" ] || return 0
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE" 2>/dev/null || true
}

ensure_log_file() {
  touch "$LOG_FILE" 2>/dev/null || true
  chmod 600 "$LOG_FILE" 2>/dev/null || true
  chown root:root "$LOG_FILE" 2>/dev/null || true
}

ok()   { echo -e "${GREEN}  ✓ $*${NC}"; }
warn() { echo -e "${YELLOW}  ⚠ $*${NC}"; }
err()  { echo -e "${RED}  ✗ $*${NC}" >&2; }

confirm_no() {
  local prompt="${1:-Continue?}" ans
  read -rp "$(echo -e "${YELLOW}${prompt} [y/N]: ${NC}")" ans || return 1
  [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]
}

confirm_yes() {
  local prompt="${1:-Continue?}" ans
  read -rp "$(echo -e "${YELLOW}${prompt} [Y/n]: ${NC}")" ans || return 1
  [[ -z "$ans" || "${ans,,}" == "y" || "${ans,,}" == "yes" ]]
}

pause() {
  read -rp "$(echo -e "${CYAN}Press Enter to continue...${NC}")" _ || true
}

require_root_and_os() {
  if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    echo -e "${RED}Run as root: sudo bash $(basename "$0")${NC}"
    exit 1
  fi
  if [ ! -f /etc/debian_version ] && ! grep -Eq '^(ID|ID_LIKE)=.*(debian|ubuntu)' /etc/os-release 2>/dev/null; then
    echo -e "${RED}Only Debian / Ubuntu are supported.${NC}"
    exit 1
  fi
  if ! command -v systemctl >/dev/null 2>&1; then
    echo -e "${RED}systemd is required.${NC}"
    exit 1
  fi
  if ! command -v apt-get >/dev/null 2>&1; then
    echo -e "${RED}apt-get is required (Debian / Ubuntu).${NC}"
    exit 1
  fi
  ensure_log_file
  if grep -q 'PRIVATE_KEY=' "$LOG_FILE" 2>/dev/null; then
    : > "$LOG_FILE"
  fi
}

harden_existing_files() {
  [ -f "$CONFIG" ] && chmod 600 "$CONFIG" 2>/dev/null || true
  [ -f "$STATE_FILE" ] && chmod 600 "$STATE_FILE" 2>/dev/null || true
  [ -f "$INFO_FILE" ] && chmod 600 "$INFO_FILE" 2>/dev/null || true
  [ -f "$MTPROTO_ENV" ] && chmod 600 "$MTPROTO_ENV" 2>/dev/null || true
  [ -f "$MTPROTO_INFO_FILE" ] && chmod 600 "$MTPROTO_INFO_FILE" 2>/dev/null || true
  [ -f "$MTPROTO_SERVICE" ] && chmod 600 "$MTPROTO_SERVICE" 2>/dev/null || true
  if [ -f "$MTPROTO_SECRET_FILE" ] || [ -f "$MTPROTO_CONFIG_FILE" ]; then
    if getent group "$MTPROTO_USER" >/dev/null 2>&1; then
      [ -f "$MTPROTO_SECRET_FILE" ] && chown root:"$MTPROTO_USER" "$MTPROTO_SECRET_FILE" 2>/dev/null || true
      [ -f "$MTPROTO_CONFIG_FILE" ] && chown root:"$MTPROTO_USER" "$MTPROTO_CONFIG_FILE" 2>/dev/null || true
    fi
    [ -f "$MTPROTO_SECRET_FILE" ] && chmod 640 "$MTPROTO_SECRET_FILE" 2>/dev/null || true
    [ -f "$MTPROTO_CONFIG_FILE" ] && chmod 640 "$MTPROTO_CONFIG_FILE" 2>/dev/null || true
  fi
}

# ══════════════════════════════════════════════════════════════
#   NETWORK, PORTS & SERVICE HELPERS
# ══════════════════════════════════════════════════════════════

get_public_ip() {
  local ip url
  for url in https://api.ipify.org https://ifconfig.me https://icanhazip.com; do
    ip="$(curl -4 -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      echo "$ip"
      return 0
    fi
  done
  echo ""
  return 1
}

ensure_server_ip() {
  if [ -z "${SERVER_IP:-}" ]; then
    SERVER_IP="$(get_public_ip)" || SERVER_IP=""
  fi
  [ -n "$SERVER_IP" ]
}

is_valid_port() {
  local p="${1:-}"
  [[ "$p" =~ ^[0-9]+$ ]] && [ "$p" -ge 1 ] && [ "$p" -le 65535 ]
}

is_valid_mtproto_port() {
  local p="${1:-}"
  [[ "$p" =~ ^[0-9]+$ ]] && [ "$p" -ge 1024 ] && [ "$p" -le 65535 ]
}

port_is_listening_tcp() {
  local port="${1:-}"
  [ -n "$port" ] || return 1
  if command -v ss >/dev/null 2>&1; then
    ss -H -ltn 2>/dev/null | awk -v p="$port" '{ n=split($4, a, ":"); if (a[n] == p) found=1 } END { exit(found ? 0 : 1) }'
    return $?
  fi
  if command -v netstat >/dev/null 2>&1; then
    netstat -ltn 2>/dev/null | awk -v p="$port" '{ n=split($4, a, ":"); if (a[n] == p) found=1 } END { exit(found ? 0 : 1) }'
    return $?
  fi
  return 1
}

port_is_free_tcp() {
  ! port_is_listening_tcp "$1"
}

port_excluded() {
  local port="$1"; shift
  local x
  for x in "$@"; do
    [ -n "$x" ] && [ "$port" = "$x" ] && return 0
  done
  return 1
}

pick_free_port_in_range() {
  local start="$1" end="$2"; shift 2
  local p
  for ((p=start; p<=end; p++)); do
    if ! port_excluded "$p" "$@" && port_is_free_tcp "$p"; then
      echo "$p"
      return 0
    fi
  done
  return 1
}

random_free_port() {
  local exclude=("$@")
  local attempts=0 p
  while [ "$attempts" -lt 100 ]; do
    p="$(shuf -i "${PORT_MIN}-${PORT_MAX}" -n1 2>/dev/null || echo $((RANDOM % (PORT_MAX - PORT_MIN + 1) + PORT_MIN)))"
    if ! port_excluded "$p" "${exclude[@]:-}" && port_is_free_tcp "$p"; then
      echo "$p"
      return 0
    fi
    attempts=$((attempts + 1))
  done
  return 1
}

service_active() {
  systemctl is-active --quiet "$1" 2>/dev/null
}

service_failed() {
  systemctl is-failed --quiet "$1" 2>/dev/null
}

wait_service_active() {
  local unit="$1" secs="${2:-15}" i
  for ((i=1; i<=secs; i++)); do
    service_active "$unit" && return 0
    sleep 1
  done
  return 1
}

wait_service_inactive() {
  local unit="$1" secs="${2:-15}" i
  for ((i=1; i<=secs; i++)); do
    service_active "$unit" || return 0
    sleep 1
  done
  return 1
}

wait_port_listening() {
  local port="$1" secs="${2:-15}" i
  for ((i=1; i<=secs; i++)); do
    port_is_listening_tcp "$port" && return 0
    sleep 1
  done
  return 1
}

# ══════════════════════════════════════════════════════════════
#   LOG LIMITS & SHARED HARDENING
# ══════════════════════════════════════════════════════════════

setup_log_limits() {
  echo -e "${YELLOW}▶ Configuring log limits...${NC}"
  mkdir -p "$(dirname "$JOURNALD_DROPIN")"
  cat > "$JOURNALD_DROPIN" <<'EOF'
[Journal]
SystemMaxUse=100M
SystemKeepFree=200M
SystemMaxFileSize=20M
MaxRetentionSec=14day
MaxFileSec=1day
RuntimeMaxUse=20M
EOF
  chmod 644 "$JOURNALD_DROPIN"

  mkdir -p "$(dirname "$LOGROTATE_FILE")"
  cat > "$LOGROTATE_FILE" <<'EOF'
/root/setup.log {
    su root root
    size 1M
    rotate 3
    compress
    missingok
    notifempty
    copytruncate
    maxage 14
}
EOF
  chmod 644 "$LOGROTATE_FILE"
  ensure_log_file
  if [ -f "$LOG_FILE" ]; then
    local log_size
    log_size="$(stat -c '%s' "$LOG_FILE" 2>/dev/null || echo 0)"
    if [[ "$log_size" =~ ^[0-9]+$ ]] && [ "$log_size" -gt 5242880 ]; then
      : > "$LOG_FILE"
      chmod 600 "$LOG_FILE"
    fi
  fi

  systemctl try-restart systemd-journald >/dev/null 2>&1 || true
  journalctl --vacuum-size=100M >/dev/null 2>&1 || true
  ok "journald limited (100M / 14 days), setup.log rotated (1M x 3)"
}

cleanup_shared_hardening() {
  if [ -f /etc/sysctl.conf ]; then
    sed -i '/# --- vless-setup-start ---/,/# --- vless-setup-end ---/d' /etc/sysctl.conf
    sysctl -p >/dev/null 2>&1 || true
  fi
  rm -f /etc/fail2ban/jail.local
  systemctl restart fail2ban >/dev/null 2>&1 || true
  rm -f "$LOGROTATE_FILE" "$JOURNALD_DROPIN"
  systemctl try-restart systemd-journald >/dev/null 2>&1 || true
}

# ══════════════════════════════════════════════════════════════
#   PACKAGES, FIREWALL & KERNEL
# ══════════════════════════════════════════════════════════════

ensure_packages() {
  echo -e "${YELLOW}▶ Installing packages...${NC}"
  if ! apt-get update -qq >> "$LOG_FILE" 2>&1; then
    err "apt-get update failed. Check ${LOG_FILE}"
    return 1
  fi
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    curl unzip openssl netcat-openbsd qrencode ufw fail2ban jq \
    unattended-upgrades ca-certificates python3 logrotate \
    git build-essential libssl-dev zlib1g-dev iproute2 >> "$LOG_FILE" 2>&1; then
    err "Package installation failed. Check ${LOG_FILE}"
    return 1
  fi
  ok "Packages installed"
}

ensure_mtproto_packages() {
  local missing=0
  command -v git >/dev/null 2>&1 || missing=1
  command -v make >/dev/null 2>&1 || missing=1
  command -v gcc >/dev/null 2>&1 || missing=1
  dpkg -s libssl-dev >/dev/null 2>&1 || missing=1
  dpkg -s zlib1g-dev >/dev/null 2>&1 || missing=1
  command -v curl >/dev/null 2>&1 || missing=1
  command -v openssl >/dev/null 2>&1 || missing=1
  [ "$missing" -eq 0 ] && return 0

  echo -e "${YELLOW}▶ Installing MTProxy build dependencies...${NC}"
  if ! apt-get update -qq >> "$LOG_FILE" 2>&1; then
    err "apt-get update failed. Check ${LOG_FILE}"
    return 1
  fi
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    git build-essential libssl-dev zlib1g-dev curl openssl ca-certificates >> "$LOG_FILE" 2>&1; then
    err "Build dependency installation failed. Check ${LOG_FILE}"
    return 1
  fi
  ok "Build dependencies installed"
}

ufw_rule_exists() {
  local port="$1" comment="$2"
  ufw status 2>/dev/null | awk -v p="$port" -v c="$comment" '
    $1 == p "/tcp" && index($0, c) { found=1 }
    END { exit(found ? 0 : 1) }
  '
}

setup_ufw_base() {
  command -v ufw >/dev/null 2>&1 || { err "ufw is not installed"; return 1; }
  [ -f /etc/default/ufw ] && sed -i 's/^IPV6=no/IPV6=yes/' /etc/default/ufw
  ufw default deny incoming  >/dev/null 2>&1 || true
  ufw default allow outgoing >/dev/null 2>&1 || true
  ufw allow 22/tcp comment 'SSH' >/dev/null 2>&1 || true
}

ufw_allow_tcp() {
  local port="$1" comment="$2"
  if [ -z "$port" ] || [ -z "$comment" ]; then
    return 1
  fi
  if ! ufw_rule_exists "$port" "$comment"; then
    if ! ufw allow "${port}/tcp" comment "$comment" >/dev/null 2>&1; then
      err "Failed to add UFW rule for ${port}/tcp (${comment})"
      return 1
    fi
  fi
  return 0
}

ufw_enable() {
  if ! ufw --force enable >/dev/null 2>&1; then
    err "Failed to enable UFW"
    return 1
  fi
  return 0
}

ufw_cleanup_comment() {
  local comment="$1" keep="${2:-}" spec port
  if ! command -v ufw >/dev/null 2>&1; then
    return 0
  fi
  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    port="${spec%%/*}"
    [ -n "$keep" ] && [ "$port" = "$keep" ] && continue
    ufw delete allow "$spec" >/dev/null 2>&1 || ufw delete allow "${port}/tcp" >/dev/null 2>&1 || true
  done < <(ufw status 2>/dev/null | awk -v c="$comment" 'index($0, c) { print $1 }')
}

setup_ufw() {
  local vpn_port="$1"
  echo -e "${YELLOW}▶ Configuring UFW...${NC}"
  setup_ufw_base || return 1
  ufw_allow_tcp "$vpn_port" 'VLESS-Reality' || return 1
  ufw_enable || return 1
  ok "UFW active (SSH: 22, VPN TCP: ${vpn_port})"
}

setup_mtproto_firewall() {
  local port="$1"
  setup_ufw_base || return 1
  ufw_allow_tcp "$port" 'MTProto' || return 1
  ufw_enable || return 1
  ufw_cleanup_comment 'MTProto' "$port"
  ok "UFW allows MTProto TCP: ${port}"
}

setup_fail2ban() {
  echo -e "${YELLOW}▶ Configuring Fail2Ban...${NC}"
  mkdir -p /etc/fail2ban
  cat > /etc/fail2ban/jail.local <<'EOF'
[DEFAULT]
bantime  = 3600
findtime = 600
maxretry = 3
ignoreip = 127.0.0.1/8

[sshd]
enabled  = true
port     = 22
logpath  = %(sshd_log)s
backend  = systemd
maxretry = 3
bantime  = 86400
EOF
  systemctl enable fail2ban  >/dev/null 2>&1 || true
  systemctl restart fail2ban >/dev/null 2>&1 || true
  ok "Fail2Ban configured"
}

setup_auto_updates() {
  echo -e "${YELLOW}▶ Enabling automatic security updates...${NC}"
  cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
  ok "Automatic security updates enabled"
}

setup_sysctl() {
  echo -e "${YELLOW}▶ Applying kernel tuning...${NC}"
  sed -i '/# --- vless-setup-start ---/,/# --- vless-setup-end ---/d' /etc/sysctl.conf
  cat >> /etc/sysctl.conf <<'EOF'

# --- vless-setup-start ---
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_max_syn_backlog = 4096
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_tw_reuse = 1
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
# --- vless-setup-end ---
EOF
  sysctl -p >/dev/null 2>&1 || true
  ok "Kernel hardening + BBR applied"
}

# ══════════════════════════════════════════════════════════════
#   VPN: STATE, JSON, INSTALL & MANAGEMENT
# ══════════════════════════════════════════════════════════════

xray_installed() {
  command -v xray >/dev/null 2>&1 || [ -x "/usr/local/bin/xray" ]
}

refresh_xray_cmd() {
  XRAY_CMD="$(command -v xray 2>/dev/null || echo /usr/local/bin/xray)"
}

json_val() {
  local jpath="$1"
  [ -f "$CONFIG" ] || return 1
  if command -v jq >/dev/null 2>&1; then
    jq -r "(${jpath}) // empty" "$CONFIG" 2>/dev/null
  elif command -v python3 >/dev/null 2>&1; then
    CONFIG="$CONFIG" JPATH="$jpath" python3 - <<'PY' 2>/dev/null
import json, os, re
with open(os.environ["CONFIG"]) as f:
    d = json.load(f)
ref = d
for name, idx in re.findall(r'\.([A-Za-z0-9_]+)|\[(\d+)\]', os.environ["JPATH"]):
    ref = ref[int(idx)] if idx else ref[name]
if ref is not None:
    print(ref)
PY
  else
    return 1
  fi
}

state_value() {
  local key="$1" file="${2:-$STATE_FILE}"
  [ -r "$file" ] || return 1
  awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$file" 2>/dev/null
}

load_state() {
  [ -f "$STATE_FILE" ] || return 1
  PORT="$(state_value PORT || true)"
  UUID="$(state_value UUID || true)"
  TARGET="$(state_value TARGET || true)"
  PRIVATE_KEY="$(state_value PRIVATE_KEY || true)"
  PUBLIC_KEY="$(state_value PUBLIC_KEY || true)"
  SHORT_ID="$(state_value SHORT_ID || true)"
  return 0
}

save_state() {
  local tmp="${STATE_FILE}.tmp.$$"
  [ -n "${PORT:-}" ] || return 1
  ( umask 077; cat > "$tmp" <<EOF
PORT=${PORT}
UUID=${UUID}
TARGET=${TARGET}
PRIVATE_KEY=${PRIVATE_KEY}
PUBLIC_KEY=${PUBLIC_KEY}
SHORT_ID=${SHORT_ID}
EOF
  ) || { rm -f "$tmp"; return 1; }
  chmod 600 "$tmp"
  chown root:root "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$STATE_FILE"
}

vpn_saved_port() {
  local p=""
  p="$(state_value PORT || true)"
  if ! is_valid_port "$p" && [ -f "$CONFIG" ]; then
    p="$(json_val '.inbounds[0].port' || true)"
  fi
  echo "$p"
}

vpn_present() {
  [ -f "$CONFIG" ] || [ -f "$STATE_FILE" ] || xray_installed
}

vpn_config_test() {
  [ -f "$CONFIG" ] || return 1
  refresh_xray_cmd
  [ -x "$XRAY_CMD" ] || return 1
  if "$XRAY_CMD" run -test -config "$CONFIG" >/dev/null 2>&1; then
    return 0
  fi
  "$XRAY_CMD" -test -config "$CONFIG" >/dev/null 2>&1
}

get_server_info() {
  local refresh_ip="${1:-0}" v s i
  refresh_xray_cmd
  if [ "$refresh_ip" = "1" ] || [ -z "${SERVER_IP:-}" ]; then
    SERVER_IP="$(get_public_ip)" || SERVER_IP=""
  fi

  PORT="$(state_value PORT || true)"
  UUID="$(state_value UUID || true)"
  TARGET="$(state_value TARGET || true)"
  PRIVATE_KEY="$(state_value PRIVATE_KEY || true)"
  PUBLIC_KEY="$(state_value PUBLIC_KEY || true)"
  SHORT_ID="$(state_value SHORT_ID || true)"

  if [ -f "$CONFIG" ]; then
    [ -n "$PORT" ] || PORT="$(json_val '.inbounds[0].port' || true)"
    [ -n "$UUID" ] || UUID="$(json_val '.inbounds[0].settings.clients[0].id' || true)"
    [ -n "$TARGET" ] || TARGET="$(json_val '.inbounds[0].streamSettings.realitySettings.serverNames[0]' || true)"
    [ -n "$PRIVATE_KEY" ] || PRIVATE_KEY="$(json_val '.inbounds[0].streamSettings.realitySettings.privateKey' || true)"
    if [ -z "$SHORT_ID" ]; then
      for i in 0 1 2 3; do
        s="$(json_val ".inbounds[0].streamSettings.realitySettings.shortIds[${i}]" || true)"
        if [ -n "$s" ]; then
          SHORT_ID="$s"
          break
        fi
      done
    fi
  fi

  if [ -z "$PUBLIC_KEY" ] && [ -n "$PRIVATE_KEY" ] && xray_installed; then
    local raw
    raw="$("$XRAY_CMD" x25519 -i "$PRIVATE_KEY" 2>/dev/null || true)"
    v="$(echo "$raw" | tail -1 | awk '{print $NF}' | tr -d '[:space:]')"
    if [ "${#v}" -ge 40 ]; then
      PUBLIC_KEY="$v"
    fi
  fi

  if [ -n "$PORT" ] && [ -n "$UUID" ] && [ -n "$PRIVATE_KEY" ] && [ -n "$TARGET" ] && [ -n "$SHORT_ID" ] && [ -n "$PUBLIC_KEY" ]; then
    save_state >/dev/null 2>&1 || true
  fi
}

make_vpn_link() {
  if [ -z "${SERVER_IP:-}" ]; then
    echo -e "${RED}  ✗ Cannot determine public server IP.${NC}" >&2
    return 1
  fi
  if [ -z "${PORT:-}" ] || ! is_valid_port "$PORT"; then
    echo -e "${RED}  ✗ VPN port is missing or invalid.${NC}" >&2
    return 1
  fi
  if [ -z "${UUID:-}" ]; then
    echo -e "${RED}  ✗ VPN UUID is missing.${NC}" >&2
    return 1
  fi
  if [ -z "${PUBLIC_KEY:-}" ]; then
    echo -e "${RED}  ✗ PUBLIC_KEY is empty — cannot generate link.${NC}" >&2
    echo -e "${RED}    Check ${LOG_FILE} and diagnostics.${NC}" >&2
    return 1
  fi
  if [ -z "${SHORT_ID:-}" ]; then
    echo -e "${RED}  ✗ SHORT_ID is empty — cannot generate link.${NC}" >&2
    return 1
  fi
  if [ -z "${TARGET:-}" ]; then
    echo -e "${RED}  ✗ SNI target is missing — cannot generate link.${NC}" >&2
    return 1
  fi
  echo "vless://${UUID}@${SERVER_IP}:${PORT}?encryption=none&security=reality&sni=${TARGET}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp&flow=xtls-rprx-vision&headerType=none#MyVPN"
}

generate_reality_keys() {
  refresh_xray_cmd
  if [ ! -x "$XRAY_CMD" ]; then
    err "xray binary not found"
    return 1
  fi

  local raw_output line1 line2
  raw_output="$("$XRAY_CMD" x25519 2>&1 || true)"
  line1="$(echo "$raw_output" | head -1)"
  line2="$(echo "$raw_output" | head -2 | tail -1)"
  PRIVATE_KEY="$(echo "$line1" | awk '{print $NF}' | tr -d '[:space:]')"
  PUBLIC_KEY="$(echo "$line2" | awk '{print $NF}' | tr -d '[:space:]')"

  if [ -z "$PRIVATE_KEY" ] || [ "${#PRIVATE_KEY}" -lt 40 ]; then
    err "Private key generation failed"
    return 1
  fi

  if [ -z "$PUBLIC_KEY" ] || [ "${#PUBLIC_KEY}" -lt 40 ]; then
    local derive_out
    derive_out="$("$XRAY_CMD" x25519 -i "$PRIVATE_KEY" 2>&1 || true)"
    PUBLIC_KEY="$(echo "$derive_out" | tail -1 | awk '{print $NF}' | tr -d '[:space:]')"
  fi

  if [ -z "$PUBLIC_KEY" ] || [ "${#PUBLIC_KEY}" -lt 40 ]; then
    err "Public key generation failed"
    return 1
  fi

  ok "Reality keys generated"
  return 0
}

install_xray() {
  echo -e "${YELLOW}▶ Installing Xray-core...${NC}"
  if bash <(curl -fsSL --connect-timeout 10 --max-time 180 https://github.com/XTLS/Xray-install/raw/main/install-release.sh) install >> "$LOG_FILE" 2>&1; then
    refresh_xray_cmd
    if xray_installed; then
      local ver
      ver="$("$XRAY_CMD" version 2>/dev/null | head -1 || true)"
      ok "Xray installed (${ver})"
      return 0
    fi
  fi
  err "Xray install failed. Check ${LOG_FILE}"
  return 1
}

pick_target() {
  echo -e "${YELLOW}▶ Selecting SNI target...${NC}"
  local targets=(
    "gateway.icloud.com"
    "swcdn.apple.com"
    "dl.google.com"
    "addons.mozilla.org"
    "packages.microsoft.com"
    "cdn.steamstatic.com"
    "updates.cdn-apple.com"
  )
  TARGET=""
  local t
  for t in "${targets[@]}"; do
    if nc -z -w3 "$t" 443 >/dev/null 2>&1; then
      TARGET="$t"
      break
    fi
  done
  [ -n "$TARGET" ] || TARGET="gateway.icloud.com"
  ok "SNI target: ${TARGET}"
}

write_xray_config() {
  local port="$1" uuid="$2" target="$3" privkey="$4" sid="$5"
  local sid2 sid3 tmp
  sid2="$(openssl rand -hex 8)"
  sid3="$(openssl rand -hex 4)"

  mkdir -p "$(dirname "$CONFIG")"
  tmp="$(mktemp "$(dirname "$CONFIG")/.config.XXXXXX")" || return 1
  cat > "$tmp" <<EOF
{
  "log": {
    "loglevel": "warning",
    "access": "none"
  },
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": ${port},
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "${uuid}",
            "flow": "xtls-rprx-vision"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "${target}:443",
          "serverNames": [
            "${target}"
          ],
          "privateKey": "${privkey}",
          "shortIds": [
            "${sid}",
            "${sid2}",
            "${sid3}",
            ""
          ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ]
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct"
    },
    {
      "protocol": "blackhole",
      "tag": "block"
    }
  ],
  "routing": {
    "domainStrategy": "IPIfNonMatch",
    "rules": [
      {
        "type": "field",
        "ip": [
          "geoip:private"
        ],
        "outboundTag": "block"
      },
      {
        "type": "field",
        "protocol": [
          "bittorrent"
        ],
        "outboundTag": "block"
      }
    ]
  }
}
EOF
  chmod 600 "$tmp"
  chown root:root "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$CONFIG"
}

setup_xray_service() {
  mkdir -p /etc/systemd/system/xray.service.d
  cat > /etc/systemd/system/xray.service.d/override.conf <<'EOF'
[Unit]
Wants=network-online.target
After=network-online.target

[Service]
User=root
Restart=always
RestartSec=5
LimitNOFILE=65535
EOF
  systemctl daemon-reload
}

save_info_file() {
  local link="$1" tmp="${INFO_FILE}.tmp.$$"
  ( umask 077; cat > "$tmp" <<EOF
════════════════════════════════════════════════════════
  VLESS + XTLS-Reality — connection details
════════════════════════════════════════════════════════

Server IP    : ${SERVER_IP}
VPN Port     : ${PORT}
UUID         : ${UUID}
Public Key   : ${PUBLIC_KEY}
Short ID     : ${SHORT_ID}
SNI Target   : ${TARGET}
Fingerprint  : chrome
Flow         : xtls-rprx-vision
Connections  : unlimited

IMPORT LINK:
${link}

════════════════════════════════════════════════════════
Generated : $(date '+%Y-%m-%d %H:%M:%S %Z')
Manage    : bash ${SELF_PATH}
════════════════════════════════════════════════════════
EOF
  ) || { rm -f "$tmp"; return 1; }
  chmod 600 "$tmp"
  chown root:root "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$INFO_FILE"
}

print_vpn_result() {
  local link="$1"
  echo ""
  echo -e "${CYAN}╔═══════════════════════════════════════════════════╗${NC}"
  echo -e "${CYAN}║            VPN READY — CONNECTION LINK            ║${NC}"
  echo -e "${CYAN}╚═══════════════════════════════════════════════════╝${NC}"
  echo ""
  echo -e "  ${BOLD}Server${NC}     : ${SERVER_IP}"
  echo -e "  ${BOLD}Port${NC}       : ${PORT}"
  echo -e "  ${BOLD}SNI${NC}        : ${TARGET}"
  echo -e "  ${BOLD}Public Key${NC} : ${PUBLIC_KEY}"
  echo -e "  ${BOLD}Short ID${NC}   : ${SHORT_ID}"
  echo ""
  echo -e "${BOLD}${GREEN}${link}${NC}"
  echo ""
  if command -v qrencode >/dev/null 2>&1; then
    echo -e "${YELLOW}══════════ QR CODE ══════════${NC}"
    qrencode -t ANSIUTF8 -m 2 "$link" 2>/dev/null || true
    echo -e "${YELLOW}═════════════════════════════${NC}"
    echo ""
  fi
  echo -e "${CYAN}Details : ${BOLD}${INFO_FILE}${NC}"
  echo -e "${CYAN}Log     : ${BOLD}${LOG_FILE}${NC}"
  echo ""
}

vpn_wait_ready() {
  local p="$1"
  wait_service_active xray 15 || return 1
  [ -z "$p" ] && return 0
  wait_port_listening "$p" 15 || return 1
  return 0
}

vpn_pick_install_port() {
  local mtp_port="${1:-}" mtp_stats="${2:-}" p
  if ! port_excluded "$DEFAULT_PORT" "$mtp_port" "$mtp_stats" && port_is_free_tcp "$DEFAULT_PORT"; then
    echo "$DEFAULT_PORT"
    return 0
  fi
  p="$(pick_free_port_in_range "$PORT_MIN" "$PORT_MAX" "$mtp_port" "$mtp_stats" || true)"
  if [ -z "$p" ]; then
    p="$(random_free_port "$mtp_port" "$mtp_stats" || true)"
  fi
  echo "${p:-$((RANDOM % 1000 + 20000))}"
}

install_vpn() {
  local mtp_port mtp_stats
  echo ""
  echo -e "${CYAN}╔═══════════════════════════════════════════════════╗${NC}"
  echo -e "${CYAN}║       Installing + Starting VLESS Reality         ║${NC}"
  echo -e "${CYAN}╚═══════════════════════════════════════════════════╝${NC}"

  ensure_packages || return 1
  setup_log_limits >/dev/null || true

  ensure_server_ip || { err "Cannot determine server public IP."; return 1; }

  mtp_port="$(mtproto_saved_port || true)"
  mtp_stats="$(mtproto_saved_stats_port || true)"

  PORT="$(vpn_pick_install_port "$mtp_port" "$mtp_stats")"
  if [ "$PORT" != "443" ]; then
    warn "Port 443 is busy/conflicting; VPN will use port ${PORT}"
  fi

  echo -e "${GREEN}  ▸ Server IP  : ${SERVER_IP}${NC}"
  echo -e "${GREEN}  ▸ VPN port   : ${PORT}${NC}"

  setup_ufw "$PORT" || return 1
  setup_fail2ban || true
  setup_auto_updates || true
  setup_sysctl || true
  install_xray || return 1

  echo -e "${YELLOW}▶ Generating Reality keys...${NC}"
  generate_reality_keys || return 1

  refresh_xray_cmd
  UUID="$("$XRAY_CMD" uuid 2>/dev/null | tr -d '[:space:]' || true)"
  if [ -z "$UUID" ]; then
    err "UUID generation failed"
    return 1
  fi
  SHORT_ID="$(openssl rand -hex 8)"
  pick_target

  write_xray_config "$PORT" "$UUID" "$TARGET" "$PRIVATE_KEY" "$SHORT_ID" || return 1
  setup_xray_service
  save_state || return 1

  ufw_cleanup_comment 'VLESS-Reality' "$PORT"

  echo -e "${YELLOW}▶ Starting Xray...${NC}"
  systemctl enable xray >/dev/null 2>&1 || true
  systemctl restart xray || { err "Failed to restart Xray"; return 1; }

  if ! vpn_wait_ready "$PORT"; then
    err "Xray did not become ready on port ${PORT}"
    journalctl -u xray -n 30 --no-pager -o cat 2>/dev/null || true
    return 1
  fi
  ok "Xray is running on port ${PORT}"

  local link
  link="$(make_vpn_link)" || return 1
  save_info_file "$link"
  print_vpn_result "$link"
  log "VPN INSTALL OK ip=${SERVER_IP} port=${PORT}"
  return 0
}

vpn_repair_config() {
  local old_public="$PUBLIC_KEY"
  echo -e "${YELLOW}▶ Restoring VPN config from saved state...${NC}"
  load_state || { err "VPN state file not found."; return 1; }
  if [ -z "$PORT" ] || ! is_valid_port "$PORT" || [ -z "$UUID" ] || [ -z "$PRIVATE_KEY" ] || [ -z "$TARGET" ] || [ -z "$SHORT_ID" ]; then
    err "VPN state is incomplete; cannot restore without new keys."
    return 1
  fi
  if ! is_valid_port "$PORT"; then
    err "Invalid port in state."
    return 1
  fi
  if port_excluded "$PORT" "$(mtproto_saved_port || true)" "$(mtproto_saved_stats_port || true)"; then
    err "Port ${PORT} conflicts with MTProto."
    return 1
  fi
  if port_is_listening_tcp "$PORT" && ! service_active xray; then
    err "Port ${PORT} is occupied by another process."
    return 1
  fi
  if [ -n "${old_public:-}" ] && [ "${PUBLIC_KEY:-}" = "" ]; then
    PUBLIC_KEY="$old_public"
  fi
  write_xray_config "$PORT" "$UUID" "$TARGET" "$PRIVATE_KEY" "$SHORT_ID" || return 1
  chmod 600 "$CONFIG" 2>/dev/null || true
  setup_xray_service
  save_state
  refresh_xray_cmd
  if [ -z "$PUBLIC_KEY" ]; then
    PUBLIC_KEY="$(load_state >/dev/null 2>&1; state_value PUBLIC_KEY || true)"
  fi
  if ! xray_installed; then
    install_xray || return 1
  fi
  systemctl enable xray >/dev/null 2>&1 || true
  systemctl restart xray || return 1
  if ! vpn_wait_ready "$PORT"; then
    err "Xray failed to start after config restore."
    journalctl -u xray -n 30 --no-pager -o cat 2>/dev/null || true
    return 1
  fi
  setup_ufw "$PORT" >/dev/null 2>&1 || true
  get_server_info 1
  local link
  link="$(make_vpn_link)" || return 1
  save_info_file "$link"
  ok "VPN config restored; keys preserved"
  log "VPN RESTORE OK port=${PORT}"
  return 0
}

vpn_restart() {
  vpn_present || { err "VPN is not installed."; return 1; }
  [ -f "$CONFIG" ] || { err "VPN config is missing (${CONFIG}). Use repair/reinstall."; return 1; }
  local p
  p="$(vpn_saved_port || true)"
  systemctl restart xray || { err "Failed to restart VPN."; return 1; }
  if ! vpn_wait_ready "$p"; then
    err "VPN failed health check after restart."
    journalctl -u xray -n 20 --no-pager -o cat 2>/dev/null || true
    return 1
  fi
  ok "VPN restarted (port ${p:-unknown})"
  log "VPN RESTART OK"
}

vpn_start() {
  vpn_present || { err "VPN is not installed."; return 1; }
  [ -f "$CONFIG" ] || { err "VPN config is missing (${CONFIG})."; return 1; }
  local p
  p="$(vpn_saved_port || true)"
  systemctl start xray || { err "Failed to start VPN."; return 1; }
  if ! vpn_wait_ready "$p"; then
    err "VPN failed health check after start."
    journalctl -u xray -n 20 --no-pager -o cat 2>/dev/null || true
    return 1
  fi
  ok "VPN started (port ${p:-unknown})"
  log "VPN START OK"
}

vpn_stop() {
  vpn_present || { err "VPN is not installed."; return 1; }
  systemctl stop xray || { err "Failed to stop VPN."; return 1; }
  wait_service_inactive xray 15 || { err "VPN is still active."; return 1; }
  ok "VPN stopped"
  log "VPN STOP OK"
}

vpn_status_show() {
  echo ""
  echo -e "${CYAN}── VPN status ───────────────────────────────────${NC}"
  if ! vpn_present; then
    warn "VPN: not installed"
    return 0
  fi
  refresh_xray_cmd
  local p state
  p="$(vpn_saved_port || true)"
  if service_active xray; then
    state="${GREEN}active${NC}"
  elif service_failed xray; then
    state="${RED}failed${NC}"
  else
    state="${RED}inactive${NC}"
  fi
  echo -e "  Service : ${state}"
  echo -e "  Enabled : $(systemctl is-enabled xray 2>/dev/null || echo unknown)"
  echo -e "  Binary  : $([ -x "$XRAY_CMD" ] && echo "$XRAY_CMD" || echo 'MISSING')"
  echo -e "  Config  : $([ -f "$CONFIG" ] && echo "$CONFIG" || echo 'MISSING')"
  echo -e "  Port    : ${p:-unknown} $([ -n "$p" ] && port_is_listening_tcp "$p" && echo '(listening)' || echo '(not listening)')"
  if [ -f "$CONFIG" ]; then
    if vpn_config_test; then
      echo -e "  Config test : ${GREEN}OK${NC}"
    else
      echo -e "  Config test : ${RED}FAILED${NC}"
    fi
  fi
  echo ""
}

vpn_regenerate_keys() {
  vpn_present || { err "VPN is not installed."; return 1; }
  [ -f "$CONFIG" ] || { err "VPN config is missing."; return 1; }
  echo -e "${YELLOW}This will generate a new UUID + Reality keys.${NC}"
  echo -e "${YELLOW}All VPN clients will need the new link.${NC}"
  confirm_no "Continue?" || { echo "Cancelled."; return 0; }

  get_server_info 1
  if [ -z "$PORT" ] || [ -z "$TARGET" ]; then
    err "Cannot read current VPN settings."
    return 1
  fi
  refresh_xray_cmd
  generate_reality_keys || return 1
  UUID="$("$XRAY_CMD" uuid 2>/dev/null | tr -d '[:space:]' || true)"
  [ -n "$UUID" ] || { err "UUID generation failed."; return 1; }
  SHORT_ID="$(openssl rand -hex 8)"

  local backup_dir
  backup_dir="$(mktemp -d /tmp/vpn-keys-backup.XXXXXX)"
  register_temp_dir "$backup_dir"
  cp -p "$CONFIG" "$backup_dir/config.json" 2>/dev/null || true
  cp -p "$STATE_FILE" "$backup_dir/state" 2>/dev/null || true

  write_xray_config "$PORT" "$UUID" "$TARGET" "$PRIVATE_KEY" "$SHORT_ID" || return 1
  save_state || return 1
  systemctl restart xray || { err "Failed to restart VPN."; return 1; }

  if ! vpn_wait_ready "$PORT"; then
    err "Xray failed to start with new keys; rolling back."
    cp -p "$backup_dir/config.json" "$CONFIG" 2>/dev/null || true
    cp -p "$backup_dir/state" "$STATE_FILE" 2>/dev/null || true
    systemctl restart xray >/dev/null 2>&1 || true
    return 1
  fi

  get_server_info 0
  local link
  link="$(make_vpn_link)" || return 1
  save_info_file "$link"
  print_vpn_result "$link"
  ok "VPN keys regenerated"
  log "VPN KEYS REGENERATED port=${PORT}"
}

vpn_change_port() {
  vpn_present || { err "VPN is not installed."; return 1; }
  [ -f "$CONFIG" ] || { err "VPN config is missing."; return 1; }
  get_server_info 0
  local old_port="$PORT" new_port
  read -rp "$(echo -e "${YELLOW}New VPN port [${old_port:-443}]: ${NC}")" new_port || return 1
  new_port="${new_port:-$old_port}"
  if ! is_valid_port "$new_port"; then
    err "Invalid port."
    return 1
  fi
  if [ "$new_port" = "$old_port" ]; then
    echo "Port unchanged."
    return 0
  fi
  if port_excluded "$new_port" "$(mtproto_saved_port || true)" "$(mtproto_saved_stats_port || true)"; then
    err "Port ${new_port} is used by MTProto."
    return 1
  fi
  if port_is_listening_tcp "$new_port"; then
    err "Port ${new_port} is already in use."
    return 1
  fi

  local backup_dir
  backup_dir="$(mktemp -d /tmp/vpn-port-backup.XXXXXX)"
  register_temp_dir "$backup_dir"
  cp -p "$CONFIG" "$backup_dir/config.json"
  cp -p "$STATE_FILE" "$backup_dir/state" 2>/dev/null || true

  PORT="$new_port"
  write_xray_config "$PORT" "$UUID" "$TARGET" "$PRIVATE_KEY" "$SHORT_ID" || return 1
  save_state || return 1
  ufw_allow_tcp "$PORT" 'VLESS-Reality' || true
  systemctl restart xray || { err "Failed to restart VPN."; return 1; }

  if ! vpn_wait_ready "$PORT"; then
    err "VPN failed on port ${PORT}; rolling back to ${old_port}."
    cp -p "$backup_dir/config.json" "$CONFIG" 2>/dev/null || true
    cp -p "$backup_dir/state" "$STATE_FILE" 2>/dev/null || true
    PORT="$old_port"
    ufw_cleanup_comment 'VLESS-Reality' "$old_port" 2>/dev/null || true
    systemctl restart xray >/dev/null 2>&1 || true
    return 1
  fi

  ufw_cleanup_comment 'VLESS-Reality' "$PORT"
  local link
  link="$(make_vpn_link)" || return 1
  save_info_file "$link"
  ok "VPN port changed: ${old_port} → ${PORT}"
  log "VPN PORT CHANGED ${old_port}->${PORT}"
  get_server_info 0
  print_vpn_result "$(make_vpn_link)"
}

# ══════════════════════════════════════════════════════════════
#   MTPROTO: STATE, LINKS, BUILD & SERVICE
# ══════════════════════════════════════════════════════════════

mtproto_env_get() {
  local key="$1" file="${2:-$MTPROTO_ENV}"
  [ -r "$file" ] || return 1
  awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$file" 2>/dev/null
}

mtproto_load_state() {
  MTPROTO_PORT=""
  MTPROTO_STATS_PORT=""
  MTPROTO_SECRET=""
  MTPROTO_FAKE_TLS=""
  MTPROTO_DOMAIN=""
  MTPROTO_WORKERS=""
  MTPROTO_PROXY_TAG=""
  [ -f "$MTPROTO_ENV" ] || return 1
  MTPROTO_PORT="$(mtproto_env_get MTPROTO_PORT || true)"
  MTPROTO_STATS_PORT="$(mtproto_env_get MTPROTO_STATS_PORT || true)"
  MTPROTO_SECRET="$(mtproto_env_get MTPROTO_SECRET || true)"
  MTPROTO_FAKE_TLS="$(mtproto_env_get MTPROTO_FAKE_TLS || true)"
  MTPROTO_DOMAIN="$(mtproto_env_get MTPROTO_DOMAIN || true)"
  MTPROTO_WORKERS="$(mtproto_env_get MTPROTO_WORKERS || true)"
  MTPROTO_PROXY_TAG="$(mtproto_env_get MTPROTO_PROXY_TAG || true)"
  return 0
}

mtproto_validate_secret() {
  [[ "${1:-}" =~ ^[0-9a-fA-F]{32}$ ]]
}

mtproto_validate_domain() {
  local d="${1:-}"
  [ -n "$d" ] && [ "${#d}" -le 253 ] && [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] && [[ "$d" == *.* ]]
}

mtproto_saved_port() {
  mtproto_env_get MTPROTO_PORT 2>/dev/null || true
}

mtproto_saved_stats_port() {
  mtproto_env_get MTPROTO_STATS_PORT 2>/dev/null || true
}

mtproto_save_state() {
  mkdir -p "$MTPROTO_ETC_DIR"
  chmod 700 "$MTPROTO_ETC_DIR" 2>/dev/null || true
  local tmp="${MTPROTO_ENV}.tmp.$$"
  ( umask 077; cat > "$tmp" <<EOF
MTPROTO_PORT=${MTPROTO_PORT}
MTPROTO_STATS_PORT=${MTPROTO_STATS_PORT}
MTPROTO_SECRET=${MTPROTO_SECRET}
MTPROTO_FAKE_TLS=${MTPROTO_FAKE_TLS}
MTPROTO_DOMAIN=${MTPROTO_DOMAIN}
MTPROTO_WORKERS=${MTPROTO_WORKERS}
MTPROTO_PROXY_TAG=${MTPROTO_PROXY_TAG}
EOF
  ) || { rm -f "$tmp"; return 1; }
  chmod 600 "$tmp"
  chown root:root "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$MTPROTO_ENV"
}

mtproto_present() {
  [ -x "$MTPROTO_BIN" ] || [ -f "$MTPROTO_ENV" ] || [ -f "$MTPROTO_SERVICE" ]
}

mtproto_config_ok() {
  [ -s "$MTPROTO_SECRET_FILE" ] || return 1
  local sz
  sz="$(wc -c < "$MTPROTO_SECRET_FILE" 2>/dev/null | tr -d '[:space:]')"
  [[ "$sz" =~ ^[0-9]+$ ]] && [ "$sz" -ge 16 ] || return 1
  [ -s "$MTPROTO_CONFIG_FILE" ] || return 1
  grep -Eq '^[[:space:]]*(default|proxy_for)[[:space:]]' "$MTPROTO_CONFIG_FILE"
}

mtproto_values_valid() {
  mtproto_validate_secret "${MTPROTO_SECRET:-}" || return 1
  is_valid_mtproto_port "${MTPROTO_PORT:-}" || return 1
  is_valid_port "${MTPROTO_STATS_PORT:-}" || return 1
  [ "${MTPROTO_STATS_PORT:-0}" -ge 1024 ] || return 1
  [ "${MTPROTO_STATS_PORT:-0}" != "${MTPROTO_PORT:-0}" ] || return 1
  [[ "${MTPROTO_FAKE_TLS:-0}" =~ ^[01]$ ]] || return 1
  [[ "${MTPROTO_WORKERS:-1}" =~ ^[0-9]+$ ]] || return 1
  [ "${MTPROTO_WORKERS:-1}" -le 64 ] || return 1
  if [ "${MTPROTO_FAKE_TLS:-0}" = "1" ]; then
    mtproto_validate_domain "${MTPROTO_DOMAIN:-}" || return 1
  fi
  if [ -n "${MTPROTO_PROXY_TAG:-}" ]; then
    [[ "$MTPROTO_PROXY_TAG" =~ ^[0-9a-fA-F]{32}$ ]] || return 1
  fi
  return 0
}

mtproto_state_ok() {
  mtproto_load_state || return 1
  mtproto_values_valid
}

mtproto_generate_secret() {
  local s
  s="$(openssl rand -hex 16 2>/dev/null | tr -d '[:space:]')"
  mtproto_validate_secret "$s" || return 1
  echo "$s"
}

mtproto_domain_hex() {
  printf '%s' "$1" | od -An -tx1 | tr -d ' \n'
}

mtproto_make_link_tg() {
  mtproto_load_state || { echo -e "${RED}  ✗ MTProto config is missing.${NC}" >&2; return 1; }
  if ! mtproto_validate_secret "$MTPROTO_SECRET"; then
    echo -e "${RED}  ✗ MTProto secret is missing or invalid.${NC}" >&2
    return 1
  fi
  if ! is_valid_port "$MTPROTO_PORT"; then
    echo -e "${RED}  ✗ MTProto port is missing or invalid.${NC}" >&2
    return 1
  fi
  if [ -z "${SERVER_IP:-}" ]; then
    echo -e "${RED}  ✗ Cannot determine public server IP.${NC}" >&2
    return 1
  fi
  local link_secret
  if [ "${MTPROTO_FAKE_TLS:-0}" = "1" ]; then
    if ! mtproto_validate_domain "$MTPROTO_DOMAIN"; then
      echo -e "${RED}  ✗ Fake TLS domain is missing or invalid.${NC}" >&2
      return 1
    fi
    link_secret="ee${MTPROTO_SECRET}$(mtproto_domain_hex "$MTPROTO_DOMAIN")"
  else
    link_secret="dd${MTPROTO_SECRET}"
  fi
  echo "tg://proxy?server=${SERVER_IP}&port=${MTPROTO_PORT}&secret=${link_secret}"
}

mtproto_make_link_https() {
  local tg
  tg="$(mtproto_make_link_tg 2>/dev/null)" || return 1
  echo "${tg/tg:\/\/proxy/https://t.me/proxy}"
}

mtproto_save_info_file() {
  local tg https mode
  tg="$(mtproto_make_link_tg)" || return 1
  https="$(mtproto_make_link_https)" || return 1
  if [ "${MTPROTO_FAKE_TLS:-0}" = "1" ]; then
    mode="Fake TLS (domain: ${MTPROTO_DOMAIN})"
  else
    mode="Random Padding"
  fi
  local tmp="${MTPROTO_INFO_FILE}.tmp.$$"
  ( umask 077; cat > "$tmp" <<EOF
════════════════════════════════════════════════════════
  Telegram MTProto Proxy — connection details
════════════════════════════════════════════════════════

Server IP   : ${SERVER_IP}
Port        : ${MTPROTO_PORT}
Mode        : ${mode}
Workers     : ${MTPROTO_WORKERS:-1}
Stats URL   : http://127.0.0.1:${MTPROTO_STATS_PORT}/stats (localhost only)

TELEGRAM LINK (tg://):
${tg}

HTTPS LINK:
${https}

Register the proxy with @MTProxybot to get a proxy tag:
https://t.me/MTProxybot
Use menu option 26 (Set MTProxybot tag) to apply the tag.

════════════════════════════════════════════════════════
Generated : $(date '+%Y-%m-%d %H:%M:%S %Z')
Manage    : bash ${SELF_PATH}
════════════════════════════════════════════════════════
EOF
  ) || { rm -f "$tmp"; return 1; }
  chmod 600 "$tmp"
  chown root:root "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$MTPROTO_INFO_FILE"
}

print_mtproto_result() {
  local tg https
  tg="$(mtproto_make_link_tg)" || return 1
  https="$(mtproto_make_link_https)" || return 1
  echo ""
  echo -e "${CYAN}╔═══════════════════════════════════════════════════╗${NC}"
  echo -e "${CYAN}║        TELEGRAM MTPROTO PROXY — READY             ║${NC}"
  echo -e "${CYAN}╚═══════════════════════════════════════════════════╝${NC}"
  echo ""
  echo -e "  ${BOLD}Server${NC} : ${SERVER_IP}"
  echo -e "  ${BOLD}Port${NC}   : ${MTPROTO_PORT}"
  if [ "${MTPROTO_FAKE_TLS:-0}" = "1" ]; then
    echo -e "  ${BOLD}Mode${NC}   : Fake TLS (${MTPROTO_DOMAIN}), workers: 0"
  else
    echo -e "  ${BOLD}Mode${NC}   : Random Padding, workers: ${MTPROTO_WORKERS:-1}"
  fi
  echo ""
  echo -e "${BOLD}${GREEN}${tg}${NC}"
  echo ""
  echo -e "  HTTPS: ${https}"
  echo ""
  if command -v qrencode >/dev/null 2>&1; then
    echo -e "${YELLOW}══════════ QR CODE (tg link) ══════════${NC}"
    qrencode -t ANSIUTF8 -m 2 "$tg" 2>/dev/null || true
    echo -e "${YELLOW}══════════════════════════════════════${NC}"
    echo ""
  fi
  echo -e "${CYAN}Details : ${BOLD}${MTPROTO_INFO_FILE}${NC}"
  echo -e "${CYAN}Logs    : journalctl -u mtproto-proxy -f${NC}"
  echo ""
}

mtproto_ensure_user_dirs() {
  if ! getent group "$MTPROTO_USER" >/dev/null 2>&1; then
    groupadd --system "$MTPROTO_USER" || return 1
  fi
  if ! id -u "$MTPROTO_USER" >/dev/null 2>&1; then
    useradd --system --gid "$MTPROTO_USER" --home-dir "$MTPROTO_DIR" --no-create-home --shell /usr/sbin/nologin "$MTPROTO_USER" || return 1
  fi
  mkdir -p "$MTPROTO_DIR" "$MTPROTO_ETC_DIR" /usr/local/sbin
  chmod 750 "$MTPROTO_DIR"
  chown root:"$MTPROTO_USER" "$MTPROTO_DIR"
  chmod 700 "$MTPROTO_ETC_DIR"
  chown root:root "$MTPROTO_ETC_DIR"
}

mtproto_download_config() {
  mtproto_ensure_user_dirs || return 1
  local tmp_secret tmp_conf sz
  tmp_secret="$(mktemp "$MTPROTO_DIR/.proxy-secret.new.XXXXXX")" || return 1
  tmp_conf="$(mktemp "$MTPROTO_DIR/.proxy-multi.new.XXXXXX")" || { rm -f "$tmp_secret"; return 1; }

  echo -e "${YELLOW}▶ Downloading official Telegram proxy files...${NC}"
  if ! curl -fsSL --connect-timeout 10 --max-time 45 --retry 3 --retry-delay 2 \
    "$MTPROTO_PROXY_SECRET_URL" -o "$tmp_secret" >> "$LOG_FILE" 2>&1; then
    rm -f "$tmp_secret" "$tmp_conf"
    err "Failed to download proxy-secret from Telegram."
    return 1
  fi
  if ! curl -fsSL --connect-timeout 10 --max-time 45 --retry 3 --retry-delay 2 \
    "$MTPROTO_PROXY_CONFIG_URL" -o "$tmp_conf" >> "$LOG_FILE" 2>&1; then
    rm -f "$tmp_secret" "$tmp_conf"
    err "Failed to download proxy-multi.conf from Telegram."
    return 1
  fi

  sz="$(wc -c < "$tmp_secret" 2>/dev/null | tr -d '[:space:]')"
  if ! [[ "$sz" =~ ^[0-9]+$ ]] || [ "$sz" -lt 16 ]; then
    rm -f "$tmp_secret" "$tmp_conf"
    err "Downloaded proxy-secret is empty or invalid."
    return 1
  fi
  if ! grep -Eq '^[[:space:]]*(default|proxy_for)[[:space:]]' "$tmp_conf"; then
    rm -f "$tmp_secret" "$tmp_conf"
    err "Downloaded proxy-multi.conf is invalid."
    return 1
  fi

  chown root:"$MTPROTO_USER" "$tmp_secret" "$tmp_conf" || { rm -f "$tmp_secret" "$tmp_conf"; return 1; }
  chmod 640 "$tmp_secret" "$tmp_conf"
  mv -f "$tmp_secret" "$MTPROTO_SECRET_FILE" || { rm -f "$tmp_secret" "$tmp_conf"; return 1; }
  mv -f "$tmp_conf" "$MTPROTO_CONFIG_FILE" || { rm -f "$tmp_conf"; return 1; }
  ok "Telegram proxy-secret and proxy-multi.conf saved"
}

mtproto_binary_ok() {
  local f="$1" out
  [ -x "$f" ] || return 1
  out="$(timeout 5 "$f" --help 2>&1 || true)"
  [[ "$out" == *"usage:"* ]]
}

mtproto_build_binary() {
  local out_path="$1" build_dir nproc
  if [ "$(uname -m)" != "x86_64" ] && [ "$(uname -m)" != "amd64" ]; then
    err "Official MTProxy requires an x86_64 CPU (current: $(uname -m))."
    return 1
  fi

  build_dir="$(mktemp -d /tmp/mtproto-build.XXXXXX)" || return 1
  register_temp_dir "$build_dir"
  nproc="$(nproc 2>/dev/null || echo 1)"

  echo -e "${YELLOW}▶ Building official MTProxy from source...${NC}"
  if ! GIT_TERMINAL_PROMPT=0 timeout 300 git clone --depth 1 "$MTPROTO_REPO" "$build_dir/src" >> "$LOG_FILE" 2>&1; then
    err "Failed to clone official MTProxy repository. Check ${LOG_FILE}"
    return 1
  fi
  if ! make -C "$build_dir/src" -j"$nproc" >> "$LOG_FILE" 2>&1; then
    err "MTProxy build failed. Check ${LOG_FILE}"
    return 1
  fi
  if [ ! -f "$build_dir/src/objs/bin/mtproto-proxy" ]; then
    err "MTProxy binary was not produced by build."
    return 1
  fi
  if ! mtproto_binary_ok "$build_dir/src/objs/bin/mtproto-proxy"; then
    err "Built MTProxy binary failed validation."
    return 1
  fi
  cp -f "$build_dir/src/objs/bin/mtproto-proxy" "$out_path" || return 1
  chmod 755 "$out_path"
  chown root:root "$out_path" 2>/dev/null || true
  rm -rf "$build_dir"
  ok "Official MTProxy binary built"
}

mtproto_effective_workers() {
  if [ "${MTPROTO_FAKE_TLS:-0}" = "1" ]; then
    echo "0"
  else
    local w="${MTPROTO_WORKERS:-1}"
    if ! [[ "$w" =~ ^[0-9]+$ ]]; then
      w=1
    fi
    echo "$w"
  fi
}

mtproto_write_unit() {
  mtproto_state_ok || { err "Cannot write unit: MTProto state is invalid."; return 1; }
  mkdir -p "$(dirname "$MTPROTO_SERVICE")"
  local exec_line workers tmp
  exec_line="/usr/local/bin/mtproto-proxy -p \${MTPROTO_STATS_PORT} -H \${MTPROTO_PORT} -S \${MTPROTO_SECRET} --http-stats"
  if [ "$MTPROTO_FAKE_TLS" = "1" ]; then
    exec_line="${exec_line} -D \${MTPROTO_DOMAIN}"
  fi
  if [ -n "${MTPROTO_PROXY_TAG:-}" ]; then
    exec_line="${exec_line} -P \${MTPROTO_PROXY_TAG}"
  fi
  workers="$(mtproto_effective_workers)"
  if [ "$workers" -gt 0 ]; then
    exec_line="${exec_line} -M ${workers}"
  fi
  exec_line="${exec_line} --aes-pwd ${MTPROTO_SECRET_FILE} ${MTPROTO_CONFIG_FILE}"

  tmp="$(mktemp "$(dirname "$MTPROTO_SERVICE")/.mtproto.service.XXXXXX")" || return 1
  cat > "$tmp" <<EOF
[Unit]
Description=Telegram MTProto Proxy (official MTProxy)
Documentation=https://github.com/TelegramMessenger/MTProxy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${MTPROTO_USER}
Group=${MTPROTO_USER}
WorkingDirectory=${MTPROTO_DIR}
Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EnvironmentFile=${MTPROTO_ENV}
ExecStart=${exec_line}
Restart=always
RestartSec=3
LimitNOFILE=65535
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
LockPersonality=true
ReadOnlyPaths=${MTPROTO_DIR}

[Install]
WantedBy=multi-user.target
EOF
  chmod 600 "$tmp"
  chown root:root "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$MTPROTO_SERVICE"
}

mtproto_write_update_helper() {
  mkdir -p "$(dirname "$MTPROTO_UPDATE_SCRIPT")"
  local tmp="${MTPROTO_UPDATE_SCRIPT}.tmp.$$"
  cat > "$tmp" <<'EOF'
#!/bin/bash
set -uo pipefail
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
MTPROTO_DIR="/var/lib/mtproto"
MTPROTO_ENV="/etc/mtproto/mtproto.env"
SECRET_FILE="${MTPROTO_DIR}/proxy-secret"
CONF_FILE="${MTPROTO_DIR}/proxy-multi.conf"
SERVICE="mtproto-proxy.service"
URL_SECRET="https://core.telegram.org/getProxySecret"
URL_CONFIG="https://core.telegram.org/getProxyConfig"

cleanup() {
  rm -f "${tmp_secret:-}" "${tmp_conf:-}" 2>/dev/null || true
}
trap cleanup EXIT

mkdir -p "$MTPROTO_DIR" || exit 1
tmp_secret="$(mktemp "$MTPROTO_DIR/.proxy-secret.upd.XXXXXX")" || exit 1
tmp_conf="$(mktemp "$MTPROTO_DIR/.proxy-multi.upd.XXXXXX")" || exit 1

curl -fsSL --connect-timeout 10 --max-time 45 --retry 3 --retry-delay 2 "$URL_SECRET" -o "$tmp_secret" || {
  echo "Failed to download proxy-secret; keeping old files." >&2
  exit 1
}
curl -fsSL --connect-timeout 10 --max-time 45 --retry 3 --retry-delay 2 "$URL_CONFIG" -o "$tmp_conf" || {
  echo "Failed to download proxy-multi.conf; keeping old files." >&2
  exit 1
}

sz="$(wc -c < "$tmp_secret" 2>/dev/null | tr -d '[:space:]')"
if ! [[ "$sz" =~ ^[0-9]+$ ]] || [ "$sz" -lt 16 ]; then
  echo "Downloaded proxy-secret is invalid; keeping old files." >&2
  exit 1
fi
if ! grep -Eq '^[[:space:]]*(default|proxy_for)[[:space:]]' "$tmp_conf"; then
  echo "Downloaded proxy-multi.conf is invalid; keeping old files." >&2
  exit 1
fi

backup_secret=""
backup_conf=""
if [ -f "$SECRET_FILE" ]; then
  backup_secret="${SECRET_FILE}.bak"
  cp -p "$SECRET_FILE" "$backup_secret" || exit 1
fi
if [ -f "$CONF_FILE" ]; then
  backup_conf="${CONF_FILE}.bak"
  cp -p "$CONF_FILE" "$backup_conf" || exit 1
fi

mv -f "$tmp_secret" "$SECRET_FILE" || exit 1
mv -f "$tmp_conf" "$CONF_FILE" || exit 1
chown root:mtproxy "$SECRET_FILE" "$CONF_FILE" 2>/dev/null || true
chmod 640 "$SECRET_FILE" "$CONF_FILE"

if ! systemctl is-active --quiet "$SERVICE"; then
  rm -f "$backup_secret" "$backup_conf"
  echo "Telegram MTProto configuration updated (service is stopped)."
  exit 0
fi

wait_ready() {
  local port stats i
  port="$(awk -F= '$1 == "MTPROTO_PORT" { print $2; exit }' "$MTPROTO_ENV" 2>/dev/null)"
  stats="$(awk -F= '$1 == "MTPROTO_STATS_PORT" { print $2; exit }' "$MTPROTO_ENV" 2>/dev/null)"
  for i in $(seq 1 15); do
    if systemctl is-active --quiet "$SERVICE" && ss -H -ltn 2>/dev/null | awk -v p="$port" '{ n=split($4, a, ":"); if (a[n] == p) found=1 } END { exit(found ? 0 : 1) }'; then
      if [ -n "$stats" ] && curl -fsS --max-time 3 "http://127.0.0.1:${stats}/stats" >/dev/null 2>&1; then
        return 0
      fi
    fi
    sleep 1
  done
  return 1
}

if systemctl restart "$SERVICE" && wait_ready; then
  rm -f "$backup_secret" "$backup_conf"
  echo "Telegram MTProto configuration updated and service restarted."
  exit 0
fi

echo "Service failed after config update; restoring previous files." >&2
if [ -n "$backup_secret" ] && [ -f "$backup_secret" ]; then
  mv -f "$backup_secret" "$SECRET_FILE" || true
  chown root:mtproxy "$SECRET_FILE" 2>/dev/null || true
  chmod 640 "$SECRET_FILE" 2>/dev/null || true
fi
if [ -n "$backup_conf" ] && [ -f "$backup_conf" ]; then
  mv -f "$backup_conf" "$CONF_FILE" || true
  chown root:mtproxy "$CONF_FILE" 2>/dev/null || true
  chmod 640 "$CONF_FILE" 2>/dev/null || true
fi
systemctl restart "$SERVICE" >/dev/null 2>&1 || true
exit 1
EOF
  chmod 755 "$tmp"
  chown root:root "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$MTPROTO_UPDATE_SCRIPT"
}

mtproto_write_update_units() {
  local tmp_s tmp_t
  tmp_s="$(mktemp "$(dirname "$MTPROTO_UPDATE_SERVICE")/.mtproto-update.service.XXXXXX")" || return 1
  cat > "$tmp_s" <<EOF
[Unit]
Description=Update Telegram MTProto proxy configuration files
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${MTPROTO_UPDATE_SCRIPT}
EOF
  chmod 644 "$tmp_s"
  mv -f "$tmp_s" "$MTPROTO_UPDATE_SERVICE"

  tmp_t="$(mktemp "$(dirname "$MTPROTO_UPDATE_TIMER")/.mtproto-update.timer.XXXXXX")" || return 1
  cat > "$tmp_t" <<'EOF'
[Unit]
Description=Daily update of Telegram MTProto proxy configuration

[Timer]
OnCalendar=*-*-* 04:30:00
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
EOF
  chmod 644 "$tmp_t"
  mv -f "$tmp_t" "$MTPROTO_UPDATE_TIMER"

  mtproto_write_update_helper || return 1
  systemctl daemon-reload
  systemctl enable "$MTPROTO_UPDATE_TIMER" >/dev/null 2>&1 || true
  systemctl start "$MTPROTO_UPDATE_TIMER" >/dev/null 2>&1 || true
}

mtproto_stats_ok() {
  local stats="${1:-$MTPROTO_STATS_PORT}" out
  [ -n "$stats" ] || return 1
  out="$(curl -fsS --max-time 3 "http://127.0.0.1:${stats}/stats" 2>/dev/null || true)"
  [ -n "$out" ] && [[ "$out" =~ (config_filename|uptime|active_connections|get_queries) ]]
}

mtproto_wait_ready() {
  local port="$1" stats="$2" i
  for ((i=1; i<=20; i++)); do
    if service_active mtproto-proxy && port_is_listening_tcp "$port"; then
      if [ -z "$stats" ] || mtproto_stats_ok "$stats"; then
        return 0
      fi
    fi
    sleep 1
  done
  return 1
}

mtproto_health_summary() {
  mtproto_state_ok || return 1
  [ -x "$MTPROTO_BIN" ] || return 1
  mtproto_config_ok || return 1
  service_active mtproto-proxy || return 1
  port_is_listening_tcp "$MTPROTO_PORT" || return 1
  mtproto_stats_ok "$MTPROTO_STATS_PORT" || return 1
  return 0
}

mtproto_pick_install_port() {
  local vpn_port="${1:-}" stats_port="${2:-}" p
  if ! port_excluded "$MTPROTO_DEFAULT_PORT" "$vpn_port" "$stats_port" && port_is_free_tcp "$MTPROTO_DEFAULT_PORT"; then
    echo "$MTPROTO_DEFAULT_PORT"
    return 0
  fi
  p="$(pick_free_port_in_range "$((MTPROTO_DEFAULT_PORT + 1))" "$MTPROTO_PORT_SCAN_END" "$vpn_port" "$stats_port" || true)"
  if [ -z "$p" ]; then
    p="$(random_free_port "$vpn_port" "$stats_port" || true)"
  fi
  echo "${p:-$((RANDOM % 1000 + 10000))}"
}

mtproto_pick_stats_port() {
  local client_port="${1:-}" p
  if [ "$MTPROTO_STATS_DEFAULT_PORT" != "$client_port" ] && port_is_free_tcp "$MTPROTO_STATS_DEFAULT_PORT"; then
    echo "$MTPROTO_STATS_DEFAULT_PORT"
    return 0
  fi
  p="$(pick_free_port_in_range "$((MTPROTO_STATS_DEFAULT_PORT + 1))" "$((MTPROTO_STATS_DEFAULT_PORT + 200))" "$client_port" || true)"
  if [ -z "$p" ]; then
    p="$(random_free_port "$client_port" || true)"
  fi
  echo "${p:-$((RANDOM % 1000 + 11000))}"
}

mtproto_restore_install_backups() {
  local old_active="$1" env_backup="$2" bin_backup="$3" unit_backup="$4"
  local had_env="$5" had_bin="$6" had_unit="$7"

  if [ "$had_bin" = "1" ]; then
    if [ -n "$bin_backup" ] && [ -f "$bin_backup" ]; then
      mv -f "$bin_backup" "$MTPROTO_BIN" || true
      chmod 755 "$MTPROTO_BIN" 2>/dev/null || true
    fi
  else
    rm -f "$MTPROTO_BIN" 2>/dev/null || true
  fi

  if [ "$had_env" = "1" ]; then
    if [ -n "$env_backup" ] && [ -f "$env_backup" ]; then
      cp -p "$env_backup" "$MTPROTO_ENV" || true
      chmod 600 "$MTPROTO_ENV" 2>/dev/null || true
    fi
  else
    rm -f "$MTPROTO_ENV" 2>/dev/null || true
  fi

  if [ "$had_unit" = "1" ]; then
    if [ -n "$unit_backup" ] && [ -f "$unit_backup" ]; then
      cp -p "$unit_backup" "$MTPROTO_SERVICE" || true
      chmod 600 "$MTPROTO_SERVICE" 2>/dev/null || true
    fi
  else
    rm -f "$MTPROTO_SERVICE" 2>/dev/null || true
    systemctl disable mtproto-proxy >/dev/null 2>&1 || true
  fi

  systemctl daemon-reload >/dev/null 2>&1 || true
  if [ "$old_active" = "1" ] && [ "$had_unit" = "1" ]; then
    systemctl restart mtproto-proxy >/dev/null 2>&1 || true
  fi
}

install_mtproto() {
  local mode="${1:-fresh}" vpn_port existing_env_backup="" existing_unit_backup="" old_bin_backup=""
  local old_active=0 had_env=0 had_bin=0 had_unit=0
  echo ""
  echo -e "${CYAN}╔═══════════════════════════════════════════════════╗${NC}"
  echo -e "${CYAN}║       Installing + Starting Telegram MTProxy      ║${NC}"
  echo -e "${CYAN}╚═══════════════════════════════════════════════════╝${NC}"

  ensure_mtproto_packages || return 1
  setup_log_limits >/dev/null || true
  ensure_server_ip || { err "Cannot determine server public IP."; return 1; }
  mtproto_ensure_user_dirs || { err "Cannot create MTProto user/directories."; return 1; }

  vpn_port="$(vpn_saved_port || true)"
  old_active=0
  service_active mtproto-proxy && old_active=1

  local have_state=0
  if mtproto_state_ok; then
    have_state=1
  fi

  if [ -f "$MTPROTO_ENV" ]; then
    had_env=1
    existing_env_backup="$(mktemp "$MTPROTO_ETC_DIR/.env.backup.XXXXXX")" || existing_env_backup=""
    if [ -n "$existing_env_backup" ]; then
      register_temp_dir "$existing_env_backup"
      cp -p "$MTPROTO_ENV" "$existing_env_backup" 2>/dev/null || true
    fi
  fi
  if [ -f "$MTPROTO_SERVICE" ]; then
    had_unit=1
    existing_unit_backup="$(mktemp "$MTPROTO_ETC_DIR/.unit.backup.XXXXXX")" || existing_unit_backup=""
    if [ -n "$existing_unit_backup" ]; then
      register_temp_dir "$existing_unit_backup"
      cp -p "$MTPROTO_SERVICE" "$existing_unit_backup" 2>/dev/null || true
    fi
  fi

  if [ "$have_state" = "1" ]; then
    if [ "$mode" != "reinstall" ] && mtproto_present; then
      ok "Existing MTProto configuration preserved"
    else
      ok "Existing MTProto secret and port preserved"
    fi
  else
    MTPROTO_PORT="$(mtproto_pick_install_port "$vpn_port" "")"
    MTPROTO_SECRET="$(mtproto_generate_secret)" || { err "Failed to generate MTProto secret."; return 1; }
    MTPROTO_STATS_PORT="$(mtproto_pick_stats_port "$MTPROTO_PORT")"
    MTPROTO_FAKE_TLS="0"
    MTPROTO_DOMAIN="$MTPROTO_DEFAULT_DOMAIN"
    MTPROTO_WORKERS="1"
    MTPROTO_PROXY_TAG=""
    if [ "$mode" = "fresh" ] && mtproto_present; then
      warn "Existing MTProto state was missing/corrupted; a new secret was generated."
    fi
  fi

  if [ "$MTPROTO_PORT" = "$MTPROTO_STATS_PORT" ]; then
    MTPROTO_STATS_PORT="$(mtproto_pick_stats_port "$MTPROTO_PORT")"
  fi

  if ! mtproto_values_valid; then
    err "MTProto settings validation failed."
    return 1
  fi

  local new_tmp
  new_tmp="$(mktemp /usr/local/bin/.mtproto-proxy.new.XXXXXX)" || return 1
  register_temp_dir "$new_tmp"
  if ! mtproto_build_binary "$new_tmp"; then
    rm -f "$new_tmp"
    return 1
  fi

  if [ -x "$MTPROTO_BIN" ]; then
    had_bin=1
    old_bin_backup="$(mktemp /usr/local/bin/.mtproto-proxy.old.XXXXXX)" || old_bin_backup=""
    if [ -n "$old_bin_backup" ]; then
      register_temp_dir "$old_bin_backup"
      cp -p "$MTPROTO_BIN" "$old_bin_backup" 2>/dev/null || true
    fi
  fi

  mv -f "$new_tmp" "$MTPROTO_BIN"
  chmod 755 "$MTPROTO_BIN"
  chown root:root "$MTPROTO_BIN" 2>/dev/null || true

  if ! mtproto_download_config; then
    err "Failed to obtain Telegram proxy configuration."
    mtproto_restore_install_backups "$old_active" "$existing_env_backup" "$old_bin_backup" "$existing_unit_backup" "$had_env" "$had_bin" "$had_unit"
    return 1
  fi

  if ! mtproto_save_state; then
    err "Failed to save MTProto configuration."
    mtproto_restore_install_backups "$old_active" "$existing_env_backup" "$old_bin_backup" "$existing_unit_backup" "$had_env" "$had_bin" "$had_unit"
    return 1
  fi

  if ! mtproto_write_unit; then
    err "Failed to write MTProto systemd unit."
    mtproto_restore_install_backups "$old_active" "$existing_env_backup" "$old_bin_backup" "$existing_unit_backup" "$had_env" "$had_bin" "$had_unit"
    return 1
  fi

  if ! setup_mtproto_firewall "$MTPROTO_PORT"; then
    mtproto_restore_install_backups "$old_active" "$existing_env_backup" "$old_bin_backup" "$existing_unit_backup" "$had_env" "$had_bin" "$had_unit"
    return 1
  fi

  echo -e "${YELLOW}▶ Starting MTProto proxy...${NC}"
  systemctl daemon-reload
  systemctl enable mtproto-proxy >/dev/null 2>&1 || true
  if ! systemctl restart mtproto-proxy; then
    err "Failed to start MTProto service."
    mtproto_restore_install_backups "$old_active" "$existing_env_backup" "$old_bin_backup" "$existing_unit_backup" "$had_env" "$had_bin" "$had_unit"
    journalctl -u mtproto-proxy -n 30 --no-pager -o cat 2>/dev/null || true
    return 1
  fi

  if ! mtproto_wait_ready "$MTPROTO_PORT" "$MTPROTO_STATS_PORT"; then
    err "MTProto did not pass health checks on port ${MTPROTO_PORT}."
    journalctl -u mtproto-proxy -n 30 --no-pager -o cat 2>/dev/null || true
    mtproto_restore_install_backups "$old_active" "$existing_env_backup" "$old_bin_backup" "$existing_unit_backup" "$had_env" "$had_bin" "$had_unit"
    return 1
  fi

  mtproto_write_update_units || warn "Failed to install configuration update timer"
  rm -f "$old_bin_backup" "$existing_env_backup" "$existing_unit_backup" 2>/dev/null || true
  ok "MTProto is running on TCP port ${MTPROTO_PORT}"
  log "MTPROTO INSTALL OK ip=${SERVER_IP} port=${MTPROTO_PORT} stats=${MTPROTO_STATS_PORT} fake_tls=${MTPROTO_FAKE_TLS}"

  local tg
  tg="$(mtproto_make_link_tg)" || return 1
  mtproto_save_info_file || true
  print_mtproto_result
  return 0
}

mtproto_repair() {
  echo -e "${YELLOW}▶ Repairing MTProto installation (secret/port preserved)...${NC}"
  if ! mtproto_state_ok; then
    err "MTProto configuration is missing or corrupted; cannot repair without a new secret."
    return 1
  fi
  ensure_mtproto_packages || return 1
  mtproto_ensure_user_dirs || return 1
  if ! mtproto_binary_ok "$MTPROTO_BIN"; then
    local tmp
    tmp="$(mktemp /usr/local/bin/.mtproto-proxy.repair.XXXXXX)" || return 1
    register_temp_dir "$tmp"
    mtproto_build_binary "$tmp" || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$MTPROTO_BIN"
    chmod 755 "$MTPROTO_BIN"
  fi
  if ! mtproto_config_ok; then
    mtproto_download_config || return 1
  fi
  mtproto_write_unit || return 1
  mtproto_write_update_units || true
  setup_mtproto_firewall "$MTPROTO_PORT" || return 1
  systemctl daemon-reload
  systemctl enable mtproto-proxy >/dev/null 2>&1 || true
  systemctl restart mtproto-proxy || return 1
  if ! mtproto_wait_ready "$MTPROTO_PORT" "$MTPROTO_STATS_PORT"; then
    err "MTProto failed health checks after repair."
    journalctl -u mtproto-proxy -n 30 --no-pager -o cat 2>/dev/null || true
    return 1
  fi
  ensure_server_ip || true
  mtproto_save_info_file || true
  ok "MTProto repaired; secret and port preserved"
  log "MTPROTO REPAIR OK port=${MTPROTO_PORT}"
  return 0
}

mtproto_restart() {
  mtproto_present || { err "MTProto is not installed."; return 1; }
  mtproto_state_ok || { err "MTProto configuration is missing or invalid."; return 1; }
  [ -x "$MTPROTO_BIN" ] || { err "MTProto binary is missing."; return 1; }
  systemctl restart mtproto-proxy || { err "Failed to restart MTProto."; return 1; }
  if ! mtproto_wait_ready "$MTPROTO_PORT" "$MTPROTO_STATS_PORT"; then
    err "MTProto failed health checks after restart."
    journalctl -u mtproto-proxy -n 30 --no-pager -o cat 2>/dev/null || true
    return 1
  fi
  ok "MTProto restarted (port ${MTPROTO_PORT})"
  log "MTPROTO RESTART OK"
}

mtproto_start() {
  mtproto_present || { err "MTProto is not installed."; return 1; }
  mtproto_state_ok || { err "MTProto configuration is missing or invalid."; return 1; }
  [ -x "$MTPROTO_BIN" ] || { err "MTProto binary is missing."; return 1; }
  systemctl start mtproto-proxy || { err "Failed to start MTProto."; return 1; }
  if ! mtproto_wait_ready "$MTPROTO_PORT" "$MTPROTO_STATS_PORT"; then
    err "MTProto failed health checks after start."
    journalctl -u mtproto-proxy -n 30 --no-pager -o cat 2>/dev/null || true
    return 1
  fi
  ok "MTProto started (port ${MTPROTO_PORT})"
  log "MTPROTO START OK"
}

mtproto_stop() {
  mtproto_present || { err "MTProto is not installed."; return 1; }
  systemctl stop mtproto-proxy || { err "Failed to stop MTProto."; return 1; }
  wait_service_inactive mtproto-proxy 15 || { err "MTProto is still active."; return 1; }
  ok "MTProto stopped"
  log "MTPROTO STOP OK"
}

mtproto_status_show() {
  echo ""
  echo -e "${CYAN}── MTProto status ───────────────────────────────${NC}"
  if ! mtproto_present; then
    warn "MTProto: not installed"
    return 0
  fi
  mtproto_load_state >/dev/null 2>&1 || true
  local state
  if service_active mtproto-proxy; then
    state="${GREEN}active${NC}"
  elif service_failed mtproto-proxy; then
    state="${RED}failed${NC}"
  else
    state="${RED}inactive${NC}"
  fi
  echo -e "  Service : ${state}"
  echo -e "  Enabled : $(systemctl is-enabled mtproto-proxy 2>/dev/null || echo unknown)"
  echo -e "  Binary  : $([ -x "$MTPROTO_BIN" ] && echo "$MTPROTO_BIN" || echo 'MISSING')"
  echo -e "  Env     : $([ -f "$MTPROTO_ENV" ] && stat -c '%a %U:%G' "$MTPROTO_ENV" 2>/dev/null || echo 'MISSING')"
  echo -e "  Port    : ${MTPROTO_PORT:-unknown} $([ -n "${MTPROTO_PORT:-}" ] && port_is_listening_tcp "$MTPROTO_PORT" && echo '(listening)' || echo '(not listening)')"
  echo -e "  Stats   : 127.0.0.1:${MTPROTO_STATS_PORT:-unknown} $([ -n "${MTPROTO_STATS_PORT:-}" ] && mtproto_stats_ok "$MTPROTO_STATS_PORT" && echo '(OK)' || echo '(FAILED)')"
  if [ "${MTPROTO_FAKE_TLS:-0}" = "1" ]; then
    echo -e "  Mode    : Fake TLS (${MTPROTO_DOMAIN:-unknown}), workers: 0"
  else
    echo -e "  Mode    : Random Padding, workers: ${MTPROTO_WORKERS:-1}"
  fi
  echo -e "  Config  : $([ -f "$MTPROTO_CONFIG_FILE" ] && echo 'proxy-multi.conf OK' || echo 'proxy-multi.conf MISSING'), $([ -f "$MTPROTO_SECRET_FILE" ] && echo 'proxy-secret OK' || echo 'proxy-secret MISSING')"
  echo -e "  Update timer: $(systemctl is-active mtproto-config-update.timer 2>/dev/null || echo inactive) / $(systemctl is-enabled mtproto-config-update.timer 2>/dev/null || echo unknown)"
  echo ""
}

mtproto_change_port() {
  mtproto_present || { err "MTProto is not installed."; return 1; }
  mtproto_state_ok || { err "MTProto configuration is missing or invalid."; return 1; }
  local old_port="$MTPROTO_PORT" new_port
  read -rp "$(echo -e "${YELLOW}New MTProto port [${old_port}]: ${NC}")" new_port || return 1
  new_port="${new_port:-$old_port}"
  if ! is_valid_mtproto_port "$new_port"; then
    err "Port must be between 1024 and 65535 (service runs as unprivileged user)."
    return 1
  fi
  if [ "$new_port" = "$old_port" ]; then
    echo "Port unchanged."
    return 0
  fi
  if port_excluded "$new_port" "$(vpn_saved_port || true)" "$MTPROTO_STATS_PORT"; then
    err "Port ${new_port} conflicts with VPN or MTProto stats port."
    return 1
  fi
  if port_is_listening_tcp "$new_port"; then
    err "Port ${new_port} is already in use."
    return 1
  fi

  local backup_env backup_unit
  backup_env="$(mktemp "$MTPROTO_ETC_DIR/.port-env.XXXXXX")" || return 1
  register_temp_dir "$backup_env"
  cp -p "$MTPROTO_ENV" "$backup_env"
  backup_unit="$(mktemp "$MTPROTO_ETC_DIR/.port-unit.XXXXXX")" || return 1
  register_temp_dir "$backup_unit"
  cp -p "$MTPROTO_SERVICE" "$backup_unit"

  MTPROTO_PORT="$new_port"
  if ! mtproto_save_state || ! mtproto_write_unit; then
    cp -p "$backup_env" "$MTPROTO_ENV"
    cp -p "$backup_unit" "$MTPROTO_SERVICE"
    rm -f "$backup_env" "$backup_unit"
    err "Failed to apply new MTProto port."
    return 1
  fi

  ufw_allow_tcp "$new_port" 'MTProto' || true
  systemctl daemon-reload
  systemctl restart mtproto-proxy || true

  if ! mtproto_wait_ready "$new_port" "$MTPROTO_STATS_PORT"; then
    err "MTProto failed on port ${new_port}; rolling back to ${old_port}."
    cp -p "$backup_env" "$MTPROTO_ENV"
    cp -p "$backup_unit" "$MTPROTO_SERVICE"
    MTPROTO_PORT="$old_port"
    ufw_cleanup_comment 'MTProto' "$old_port" 2>/dev/null || true
    systemctl daemon-reload
    systemctl restart mtproto-proxy >/dev/null 2>&1 || true
    rm -f "$backup_env" "$backup_unit"
    return 1
  fi

  ufw_cleanup_comment 'MTProto' "$new_port"
  rm -f "$backup_env" "$backup_unit"
  ensure_server_ip || true
  mtproto_save_info_file || true
  ok "MTProto port changed: ${old_port} → ${new_port}"
  log "MTPROTO PORT CHANGED ${old_port}->${new_port}"
  print_mtproto_result
}

mtproto_regenerate_secret() {
  mtproto_present || { err "MTProto is not installed."; return 1; }
  mtproto_state_ok || { err "MTProto configuration is missing or invalid."; return 1; }
  echo -e "${YELLOW}The old Telegram link will stop working after this operation.${NC}"
  confirm_no "Generate a new MTProto secret?" || { echo "Cancelled."; return 0; }

  local new_secret old_secret backup_env backup_unit
  new_secret="$(mtproto_generate_secret)" || { err "Secret generation failed."; return 1; }
  old_secret="$MTPROTO_SECRET"
  backup_env="$(mktemp "$MTPROTO_ETC_DIR/.secret-env.XXXXXX")" || return 1
  register_temp_dir "$backup_env"
  cp -p "$MTPROTO_ENV" "$backup_env"
  backup_unit="$(mktemp "$MTPROTO_ETC_DIR/.secret-unit.XXXXXX")" || return 1
  register_temp_dir "$backup_unit"
  cp -p "$MTPROTO_SERVICE" "$backup_unit"

  MTPROTO_SECRET="$new_secret"
  if ! mtproto_save_state; then
    err "Failed to save new secret."
    rm -f "$backup_env" "$backup_unit"
    return 1
  fi
  mtproto_write_unit || true
  systemctl daemon-reload
  systemctl restart mtproto-proxy || true

  if ! mtproto_wait_ready "$MTPROTO_PORT" "$MTPROTO_STATS_PORT"; then
    err "MTProto failed with the new secret; restoring previous secret."
    MTPROTO_SECRET="$old_secret"
    cp -p "$backup_env" "$MTPROTO_ENV"
    cp -p "$backup_unit" "$MTPROTO_SERVICE"
    systemctl daemon-reload
    systemctl restart mtproto-proxy >/dev/null 2>&1 || true
    rm -f "$backup_env" "$backup_unit"
    return 1
  fi

  rm -f "$backup_env" "$backup_unit"
  ensure_server_ip || true
  mtproto_save_info_file || true
  ok "MTProto secret regenerated"
  log "MTPROTO SECRET REGENERATED port=${MTPROTO_PORT}"
  print_mtproto_result
  warn "The previous Telegram proxy link is no longer valid."
}

mtproto_toggle_fake_tls() {
  mtproto_present || { err "MTProto is not installed."; return 1; }
  mtproto_state_ok || { err "MTProto configuration is missing or invalid."; return 1; }
  local old_fake="$MTPROTO_FAKE_TLS" old_domain="$MTPROTO_DOMAIN" new_fake
  if [ "$MTPROTO_FAKE_TLS" = "1" ]; then
    new_fake=0
    confirm_no "Disable Fake TLS (return to Random Padding)?" || { echo "Cancelled."; return 0; }
  else
    new_fake=1
    local domain
    read -rp "$(echo -e "${YELLOW}Fake TLS domain [${MTPROTO_DOMAIN:-$MTPROTO_DEFAULT_DOMAIN}]: ${NC}")" domain || return 1
    domain="${domain:-${MTPROTO_DOMAIN:-$MTPROTO_DEFAULT_DOMAIN}}"
    if ! mtproto_validate_domain "$domain"; then
      err "Invalid domain name."
      return 1
    fi
    MTPROTO_DOMAIN="$domain"
    confirm_no "Enable Fake TLS with domain ${domain}? Old link will change." || { MTPROTO_DOMAIN="$old_domain"; echo "Cancelled."; return 0; }
  fi

  local backup_env backup_unit
  backup_env="$(mktemp "$MTPROTO_ETC_DIR/.tls-env.XXXXXX")" || return 1
  register_temp_dir "$backup_env"
  cp -p "$MTPROTO_ENV" "$backup_env"
  backup_unit="$(mktemp "$MTPROTO_ETC_DIR/.tls-unit.XXXXXX")" || return 1
  register_temp_dir "$backup_unit"
  cp -p "$MTPROTO_SERVICE" "$backup_unit"

  MTPROTO_FAKE_TLS="$new_fake"
  mtproto_save_state || { MTPROTO_FAKE_TLS="$old_fake"; MTPROTO_DOMAIN="$old_domain"; rm -f "$backup_env" "$backup_unit"; return 1; }
  mtproto_write_unit || true
  systemctl daemon-reload
  systemctl restart mtproto-proxy || true

  if ! mtproto_wait_ready "$MTPROTO_PORT" "$MTPROTO_STATS_PORT"; then
    err "MTProto failed after mode change; rolling back."
    MTPROTO_FAKE_TLS="$old_fake"
    MTPROTO_DOMAIN="$old_domain"
    cp -p "$backup_env" "$MTPROTO_ENV"
    cp -p "$backup_unit" "$MTPROTO_SERVICE"
    systemctl daemon-reload
    systemctl restart mtproto-proxy >/dev/null 2>&1 || true
    rm -f "$backup_env" "$backup_unit"
    return 1
  fi

  rm -f "$backup_env" "$backup_unit"
  ensure_server_ip || true
  mtproto_save_info_file || true
  if [ "$MTPROTO_FAKE_TLS" = "1" ]; then
    ok "Fake TLS enabled (${MTPROTO_DOMAIN}); old link is no longer valid."
  else
    ok "Fake TLS disabled; Random Padding enabled. Old link is no longer valid."
  fi
  log "MTPROTO MODE CHANGED fake_tls=${MTPROTO_FAKE_TLS} domain=${MTPROTO_DOMAIN}"
  print_mtproto_result
}

mtproto_set_proxy_tag() {
  mtproto_present || { err "MTProto is not installed."; return 1; }
  mtproto_state_ok || { err "MTProto configuration is missing or invalid."; return 1; }
  local tag
  echo "Current proxy tag: ${MTPROTO_PROXY_TAG:-<not set>}"
  echo "Get a tag from @MTProxybot on Telegram, or leave empty to clear the tag."
  read -rp "$(echo -e "${YELLOW}Proxy tag (32 hex chars, empty to clear): ${NC}")" tag || return 1
  tag="$(echo "$tag" | tr -d '[:space:]')"
  if [ -n "$tag" ] && ! [[ "$tag" =~ ^[0-9a-fA-F]{32}$ ]]; then
    err "Proxy tag must be exactly 32 hex characters."
    return 1
  fi
  if [ "$tag" = "${MTPROTO_PROXY_TAG:-}" ]; then
    echo "Proxy tag unchanged."
    return 0
  fi

  local backup_env backup_unit
  backup_env="$(mktemp "$MTPROTO_ETC_DIR/.tag-env.XXXXXX")" || return 1
  register_temp_dir "$backup_env"
  cp -p "$MTPROTO_ENV" "$backup_env"
  backup_unit="$(mktemp "$MTPROTO_ETC_DIR/.tag-unit.XXXXXX")" || return 1
  register_temp_dir "$backup_unit"
  cp -p "$MTPROTO_SERVICE" "$backup_unit"

  MTPROTO_PROXY_TAG="$tag"
  if ! mtproto_save_state || ! mtproto_write_unit; then
    cp -p "$backup_env" "$MTPROTO_ENV"
    cp -p "$backup_unit" "$MTPROTO_SERVICE"
    rm -f "$backup_env" "$backup_unit"
    err "Failed to apply proxy tag."
    return 1
  fi
  systemctl daemon-reload
  systemctl restart mtproto-proxy || true
  if ! mtproto_wait_ready "$MTPROTO_PORT" "$MTPROTO_STATS_PORT"; then
    err "MTProto failed after applying proxy tag; rolling back."
    cp -p "$backup_env" "$MTPROTO_ENV"
    cp -p "$backup_unit" "$MTPROTO_SERVICE"
    systemctl daemon-reload
    systemctl restart mtproto-proxy >/dev/null 2>&1 || true
    rm -f "$backup_env" "$backup_unit"
    return 1
  fi
  rm -f "$backup_env" "$backup_unit"
  mtproto_save_info_file || true
  ok "Proxy tag applied"
  log "MTPROTO PROXY TAG UPDATED"
}

mtproto_update_binary() {
  mtproto_present || { err "MTProto is not installed."; return 1; }
  mtproto_state_ok || { err "MTProto configuration is missing or invalid."; return 1; }
  confirm_no "Update MTProxy from the official repository and restart it?" || { echo "Cancelled."; return 0; }
  ensure_mtproto_packages || return 1

  local new_bin old_backup was_active=0
  new_bin="$(mktemp /usr/local/bin/.mtproto-proxy.upd.XXXXXX)" || return 1
  register_temp_dir "$new_bin"
  if ! mtproto_build_binary "$new_bin"; then
    rm -f "$new_bin"
    err "Update aborted; current MTProxy binary was not changed."
    return 1
  fi

  if [ -x "$MTPROTO_BIN" ]; then
    cp -p "$MTPROTO_BIN" "$MTPROTO_PREV_BIN" || { rm -f "$new_bin"; err "Cannot back up current binary."; return 1; }
    old_backup="$MTPROTO_PREV_BIN"
  fi
  service_active mtproto-proxy && was_active=1

  mv -f "$new_bin" "$MTPROTO_BIN"
  chmod 755 "$MTPROTO_BIN"

  systemctl restart mtproto-proxy || true
  if ! mtproto_wait_ready "$MTPROTO_PORT" "$MTPROTO_STATS_PORT"; then
    err "New MTProxy binary failed health checks; rolling back."
    if [ -n "$old_backup" ] && [ -f "$old_backup" ]; then
      mv -f "$old_backup" "$MTPROTO_BIN"
      chmod 755 "$MTPROTO_BIN"
      systemctl restart mtproto-proxy >/dev/null 2>&1 || true
      if [ "$was_active" = "0" ]; then
        warn "Service was stopped before update and was left running after rollback check."
      fi
      ok "Rolled back to previous MTProxy binary"
    fi
    journalctl -u mtproto-proxy -n 30 --no-pager -o cat 2>/dev/null || true
    return 1
  fi

  ok "MTProxy updated and restarted successfully"
  echo -e "  Previous binary kept at: ${MTPROTO_PREV_BIN}"
  log "MTPROTO UPDATE OK port=${MTPROTO_PORT}"
}

mtproto_update_config() {
  mtproto_present || { err "MTProto is not installed."; return 1; }
  if [ ! -x "$MTPROTO_UPDATE_SCRIPT" ]; then
    mtproto_write_update_helper || { err "Failed to create update helper."; return 1; }
  fi
  echo -e "${YELLOW}▶ Updating proxy-secret and proxy-multi.conf...${NC}"
  if "$MTPROTO_UPDATE_SCRIPT"; then
    ok "Telegram proxy configuration updated"
    log "MTPROTO CONFIG UPDATED"
    return 0
  fi
  err "Telegram proxy configuration update failed; previous files kept."
  return 1
}

# ══════════════════════════════════════════════════════════════
#   LINKS, DIAGNOSTICS & STATUS
# ══════════════════════════════════════════════════════════════

show_all_links() {
  local refresh_ip="${1:-1}" vlink tg https
  if [ "$refresh_ip" = "1" ] || [ -z "${SERVER_IP:-}" ]; then
    SERVER_IP="$(get_public_ip || true)"
  fi
  echo ""
  echo -e "${CYAN}╔═══════════════════════════════════════════════════╗${NC}"
  echo -e "${CYAN}║                CONNECTION LINKS                   ║${NC}"
  echo -e "${CYAN}╚═══════════════════════════════════════════════════╝${NC}"
  echo ""
  echo -e "${BOLD}── VLESS + REALITY ────────────────────────────────${NC}"
  if vpn_present && [ -f "$CONFIG" ]; then
    get_server_info "$refresh_ip"
    if vlink="$(make_vpn_link)"; then
      echo "$vlink"
    else
      warn "VPN link is unavailable — run Server diagnostics (option 13)."
    fi
  elif vpn_present; then
    warn "VPN configuration is missing — run Server diagnostics (option 13)."
  else
    echo "VPN is not installed."
  fi
  echo ""
  echo -e "${BOLD}── TELEGRAM MTPROTO ──────────────────────────────${NC}"
  if mtproto_present && [ -f "$MTPROTO_ENV" ]; then
    if tg="$(mtproto_make_link_tg)"; then
      echo "$tg"
      https="$(mtproto_make_link_https || true)"
      [ -n "$https" ] && echo "$https"
    else
      warn "MTProto link is unavailable — run Server diagnostics (option 13)."
    fi
  elif mtproto_present; then
    warn "MTProto configuration is missing — run Server diagnostics (option 13)."
  else
    echo "MTProto is not installed."
  fi
  echo ""
  echo -e "${CYAN}Saved details (mode 600):${NC}"
  echo "  VPN     : ${INFO_FILE}"
  echo "  MTProto : ${MTPROTO_INFO_FILE}"
  echo ""
}

diag_line() {
  local name="$1" status="$2" detail="${3:-}" hint="${4:-}"
  case "$status" in
    OK)   printf '  [%s OK %s] %-28s %s\n' "$GREEN" "$NC" "$name" "$detail" ;;
    WARN) printf '  [%sWARN%s] %-28s %s\n' "$YELLOW" "$NC" "$name" "$detail" ;;
    FAIL) printf '  [%sFAIL%s] %-28s %s\n' "$RED" "$NC" "$name" "$detail"; DIAG_FAILS=$((DIAG_FAILS + 1)) ;;
  esac
  if [ -n "$hint" ] && [ "$status" != "OK" ]; then
    echo "        → $hint"
  fi
}

server_diagnostics() {
  DIAG_FAILS=0
  echo ""
  echo -e "${CYAN}╔═══════════════════════════════════════════════════╗${NC}"
  echo -e "${CYAN}║                SERVER DIAGNOSTICS                 ║${NC}"
  echo -e "${CYAN}╚═══════════════════════════════════════════════════╝${NC}"
  echo ""
  echo -e "${BOLD}SYSTEM${NC}"
  if [ -f /etc/os-release ]; then
    diag_line "OS" "OK" "$(grep -E '^PRETTY_NAME=' /etc/os-release | cut -d= -f2- | tr -d '"')"
  else
    diag_line "OS" "WARN" "unknown"
  fi
  diag_line "Architecture" "OK" "$(uname -m)"
  if [ "$(uname -m)" = "x86_64" ] || [ "$(uname -m)" = "amd64" ]; then
    diag_line "MTProxy architecture" "OK" "x86_64 supported"
  else
    diag_line "MTProxy architecture" "FAIL" "$(uname -m)" "Official MTProxy build requires x86_64."
  fi
  diag_line "systemd" "$(command -v systemctl >/dev/null 2>&1 && echo OK || echo FAIL)" "$(systemctl --version 2>/dev/null | head -1 || true)" "Install/enable systemd."
  diag_line "UFW" "$(command -v ufw >/dev/null 2>&1 && echo OK || echo FAIL)" "$(ufw status 2>/dev/null | head -1 || echo 'not available')" "Install ufw (apt-get install ufw)."
  ensure_server_ip || true
  if [ -n "$SERVER_IP" ]; then
    diag_line "Public IP" "OK" "$SERVER_IP"
  else
    diag_line "Public IP" "FAIL" "cannot determine" "Check outbound network/DNS (curl https://api.ipify.org)."
  fi
  diag_line "Disk /" "$(df -P / >/dev/null 2>&1 && echo OK || echo WARN)" "$(df -h / 2>/dev/null | awk 'NR==2 {print $4 " free (" $5 " used)"}')"

  echo ""
  echo -e "${BOLD}VPN (VLESS + REALITY)${NC}"
  refresh_xray_cmd
  if ! vpn_present; then
    diag_line "VPN" "WARN" "not installed"
  else
    if [ -x "$XRAY_CMD" ]; then
      diag_line "Xray binary" "OK" "$XRAY_CMD"
    else
      diag_line "Xray binary" "FAIL" "missing" "Reinstall VPN from the menu."
    fi
    if [ -f "$CONFIG" ]; then
      local perm
      perm="$(stat -c '%a' "$CONFIG" 2>/dev/null || echo '?')"
      diag_line "VPN config" "$([ "$perm" = "600" ] && echo OK || echo WARN)" "$CONFIG (mode $perm)"
      if vpn_config_test; then
        diag_line "Xray config test" "OK" "valid JSON/config"
      else
        diag_line "Xray config test" "FAIL" "test failed" "Restore from saved state or reinstall VPN."
      fi
    else
      diag_line "VPN config" "FAIL" "missing: $CONFIG" "Use Repair/Restore or Reinstall VPN."
    fi
    if [ -f "$STATE_FILE" ]; then
      local sp
      sp="$(stat -c '%a' "$STATE_FILE" 2>/dev/null || echo '?')"
      diag_line "VPN state" "$([ "$sp" = "600" ] && echo OK || echo WARN)" "$STATE_FILE (mode $sp)"
    else
      diag_line "VPN state" "WARN" "missing: $STATE_FILE" "Reinstall VPN if link/key data is unavailable."
    fi
    if service_active xray; then
      diag_line "VPN service" "OK" "active"
    else
      diag_line "VPN service" "FAIL" "$(systemctl is-active xray 2>/dev/null || echo inactive)" "Start VPN (option 8) or check journalctl -u xray."
    fi
    diag_line "VPN autostart" "$(systemctl is-enabled --quiet xray 2>/dev/null && echo OK || echo FAIL)" "$(systemctl is-enabled xray 2>/dev/null || echo disabled)" "Run: systemctl enable xray"
    local vp
    vp="$(vpn_saved_port || true)"
    if [ -n "$vp" ]; then
      diag_line "VPN port" "$(port_is_listening_tcp "$vp" && echo OK || echo FAIL)" "TCP ${vp} $([ -n "$vp" ] && port_is_listening_tcp "$vp" && echo listening || echo 'not listening')" "Check VPN service and firewall."
      if command -v ufw >/dev/null 2>&1; then
        diag_line "VPN firewall" "$(ufw_rule_exists "$vp" 'VLESS-Reality' && echo OK || echo FAIL)" "${vp}/tcp VLESS-Reality" "Re-add UFW rule or reinstall VPN."
      fi
    else
      diag_line "VPN port" "FAIL" "unknown" "Inspect config/state or reinstall VPN."
    fi
  fi

  echo ""
  echo -e "${BOLD}TELEGRAM MTPROTO${NC}"
  if ! mtproto_present; then
    diag_line "MTProto" "WARN" "not installed"
  else
    if [ -x "$MTPROTO_BIN" ]; then
      if mtproto_binary_ok "$MTPROTO_BIN"; then
        local ver
        ver="$(timeout 5 "$MTPROTO_BIN" --help 2>&1 | sed -n '2p' || true)"
        diag_line "MTProxy binary" "OK" "${MTPROTO_BIN} ${ver}"
      else
        diag_line "MTProxy binary" "FAIL" "cannot execute --help" "Reinstall/repair MTProto."
      fi
    else
      diag_line "MTProxy binary" "FAIL" "missing: $MTPROTO_BIN" "Repair/Reinstall MTProto."
    fi
    if [ -f "$MTPROTO_ENV" ]; then
      local ep
      ep="$(stat -c '%a' "$MTPROTO_ENV" 2>/dev/null || echo '?')"
      diag_line "MTProto env" "$([ "$ep" = "600" ] && echo OK || echo WARN)" "$MTPROTO_ENV (mode $ep)"
      if mtproto_state_ok; then
        diag_line "MTProto state" "OK" "port=${MTPROTO_PORT}, stats=${MTPROTO_STATS_PORT}, fake_tls=${MTPROTO_FAKE_TLS}"
      else
        diag_line "MTProto state" "FAIL" "invalid or incomplete" "Reinstall MTProto (new secret) or restore env."
      fi
    else
      diag_line "MTProto env" "FAIL" "missing: $MTPROTO_ENV" "Reinstall MTProto."
    fi
    if mtproto_config_ok; then
      diag_line "Telegram config files" "OK" "proxy-secret + proxy-multi.conf"
    else
      diag_line "Telegram config files" "FAIL" "missing/invalid" "Run Update Telegram proxy configuration (option 17)."
    fi
    if service_active mtproto-proxy; then
      diag_line "MTProto service" "OK" "active"
    else
      diag_line "MTProto service" "FAIL" "$(systemctl is-active mtproto-proxy 2>/dev/null || echo inactive)" "Start MTProto (option 9) or check journalctl -u mtproto-proxy."
    fi
    diag_line "MTProto autostart" "$(systemctl is-enabled --quiet mtproto-proxy 2>/dev/null && echo OK || echo FAIL)" "$(systemctl is-enabled mtproto-proxy 2>/dev/null || echo disabled)" "Run: systemctl enable mtproto-proxy"
    mtproto_load_state >/dev/null 2>&1 || true
    if [ -n "${MTPROTO_PORT:-}" ]; then
      if port_is_listening_tcp "$MTPROTO_PORT"; then
        diag_line "MTProto port" "OK" "TCP ${MTPROTO_PORT} listening"
      else
        diag_line "MTProto port" "FAIL" "TCP ${MTPROTO_PORT} not listening" "Check service and port conflicts."
      fi
      if [ -n "${MTPROTO_STATS_PORT:-}" ]; then
        if mtproto_stats_ok "$MTPROTO_STATS_PORT"; then
          diag_line "MTProto stats" "OK" "http://127.0.0.1:${MTPROTO_STATS_PORT}/stats (localhost only)"
        else
          diag_line "MTProto stats" "FAIL" "no response on 127.0.0.1:${MTPROTO_STATS_PORT}" "Check MTProxy logs; service may still be starting."
        fi
      fi
      if command -v ufw >/dev/null 2>&1; then
        diag_line "MTProto firewall" "$(ufw_rule_exists "$MTPROTO_PORT" 'MTProto' && echo OK || echo FAIL)" "${MTPROTO_PORT}/tcp MTProto" "Re-add UFW rule or change/reinstall MTProto."
      fi
    fi
    if command -v systemctl >/dev/null 2>&1; then
      diag_line "Config update timer" "$(systemctl is-active --quiet mtproto-config-update.timer 2>/dev/null && echo OK || echo WARN)" "$(systemctl is-active mtproto-config-update.timer 2>/dev/null || echo inactive) / $(systemctl is-enabled mtproto-config-update.timer 2>/dev/null || echo disabled)" "Reinstall MTProto or enable the timer."
    fi
    if [ -x "$MTPROTO_UPDATE_SCRIPT" ]; then
      diag_line "Config update helper" "OK" "$MTPROTO_UPDATE_SCRIPT"
    else
      diag_line "Config update helper" "WARN" "missing" "Reinstall/repair MTProto."
    fi
  fi

  echo ""
  echo -e "${BOLD}LOGS & DISK CLEANUP${NC}"
  if [ -f "$JOURNALD_DROPIN" ]; then
    diag_line "journald limits" "OK" "$JOURNALD_DROPIN"
  else
    diag_line "journald limits" "WARN" "not configured" "Re-run install or call setup_log_limits."
  fi
  if [ -f "$LOGROTATE_FILE" ]; then
    diag_line "logrotate setup.log" "OK" "$LOGROTATE_FILE"
  else
    diag_line "logrotate setup.log" "WARN" "not configured" "Re-run install."
  fi
  diag_line "journald usage" "OK" "$(journalctl --disk-usage 2>/dev/null || echo 'unknown')"
  local leftover
  leftover="$(find /tmp -maxdepth 1 -type d -name 'mtproto-build.*' 2>/dev/null | wc -l | tr -d '[:space:]')"
  diag_line "Temp build dirs" "$([ "${leftover:-0}" = "0" ] && echo OK || echo WARN)" "${leftover} leftover in /tmp"

  echo ""
  if [ "$DIAG_FAILS" -eq 0 ]; then
    ok "Diagnostics finished: no critical failures"
  else
    warn "Diagnostics finished: ${DIAG_FAILS} critical issue(s)"
  fi
  echo ""
  return 0
}

# ══════════════════════════════════════════════════════════════
#   UNINSTALL & REINSTALL
# ══════════════════════════════════════════════════════════════

remove_vpn_components() {
  echo -e "${YELLOW}▶ Stopping & disabling VPN...${NC}"
  systemctl stop xray 2>/dev/null || true
  systemctl disable xray 2>/dev/null || true

  rm -rf /etc/systemd/system/xray.service.d
  bash <(curl -fsSL --connect-timeout 10 --max-time 180 https://github.com/XTLS/Xray-install/raw/main/install-release.sh) remove >> "$LOG_FILE" 2>&1 || true
  systemctl daemon-reload

  rm -f /etc/systemd/system/xray.service
  rm -f /usr/local/bin/xray
  rm -rf /usr/local/etc/xray /usr/local/share/xray
  rm -f "$CONFIG" "$INFO_FILE" "$STATE_FILE"

  echo -e "${YELLOW}▶ Cleaning VPN UFW rules...${NC}"
  ufw_cleanup_comment 'VLESS-Reality' ''

  echo -e "${YELLOW}▶ Removing VPN kernel tweaks...${NC}"
  if [ -f /etc/sysctl.conf ]; then
    sed -i '/# --- vless-setup-start ---/,/# --- vless-setup-end ---/d' /etc/sysctl.conf
    sysctl -p >/dev/null 2>&1 || true
  fi
}

uninstall_vpn_no_prompt() {
  local clean_shared="${1:-auto}"
  echo ""
  echo -e "${RED}▶ Removing VPN (VLESS + Reality)...${NC}"
  remove_vpn_components
  log "VPN UNINSTALL"
  ok "VPN removed"
  if [ "$clean_shared" = "auto" ] && ! mtproto_present; then
    cleanup_shared_hardening
    rm -f /etc/fail2ban/jail.local
    systemctl restart fail2ban 2>/dev/null || true
  fi
}

uninstall_vpn_interactive() {
  vpn_present || { err "VPN is not installed."; return 1; }
  echo ""
  echo -e "${RED}This will completely remove Xray, VPN config, keys, and VPN firewall rules.${NC}"
  echo -e "${YELLOW}MTProto will NOT be touched.${NC}"
  confirm_no "Are you sure?" || { echo "Cancelled."; return 0; }
  uninstall_vpn_no_prompt auto
}

uninstall_mtproto_no_prompt() {
  echo ""
  echo -e "${RED}▶ Removing Telegram MTProto Proxy...${NC}"
  systemctl stop mtproto-proxy 2>/dev/null || true
  systemctl disable mtproto-proxy 2>/dev/null || true
  systemctl stop mtproto-config-update.timer 2>/dev/null || true
  systemctl disable mtproto-config-update.timer 2>/dev/null || true

  rm -f "$MTPROTO_SERVICE" "$MTPROTO_UPDATE_SERVICE" "$MTPROTO_UPDATE_TIMER"
  rm -f "$MTPROTO_UPDATE_SCRIPT" "$MTPROTO_BIN" "$MTPROTO_PREV_BIN" "$MTPROTO_INFO_FILE"
  rm -rf "$MTPROTO_ETC_DIR" "$MTPROTO_DIR"
  systemctl daemon-reload

  ufw_cleanup_comment 'MTProto' ''

  if id -u "$MTPROTO_USER" >/dev/null 2>&1; then
    userdel "$MTPROTO_USER" >/dev/null 2>&1 || true
  fi
  if getent group "$MTPROTO_USER" >/dev/null 2>&1; then
    groupdel "$MTPROTO_USER" >/dev/null 2>&1 || true
  fi

  log "MTPROTO UNINSTALL"
  ok "MTProto removed"
  if ! vpn_present; then
    cleanup_shared_hardening
    rm -f /etc/fail2ban/jail.local
    systemctl restart fail2ban 2>/dev/null || true
  fi
}

uninstall_mtproto_interactive() {
  mtproto_present || { err "MTProto is not installed."; return 1; }
  echo ""
  echo -e "${RED}This will completely remove MTProxy, its config, secret, update timer, and firewall rules.${NC}"
  echo -e "${YELLOW}The Telegram proxy link will stop working. VPN will NOT be touched.${NC}"
  confirm_no "Are you sure?" || { echo "Cancelled."; return 0; }
  uninstall_mtproto_no_prompt
}

uninstall_all_interactive() {
  if ! vpn_present && ! mtproto_present; then
    warn "Nothing is installed."
    return 0
  fi
  echo ""
  echo -e "${RED}This will remove BOTH VPN and Telegram MTProto Proxy, including all keys, secrets, configs,${NC}"
  echo -e "${RED}UFW rules, systemd units, and shared hardening files created by this script.${NC}"
  confirm_no "Are you sure you want to remove everything?" || { echo "Cancelled."; return 0; }
  if vpn_present; then
    uninstall_vpn_no_prompt no
  fi
  if mtproto_present; then
    uninstall_mtproto_no_prompt
  fi
  cleanup_shared_hardening
  rm -f /etc/fail2ban/jail.local
  systemctl restart fail2ban 2>/dev/null || true
  rm -f "$LOG_FILE"
  echo ""
  echo -e "${GREEN}Uninstall complete. Server is clean.${NC}"
}

vpn_reinstall() {
  vpn_present || { err "VPN is not installed. Run the script again to install it."; return 1; }
  echo -e "${YELLOW}Reinstall VPN: new UUID and Reality keys will be generated.${NC}"
  echo -e "${YELLOW}MTProto will not be touched.${NC}"
  confirm_no "Reinstall VPN?" || { echo "Cancelled."; return 0; }
  uninstall_vpn_no_prompt no
  install_vpn
}

mtproto_reinstall() {
  mtproto_present || { err "MTProto is not installed. Run the script again to install it."; return 1; }
  echo -e "${YELLOW}Reinstall MTProto components from official source.${NC}"
  echo -e "${YELLOW}Existing secret and port are preserved if the current config is valid.${NC}"
  confirm_no "Reinstall MTProto?" || { echo "Cancelled."; return 0; }
  install_mtproto reinstall
}

# ══════════════════════════════════════════════════════════════
#   SERVICE BULK ACTIONS
# ══════════════════════════════════════════════════════════════

restart_all_services() {
  local rc=0
  vpn_present && { vpn_restart || rc=1; }
  mtproto_present && { mtproto_restart || rc=1; }
  [ "$rc" -eq 0 ] || return 1
}

stop_all_services() {
  local rc=0
  vpn_present && { vpn_stop || rc=1; }
  mtproto_present && { mtproto_stop || rc=1; }
  [ "$rc" -eq 0 ] || return 1
}

start_all_services() {
  local rc=0
  vpn_present && { vpn_start || rc=1; }
  mtproto_present && { mtproto_start || rc=1; }
  [ "$rc" -eq 0 ] || return 1
}

# ══════════════════════════════════════════════════════════════
#   BOOTSTRAP: AUTO-DETECT STATE
# ══════════════════════════════════════════════════════════════

bootstrap_server() {
  local had_vpn=0 had_mtproto=0 failed=0

  vpn_present && had_vpn=1
  mtproto_present && had_mtproto=1

  echo -e "${CYAN}Detected state:${NC} VPN=$([ "$had_vpn" = 1 ] && echo installed || echo absent), MTProto=$([ "$had_mtproto" = 1 ] && echo installed || echo absent)"
  echo ""

  if [ ! -f "$JOURNALD_DROPIN" ] || [ ! -f "$LOGROTATE_FILE" ]; then
    setup_log_limits >/dev/null 2>&1 || true
  fi

  # Validate/offer repair for existing VPN before installing anything else.
  if [ "$had_vpn" = "1" ]; then
    if [ -f "$CONFIG" ]; then
      get_server_info 0
      if ! vpn_config_test; then
        warn "VPN config exists but failed validation."
        if [ -f "$STATE_FILE" ]; then
          if confirm_yes "Restore VPN config from saved state (keys preserved)?"; then
            vpn_repair_config || failed=1
          fi
        else
          warn "No VPN state file available for automatic restore."
        fi
      fi
    elif [ -f "$STATE_FILE" ]; then
      warn "VPN config file is missing: ${CONFIG}"
      if confirm_yes "Restore VPN config from saved state (keys preserved)?"; then
        vpn_repair_config || failed=1
      fi
    else
      warn "VPN is partially installed (binary/unit without config or state)."
    fi
  fi

  # Validate/offer repair for existing MTProto.
  if [ "$had_mtproto" = "1" ]; then
    if mtproto_state_ok && [ -x "$MTPROTO_BIN" ] && mtproto_config_ok && [ -f "$MTPROTO_SERVICE" ]; then
      :
    elif mtproto_state_ok; then
      warn "MTProto is incomplete (missing binary, config files, or service)."
      if confirm_yes "Repair MTProto now (secret and port preserved)?"; then
        mtproto_repair || failed=1
      fi
    else
      warn "MTProto configuration is missing or corrupted."
      if confirm_no "Reinstall MTProto now? A NEW secret will be generated."; then
        install_mtproto reinstall || failed=1
        had_mtproto=0
      fi
    fi
  fi

  # Install only what is missing.
  if ! vpn_present; then
    echo -e "${CYAN}VPN is not installed — installing VPN...${NC}"
    install_vpn || failed=1
  fi
  if ! mtproto_present; then
    echo -e "${CYAN}MTProto is not installed — installing MTProto...${NC}"
    install_mtproto fresh || failed=1
  fi

  # Offer to start installed services that are currently stopped.
  if vpn_present && [ -f "$CONFIG" ] && vpn_config_test; then
    if ! service_active xray; then
      warn "VPN service is currently stopped."
      if confirm_yes "Start VPN now?"; then
        vpn_start || failed=1
      fi
    fi
  fi
  if mtproto_present && mtproto_state_ok && mtproto_config_ok && [ -x "$MTPROTO_BIN" ]; then
    if ! service_active mtproto-proxy; then
      warn "MTProto service is currently stopped."
      if confirm_yes "Start MTProto now?"; then
        mtproto_start || failed=1
      fi
    fi
  fi

  ensure_server_ip || warn "Public IP could not be determined; links may be unavailable."
  show_all_links 1

  if [ "$failed" != "0" ]; then
    warn "Some bootstrap operations reported errors. Check diagnostics (option 13)."
  fi
  log "BOOTSTRAP DONE vpn=$([ -f "$CONFIG" ] && echo 1 || echo 0) mtproto=$([ -f "$MTPROTO_ENV" ] && echo 1 || echo 0)"
  return 0
}

# ══════════════════════════════════════════════════════════════
#   MAIN MENU
# ══════════════════════════════════════════════════════════════

vpn_menu_status() {
  if ! vpn_present; then
    echo -e "${YELLOW}NOT INSTALLED${NC}"
    return 0
  fi
  local p
  p="$(vpn_saved_port || true)"
  if service_active xray; then
    if [ -n "$p" ] && port_is_listening_tcp "$p"; then
      echo -e "${GREEN}RUNNING${NC}"
    else
      echo -e "${YELLOW}RUNNING (degraded)${NC}"
    fi
  elif service_failed xray; then
    echo -e "${RED}FAILED${NC}"
  else
    echo -e "${RED}STOPPED${NC}"
  fi
}

mtproto_menu_status() {
  if ! mtproto_present; then
    echo -e "${YELLOW}NOT INSTALLED${NC}"
    return 0
  fi
  if ! mtproto_state_ok || [ ! -x "$MTPROTO_BIN" ] || ! mtproto_config_ok; then
    echo -e "${RED}CONFIG ERROR${NC}"
    return 0
  fi
  if service_active mtproto-proxy; then
    if port_is_listening_tcp "$MTPROTO_PORT"; then
      echo -e "${GREEN}RUNNING${NC}"
    else
      echo -e "${YELLOW}RUNNING (degraded)${NC}"
    fi
  elif service_failed mtproto-proxy; then
    echo -e "${RED}FAILED${NC}"
  else
    echo -e "${RED}STOPPED${NC}"
  fi
}

print_menu_header() {
  local vlink tg https vp mp
  vp="$(vpn_saved_port || true)"
  mp="$(mtproto_saved_port || true)"
  echo ""
  echo -e "${CYAN}========================================${NC}"
  echo -e "${CYAN}          SERVER MANAGEMENT${NC}"
  echo -e "${CYAN}========================================${NC}"
  echo ""
  printf 'VPN:       %b' "$(vpn_menu_status)"
  [ -n "$vp" ] && printf '  (port %s)' "$vp"
  echo ""
  printf 'MTProto:   %b' "$(mtproto_menu_status)"
  [ -n "$mp" ] && printf '  (port %s)' "$mp"
  echo ""
  echo ""
  echo -e "${CYAN}----------------------------------------${NC}"
  echo -e "${CYAN}VPN CONNECTION${NC}"
  echo -e "${CYAN}----------------------------------------${NC}"
  echo ""
  echo "VLESS + REALITY:"
  if vpn_present && [ -f "$CONFIG" ]; then
    get_server_info 0
    if vlink="$(make_vpn_link)"; then
      echo "$vlink"
    else
      echo "(link unavailable — see reason above / option 13)"
    fi
  elif vpn_present; then
    echo "(configuration missing — see option 13)"
  else
    echo "(not installed)"
  fi
  echo ""
  echo -e "${CYAN}----------------------------------------${NC}"
  echo -e "${CYAN}TELEGRAM PROXY${NC}"
  echo -e "${CYAN}----------------------------------------${NC}"
  echo ""
  echo "MTProto:"
  if mtproto_present && [ -f "$MTPROTO_ENV" ]; then
    if tg="$(mtproto_make_link_tg)"; then
      echo "$tg"
      https="$(mtproto_make_link_https || true)"
      [ -n "$https" ] && echo "$https"
    else
      echo "(link unavailable — see reason above / option 13)"
    fi
  elif mtproto_present; then
    echo "(configuration missing — see option 13)"
  else
    echo "(not installed)"
  fi
  echo ""
  echo -e "${CYAN}----------------------------------------${NC}"
  echo -e "${CYAN}MANAGEMENT MENU${NC}"
  echo -e "${CYAN}----------------------------------------${NC}"
  echo ""
  echo "1.  Show all connection links"
  echo ""
  echo "2.  Restart VPN"
  echo "3.  Restart MTProto"
  echo "4.  Restart all services"
  echo ""
  echo "5.  Stop VPN"
  echo "6.  Stop MTProto"
  echo "7.  Stop all services"
  echo ""
  echo "8.  Start VPN"
  echo "9.  Start MTProto"
  echo "10. Start all services"
  echo ""
  echo "11. VPN status"
  echo "12. MTProto status"
  echo "13. Server diagnostics"
  echo ""
  echo "14. Change MTProto port"
  echo "15. Regenerate MTProto secret"
  echo "16. Update MTProto"
  echo "17. Update Telegram proxy configuration"
  echo ""
  echo "18. Reinstall VPN"
  echo "19. Reinstall MTProto"
  echo ""
  echo "20. Uninstall VPN"
  echo "21. Uninstall MTProto"
  echo "22. Uninstall everything"
  echo ""
  echo "23. Toggle MTProto Fake TLS"
  echo "24. Regenerate VPN keys"
  echo "25. Change VPN port"
  echo "26. Set MTProxybot tag"
  echo ""
  echo "0.  Exit"
  echo ""
}

dispatch_menu_choice() {
  local choice="$1"
  case "$choice" in
    1)  show_all_links 1 ;;
    2)  vpn_restart ;;
    3)  mtproto_restart ;;
    4)  restart_all_services ;;
    5)  vpn_stop ;;
    6)  mtproto_stop ;;
    7)  stop_all_services ;;
    8)  vpn_start ;;
    9)  mtproto_start ;;
    10) start_all_services ;;
    11) vpn_status_show ;;
    12) mtproto_status_show ;;
    13) server_diagnostics ;;
    14) mtproto_change_port ;;
    15) mtproto_regenerate_secret ;;
    16) mtproto_update_binary ;;
    17) mtproto_update_config ;;
    18) vpn_reinstall ;;
    19) mtproto_reinstall ;;
    20) uninstall_vpn_interactive ;;
    21) uninstall_mtproto_interactive ;;
    22) uninstall_all_interactive ;;
    23) mtproto_toggle_fake_tls ;;
    24) vpn_regenerate_keys ;;
    25) vpn_change_port ;;
    26) mtproto_set_proxy_tag ;;
    0)  echo "Bye."; return 2 ;;
    *)  echo -e "${RED}Unknown option.${NC}"; return 1 ;;
  esac
}

menu_loop() {
  local choice rc
  while true; do
    print_menu_header
    read -rp "$(echo -e "${YELLOW}Select an option: ${NC}")" choice || { echo ""; exit 0; }
    echo ""
    dispatch_menu_choice "$choice"
    rc=$?
    [ "$rc" -eq 2 ] && exit 0
    echo ""
    pause
  done
}

main() {
  trap 'cleanup_temp_dirs' EXIT
  trap 'echo; echo -e "${YELLOW}Interrupted.${NC}"; cleanup_temp_dirs; exit 130' INT TERM
  require_root_and_os
  harden_existing_files
  echo ""
  echo -e "${CYAN}╔═══════════════════════════════════════════════════╗${NC}"
  echo -e "${CYAN}║   VLESS + REALITY VPN & TELEGRAM MTPROTO SETUP    ║${NC}"
  echo -e "${CYAN}╚═══════════════════════════════════════════════════╝${NC}"
  echo ""
  bootstrap_server
  menu_loop
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
