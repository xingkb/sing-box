#!/bin/sh

set -eu

SING_BOX_VERSION=""
SERVICE_NAME=sing-box

# Ports are randomly picked from this range on first install and then kept.
PORT_MIN=50000
PORT_MAX=59999
VLESS_PORT=""
HY2_PORT=""
TUIC_PORT=""
SNELL_V6_PORT=""

VLESS_UUID=""
REALITY_PRIVATE=""
REALITY_PUBLIC=""
REALITY_SHORT_ID=""
HY2_PASSWORD=""
SNELL_PSK=""

SNI=www.npmjs.com
REALITY_DEST_PORT=443

BASE_DIR="${SING_BOX_HOME:-/root/sing-box}"
BIN_PATH="$BASE_DIR/sing-box"
MODE_FILE="$BASE_DIR/mode"
FIREWALL_STATE_FILE="$BASE_DIR/firewall-ports"
FIREWALL_DENY_STATE_FILE="$BASE_DIR/firewall-deny-out"
MAIL_PORTS="25 465 587"
BLOCK_MAIL_PORTS="${BLOCK_MAIL_PORTS:-1}"

CONF_DIR="$BASE_DIR/conf"
LOG_DIR="$BASE_DIR/logs"
LOG_FILE="$LOG_DIR/sing-box.log"
PID_FILE="$BASE_DIR/sing-box.pid"
ROTATOR_PID_FILE="$BASE_DIR/log-rotator.pid"

# A log over LOG_MAX_BYTES is cut to its last LOG_KEEP_BYTES, checked every 10 minutes.
LOG_MAX_BYTES=$((5 * 1024 * 1024))
LOG_KEEP_BYTES=$((5 * 1024 * 1024 / 2))

CONF_FILE="$CONF_DIR/config.json"
REALITY_PUBLIC_FILE="$CONF_DIR/reality-public.key"
TLS_CERT_FILE="$CONF_DIR/tls-cert.pem"
TLS_KEY_FILE="$CONF_DIR/tls-key.pem"
CLIENT_FILES="clash-pc.yaml clash-mobile.yaml singbox-pc.json singbox-android.json singbox-ios.json egern.yaml"
# Older installs kept the client configs in this folder.
OLD_CLIENT_DIR="$BASE_DIR/client"

# Left unbounded, the Go heap and socket buffers can crowd out the page cache that
# holds sing-box's own large binary, and the kernel then thrashes and OOM-kills it.
# 4 MiB per socket carries about 250 Mbit/s on one TCP connection at 90 ms. At 8 MiB,
# a dozen busy sockets took 90 MiB and got sing-box OOM-killed in a 128 MB container.
GO_MEMORY_LIMIT=48MiB
TCP_BUFFER_MAX=4194304

SERVER="${SERVER:-}"
SERVER_IPV4=""
SERVER_IPV6=""

if [ -t 1 ] && [ "${NO_COLOR:-}" = "" ]; then
  C_RESET=$(printf '\033[0m'); C_OK=$(printf '\033[32m')
  C_ERR=$(printf '\033[31m'); C_INFO=$(printf '\033[36m')
  C_BOLD=$(printf '\033[1m')
else
  C_RESET=''; C_OK=''; C_ERR=''; C_INFO=''; C_BOLD=''
fi

log()  { printf '%s==>%s %s\n' "$C_INFO" "$C_RESET" "$*"; }
ok()   { printf '%s  ok%s %s\n' "$C_OK" "$C_RESET" "$*"; }
warn() { printf '%s  !!%s %s\n' "$C_ERR" "$C_RESET" "$*" >&2; }
die()  { printf '%serror:%s %s\n' "$C_ERR" "$C_RESET" "$*" >&2; exit 1; }

usage() {
  cat << 'USAGE'
sing-box installer for Alpine Linux and Debian/Ubuntu.

Installs sing-box and starts four inbounds with random credentials and random ports:
  * VLESS + REALITY (XTLS-Vision)  TCP
  * Hysteria2                      UDP
  * TUIC v5                        UDP
  * Snell v6                       TCP

Usage:
  ./sb.sh [44|64|46|66] [4|6] [action]

Mode (default 64):
  44  client links prefer IPv4, outbound prefers IPv4
  46  client links prefer IPv4, outbound prefers IPv6
  64  client links prefer IPv6, outbound prefers IPv4
  66  client links prefer IPv6, outbound prefers IPv6

IP family for links (default: dual stack):
  4   output only IPv4 addresses and links
  6   output only IPv6 addresses and links
  (omit) output both IPv4 and IPv6 when available

Actions:
  (none), --install   install (or repair) and start
  --show              print only import links
  --show d            print the detailed view (addresses, links, credentials)
  --client-config     write Clash, sing-box and Egern client configs
  --uninstall         stop and remove everything this script created

Examples:
  ./sb.sh 66            install mode 66, dual-stack links
  ./sb.sh 64 4          install mode 64, IPv4 links only
  ./sb.sh --show 6      print IPv6 import links only
  ./sb.sh --show d      detailed view
  SERVER=203.0.113.10 ./sb.sh --show

Ports are chosen randomly from 50000-59999 and kept on re-install.
The local firewall (ufw, firewalld or iptables) is opened automatically
when one is active. Cloud security groups must still be opened manually.
When a local firewall is active, outbound TCP 25, 465 and 587 are denied too
(set BLOCK_MAIL_PORTS=0 to skip or remove them).
Client configs are written to the state directory and contain credentials.
Always installs the latest stable sing-box release; re-running upgrades it.
Downloaded archives are verified against the release SHA-256 digest.
State lives under /root/sing-box (set SING_BOX_HOME to change it).
Supports systemd (Debian/Ubuntu), OpenRC (Alpine), or a background process.
USAGE
}

MODE=install
VARIANT=""
IP_FAMILY=""
DETAIL=0

for arg in "$@"; do
  case "$arg" in
    44|64|46|66) VARIANT=$arg ;;
    4|6) IP_FAMILY=$arg ;;
    d) DETAIL=1 ;;
    --install) MODE=install ;;
    --show) MODE=show ;;
    --client-config) MODE=client-config ;;
    --uninstall|--remove) MODE=uninstall ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $arg (try --help)" ;;
  esac
done
if [ "$DETAIL" -eq 1 ] && [ "$MODE" != show ]; then
  die "d is only valid with --show"
fi

# Resolve mode: explicit argument first, then saved mode, then default 64.
if [ -z "$VARIANT" ]; then
  if [ -s "$MODE_FILE" ]; then
    VARIANT=$(cat "$MODE_FILE" 2>/dev/null || true)
    case "$VARIANT" in 44|64|46|66) ;; *) VARIANT=64 ;; esac
  else
    VARIANT=64
  fi
fi
CLIENT_FAMILY=${VARIANT%?}
OUTBOUND_FAMILY=${VARIANT#?}
if [ "$OUTBOUND_FAMILY" = 6 ]; then
  OUTBOUND_STRATEGY=prefer_ipv6
else
  OUTBOUND_STRATEGY=prefer_ipv4
fi

case "$MODE" in
  show|client-config) ;;
  *) [ "$(id -u)" -eq 0 ] || die "must run as root (try: sudo $0)" ;;
esac

DISTRO=unknown
if [ -r /etc/os-release ]; then
  DISTRO=$(. /etc/os-release && printf '%s' "${ID:-unknown}")
fi
case "$DISTRO" in
  alpine)                 DISTRO_FAMILY=alpine ;;
  debian|ubuntu|raspbian) DISTRO_FAMILY=debian ;;
  *)
    if command -v apk >/dev/null 2>&1; then DISTRO_FAMILY=alpine
    elif command -v apt-get >/dev/null 2>&1; then DISTRO_FAMILY=debian
    else DISTRO_FAMILY=unknown; fi
    ;;
esac

if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  INIT=systemd
elif command -v rc-update >/dev/null 2>&1 && [ -d /etc/init.d ]; then
  INIT=openrc
else
  INIT=none
fi

install_deps() (
  log "installing dependencies"
  if [ "$DISTRO_FAMILY" = alpine ]; then
    apk add --no-cache ca-certificates curl openssl jq >/dev/null
  elif [ "$DISTRO_FAMILY" = debian ]; then
    export DEBIAN_FRONTEND=noninteractive
    # Compressed, isolated indexes and separate download/install steps keep
    # apt and dpkg from exceeding the memory limit of small containers.
    DEPS_TMP=$(mktemp -d /tmp/sing-box-deps.XXXXXX)
    trap 'rm -rf "$DEPS_TMP"' 0
    chmod 0755 "$DEPS_TMP"
    install -d -m 0755 "$DEPS_TMP/lists" "$DEPS_TMP/archives"
    set -- -o "Dir::State::lists=$DEPS_TMP/lists" \
      -o "Dir::Cache::archives=$DEPS_TMP/archives" \
      -o Dir::Cache::pkgcache= -o Dir::Cache::srcpkgcache= \
      -o Acquire::Languages=none -o Acquire::GzipIndexes=true \
      -o Acquire::CompressionTypes::Order::=gz -o APT::Cache-Start=8388608
    # A discontinued repository (for example bullseye-backports) makes apt-get
    # update exit non-zero even though the main repos were fetched. Keep going
    # with the lists that succeeded and report a clear error if install fails.
    if ! apt-get "$@" update -qq >/dev/null; then
      warn "apt-get update reported errors; continuing with available package lists"
    fi
    if ! apt-get "$@" install --download-only --no-install-recommends --no-upgrade \
      -y -qq ca-certificates curl openssl jq >/dev/null; then
      die "could not download dependencies with apt; remove discontinued entries such as bullseye-backports from /etc/apt/sources.list(.d), then retry"
    fi
    set -- "$DEPS_TMP"/archives/*.deb
    if [ -f "$1" ]; then
      dpkg -i "$@" >/dev/null || die "could not install downloaded dependencies"
    fi
  else
    die "no supported package manager found; install curl, openssl and jq manually"
  fi
  ok "ca-certificates, curl, openssl, jq"
)

ensure_deps() {
  missing=0
  for c in curl openssl jq; do
    command -v "$c" >/dev/null 2>&1 || missing=1
  done
  [ -d /etc/ssl/certs ] || missing=1
  [ "$missing" -eq 1 ] && install_deps
  command -v curl >/dev/null 2>&1 || die "curl is required"
  command -v openssl >/dev/null 2>&1 || die "openssl is required"
  command -v jq >/dev/null 2>&1 || die "jq is required"
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)        echo amd64 ;;
    aarch64|arm64)       echo arm64 ;;
    armv7l|armv7)        echo armv7 ;;
    armv6l|armv6)        echo armv6 ;;
    armv5l|armv5)        echo armv5 ;;
    i386|i486|i586|i686) echo 386 ;;
    riscv64)             echo riscv64 ;;
    loongarch64|loong64) echo loong64 ;;
    s390x)               echo s390x ;;
    ppc64le)             echo ppc64le ;;
    mips64el)            echo mips64le ;;
    mipsel)              echo mipsle ;;
    *) die "unsupported architecture: $(uname -m)" ;;
  esac
}

release_asset_digest() {
  _ver=$1
  _asset=$2
  _api="https://api.github.com/repos/SagerNet/sing-box/releases/tags/v${_ver}"
  _accept='Accept: application/vnd.github+json'
  _ua='User-Agent: sing-box-installer'
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    _json=$(printf 'header = "Authorization: Bearer %s"\n' "$GITHUB_TOKEN" | \
      curl -fsSL --retry 3 --connect-timeout 15 -K - -H "$_accept" -H "$_ua" "$_api" 2>/dev/null) || _json=""
  else
    _json=$(curl -fsSL --retry 3 --connect-timeout 15 -H "$_accept" -H "$_ua" "$_api" 2>/dev/null) || _json=""
  fi
  [ -n "$_json" ] || return 1
  printf '%s' "$_json" | jq -er --arg name "$_asset" \
    '.assets[] | select(.name == $name) | .digest // empty' 2>/dev/null
}

fetch_binary() {
  ARCH=$(detect_arch)
  BASE="https://github.com/SagerNet/sing-box/releases/download/v${SING_BOX_VERSION}"
  install -d -m 0755 "$BASE_DIR"
  TMP=$(mktemp -d "$BASE_DIR/dl.XXXXXX")

  if [ "$DISTRO_FAMILY" = alpine ]; then
    CANDIDATES="$ARCH-musl $ARCH"
  else
    CANDIDATES="$ARCH $ARCH-glibc $ARCH-musl"
  fi

  for variant in $CANDIDATES; do
    ASSET="sing-box-${SING_BOX_VERSION}-linux-${variant}.tar.gz"
    URL="$BASE/$ASSET"
    log "downloading sing-box $SING_BOX_VERSION ($variant)"
    if ! curl -fsSL --retry 3 --connect-timeout 15 -o "$TMP/sb.tar.gz" "$URL" 2>/dev/null; then
      warn "no release asset for $variant"
      continue
    fi
    if ! EXPECTED_DIGEST=$(release_asset_digest "$SING_BOX_VERSION" "$ASSET") || [ -z "$EXPECTED_DIGEST" ]; then
      rm -rf "$TMP"
      die "could not obtain the SHA-256 digest for $ASSET from GitHub (set GITHUB_TOKEN if the API is rate-limited)"
    fi
    case "$EXPECTED_DIGEST" in
      sha256:*) EXPECTED_SHA=${EXPECTED_DIGEST#sha256:} ;;
      *) rm -rf "$TMP"; die "unexpected digest format for $ASSET: $EXPECTED_DIGEST" ;;
    esac
    printf '%s' "$EXPECTED_SHA" | grep -Eq '^[0-9a-fA-F]{64}$' || {
      rm -rf "$TMP"
      die "invalid SHA-256 digest for $ASSET"
    }
    if ! ACTUAL_SHA=$(openssl dgst -sha256 "$TMP/sb.tar.gz" | awk '{print $NF}'); then
      rm -rf "$TMP"
      die "could not compute the SHA-256 checksum of $ASSET"
    fi
    ACTUAL_SHA=$(printf '%s' "$ACTUAL_SHA" | tr 'A-F' 'a-f')
    EXPECTED_SHA=$(printf '%s' "$EXPECTED_SHA" | tr 'A-F' 'a-f')
    if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
      rm -rf "$TMP"
      die "SHA-256 checksum mismatch for $ASSET (expected $EXPECTED_SHA, got $ACTUAL_SHA)"
    fi
    ok "verified SHA-256 checksum for $ASSET"
    if ! tar -xzf "$TMP/sb.tar.gz" -C "$TMP" 2>/dev/null; then
      warn "could not extract $variant archive"
      continue
    fi
    CANDIDATE=$(find "$TMP" -type f -name sing-box | head -n 1)
    [ -n "$CANDIDATE" ] || { warn "no binary in $variant archive"; continue; }
    chmod +x "$CANDIDATE"
    if RUNERR=$("$CANDIDATE" version 2>&1 >/dev/null); then
      install -m 0755 "$CANDIDATE" "$BIN_PATH"
      rm -rf "$TMP"
      ok "installed $BIN_PATH ($variant)"
      return 0
    fi
    warn "$variant binary does not run on this system: $RUNERR"
  done

  rm -rf "$TMP"
  die "could not obtain a working sing-box binary for $ARCH"
}

resolve_version() {
  log "resolving latest sing-box release"
  LATEST_URL=$(curl -fsSLI -o /dev/null -w '%{url_effective}' --retry 3 --connect-timeout 15 \
    https://github.com/SagerNet/sing-box/releases/latest 2>/dev/null) || LATEST_URL=""
  SING_BOX_VERSION=${LATEST_URL##*/v}
  case "$SING_BOX_VERSION" in
    ''|*[!0-9.]*) SING_BOX_VERSION=""; return 1 ;;
  esac
  ok "latest sing-box is $SING_BOX_VERSION"
}

ensure_binary() {
  if ! resolve_version; then
    [ -x "$BIN_PATH" ] || die "could not resolve the latest sing-box release"
    warn "could not resolve the latest sing-box release; keeping the installed binary"
    return 0
  fi
  if [ -x "$BIN_PATH" ]; then
    CURRENT=$("$BIN_PATH" version 2>/dev/null | awk '/^sing-box version/{print $3}') || CURRENT=""
    if [ "$CURRENT" = "$SING_BOX_VERSION" ]; then
      ok "sing-box $CURRENT already installed"
      return 0
    fi
    log "replacing sing-box ${CURRENT:-unknown} with $SING_BOX_VERSION"
  fi
  fetch_binary
}

ensure_dirs() {
  install -d -m 0755 "$CONF_DIR" "$LOG_DIR"
  chmod 0755 "$BASE_DIR"
}

# Clients keep working after a re-run because the saved credentials are written back.
reuse_credentials() {
  [ -s "$CONF_FILE" ] && [ -s "$REALITY_PUBLIC_FILE" ] || return 1
  saved_settings=$(jq -er '
    ([.inbounds[] | select(.type == "vless")][0]) as $vless |
    ([.inbounds[] | select(.type == "hysteria2")][0]) as $hy2 |
    ([.inbounds[] | select(.type == "snell")][0]) as $snell |
    [$vless.users[0].uuid, $vless.tls.reality.private_key,
     $vless.tls.reality.short_id[0], $hy2.users[0].password, $snell.psk] |
    if all(.[]; type == "string" and length > 0) then @tsv
    else error("missing saved credentials") end
  ' "$CONF_FILE" 2>/dev/null) || return 1
  IFS="$(printf '\t')" read -r VLESS_UUID REALITY_PRIVATE REALITY_SHORT_ID HY2_PASSWORD SNELL_PSK << SAVED
$saved_settings
SAVED
  REALITY_PUBLIC=$(cat "$REALITY_PUBLIC_FILE")
}

generate_credentials() {
  if reuse_credentials; then
    ok "keeping existing credentials"
    return 0
  fi
  [ ! -s "$CONF_FILE" ] || warn "could not read the existing credentials; clients must be updated"
  log "generating fresh credentials"
  VLESS_UUID=$("$BIN_PATH" generate uuid) || die "could not generate VLESS UUID"
  reality_keypair=$("$BIN_PATH" generate reality-keypair) || die "could not generate REALITY key pair"
  REALITY_PRIVATE=$(printf '%s\n' "$reality_keypair" | awk '/^PrivateKey:/{print $2}')
  REALITY_PUBLIC=$(printf '%s\n' "$reality_keypair" | awk '/^PublicKey:/{print $2}')
  [ -n "$VLESS_UUID" ] && [ -n "$REALITY_PRIVATE" ] && [ -n "$REALITY_PUBLIC" ] || die "invalid generated credentials"
  REALITY_SHORT_ID=$(openssl rand -hex 8) || die "could not generate REALITY short ID"
  HY2_PASSWORD=$(openssl rand -hex 16) || die "could not generate Hysteria2 password"
  SNELL_PSK=$(openssl rand -hex 32) || die "could not generate Snell key"
}

# Reads bound ports from /proc so no extra tools are needed.
port_in_use() {
  _phex=$(printf '%04X' "$1")
  for _pf in /proc/net/tcp /proc/net/tcp6 /proc/net/udp /proc/net/udp6; do
    [ -r "$_pf" ] || continue
    if awk -v h="$_phex" 'NR > 1 { split($2, a, ":"); if (toupper(a[2]) == h) found = 1 } END { exit !found }' "$_pf" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

random_free_port() {
  _excluded=$1
  _tries=0
  while [ "$_tries" -lt 200 ]; do
    _tries=$((_tries + 1))
    _rand_hex=$(openssl rand -hex 2) || return 1
    _rand=$((0x$_rand_hex))
    _candidate=$((PORT_MIN + _rand % (PORT_MAX - PORT_MIN + 1)))
    case " $_excluded " in
      *" $_candidate "*) continue ;;
    esac
    if ! port_in_use "$_candidate"; then
      printf '%s' "$_candidate"
      return 0
    fi
  done
  return 1
}

allocate_ports() {
  _used=""
  VLESS_PORT=$(random_free_port "$_used") || die "could not find a free port in $PORT_MIN-$PORT_MAX"
  _used="$_used $VLESS_PORT"
  HY2_PORT=$(random_free_port "$_used") || die "could not find a free port in $PORT_MIN-$PORT_MAX"
  _used="$_used $HY2_PORT"
  TUIC_PORT=$(random_free_port "$_used") || die "could not find a free port in $PORT_MIN-$PORT_MAX"
  _used="$_used $TUIC_PORT"
  SNELL_V6_PORT=$(random_free_port "$_used") || die "could not find a free port in $PORT_MIN-$PORT_MAX"
  ok "selected ports: VLESS $VLESS_PORT/tcp, Hysteria2 $HY2_PORT/udp, TUIC $TUIC_PORT/udp, Snell v6 $SNELL_V6_PORT/tcp"
}

# Reuse ports from an existing install when they are already in the random range.
load_existing_ports() {
  [ -s "$CONF_FILE" ] || return 1
  saved_ports=$(jq -er --argjson min "$PORT_MIN" --argjson max "$PORT_MAX" '
    ([.inbounds[] | select(.type == "vless")][0]) as $vless |
    ([.inbounds[] | select(.type == "hysteria2")][0]) as $hy2 |
    ([.inbounds[] | select(.type == "tuic")][0]) as $tuic |
    ([.inbounds[] | select(.type == "snell" and .version == 6)][0]) as $snell |
    [$vless.listen_port, $hy2.listen_port, $tuic.listen_port, $snell.listen_port] |
    if all(.[]; type == "number" and . >= $min and . <= $max) then @tsv
    else error("ports missing or out of range") end
  ' "$CONF_FILE" 2>/dev/null) || return 1
  IFS="$(printf '\t')" read -r _vp _hp _tp _sp << PORTS
$saved_ports
PORTS
  if [ -z "$_vp" ] || [ -z "$_hp" ] || [ -z "$_tp" ] || [ -z "$_sp" ]; then
    return 1
  fi
  if [ "$_vp" = "$_hp" ] || [ "$_vp" = "$_tp" ] || [ "$_vp" = "$_sp" ] || \
     [ "$_hp" = "$_tp" ] || [ "$_hp" = "$_sp" ] || [ "$_tp" = "$_sp" ]; then
    return 1
  fi
  VLESS_PORT=$_vp
  HY2_PORT=$_hp
  TUIC_PORT=$_tp
  SNELL_V6_PORT=$_sp
  ok "keeping existing ports: VLESS $VLESS_PORT/tcp, Hysteria2 $HY2_PORT/udp, TUIC $TUIC_PORT/udp, Snell v6 $SNELL_V6_PORT/tcp"
  return 0
}

write_config() (
  umask 077
  # Set permissions before writing, including when replacing an existing file.
  touch "$CONF_FILE" "$REALITY_PUBLIC_FILE" "$TLS_CERT_FILE" "$TLS_KEY_FILE"
  chmod 600 "$CONF_FILE" "$REALITY_PUBLIC_FILE" "$TLS_CERT_FILE" "$TLS_KEY_FILE"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "$TLS_KEY_FILE" -out "$TLS_CERT_FILE" -days 3650 \
    -subj "/CN=$SNI" -addext "subjectAltName=DNS:$SNI" >/dev/null 2>&1 \
    || die "could not generate the TLS certificate"
  # Generated UUIDs, hex keys and base64url keys are safe in JSON strings.
  # Feed credentials through stdin so they do not appear in process arguments.
  jq . > "$CONF_FILE" << CONFIG
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "dns": {
    "servers": [
      {
        "type": "local",
        "tag": "dns-local"
      }
    ],
    "final": "dns-local",
    "strategy": "$OUTBOUND_STRATEGY"
  },
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-reality-in",
      "listen": "::",
      "listen_port": $VLESS_PORT,
      "users": [
        {
          "name": "default",
          "uuid": "$VLESS_UUID",
          "flow": "xtls-rprx-vision"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "$SNI",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "$SNI",
            "server_port": 443
          },
          "private_key": "$REALITY_PRIVATE",
          "short_id": [
            "$REALITY_SHORT_ID"
          ]
        }
      },
      "multiplex": {
        "enabled": true
      }
    },
    {
      "type": "hysteria2",
      "tag": "hy2-in",
      "listen": "::",
      "listen_port": $HY2_PORT,
      "ignore_client_bandwidth": true,
      "users": [
        {
          "name": "default",
          "password": "$HY2_PASSWORD"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "$SNI",
        "alpn": [
          "h3"
        ],
        "certificate_path": "$TLS_CERT_FILE",
        "key_path": "$TLS_KEY_FILE"
      }
    },
    {
      "type": "tuic",
      "tag": "tuic-in",
      "listen": "::",
      "listen_port": $TUIC_PORT,
      "users": [
        {
          "name": "default",
          "uuid": "$VLESS_UUID",
          "password": "$HY2_PASSWORD"
        }
      ],
      "congestion_control": "bbr",
      "tls": {
        "enabled": true,
        "server_name": "$SNI",
        "alpn": [
          "h3"
        ],
        "certificate_path": "$TLS_CERT_FILE",
        "key_path": "$TLS_KEY_FILE"
      }
    },
    {
      "type": "snell",
      "tag": "snell-v6-in",
      "listen": "::",
      "listen_port": $SNELL_V6_PORT,
      "version": 6,
      "psk": "$SNELL_PSK",
      "mode": "default"
    }
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "rules": [
      {
        "network": "udp",
        "action": "sniff",
        "sniffer": ["quic"]
      },
      {
        "protocol": "quic",
        "action": "reject"
      },
      {
        "network": "udp",
        "port": 443,
        "action": "reject"
      }
    ],
    "final": "direct",
    "default_domain_resolver": {
      "server": "dns-local",
      "strategy": "$OUTBOUND_STRATEGY"
    }
  }
}
CONFIG
  printf '%s\n' "$REALITY_PUBLIC" > "$REALITY_PUBLIC_FILE"
)

load_credentials() {
  command -v jq >/dev/null 2>&1 || die "jq is required to read the saved configuration"
  client_settings=$(jq -er '
    ([.inbounds[] | select(.type == "vless")][0]) as $vless |
    ([.inbounds[] | select(.type == "hysteria2")][0]) as $hy2 |
    ([.inbounds[] | select(.type == "tuic")][0]) as $tuic |
    ([.inbounds[] | select(.type == "snell" and .version == 6)][0]) as $snell |
    [$vless.users[0].uuid, $vless.tls.server_name,
     $vless.tls.reality.short_id[0], $hy2.users[0].password, $snell.psk] as $strs |
    [$vless.listen_port, $hy2.listen_port, $tuic.listen_port, $snell.listen_port] as $ports |
    if all($strs[]; type == "string" and length > 0) and all($ports[]; type == "number" and . > 0) then
      ($strs + $ports | @tsv)
    else error("missing client settings") end
  ' "$CONF_FILE") || die "could not read credentials from $CONF_FILE"
  [ -n "$client_settings" ] || die "no client credentials found in $CONF_FILE"
  IFS="$(printf '\t')" read -r VLESS_UUID SNI REALITY_SHORT_ID HY2_PASSWORD SNELL_PSK VLESS_PORT HY2_PORT TUIC_PORT SNELL_V6_PORT << SETTINGS
$client_settings
SETTINGS
  [ -s "$REALITY_PUBLIC_FILE" ] || die "missing $REALITY_PUBLIC_FILE; re-run sb.sh to generate credentials"
  REALITY_PUBLIC=$(cat "$REALITY_PUBLIC_FILE")
}

check_reality_dest() {
  log "checking REALITY destination $SNI:$REALITY_DEST_PORT"
  if command -v timeout >/dev/null 2>&1; then
    REALITY_CHECK=$(timeout 10 openssl s_client -connect "$SNI:$REALITY_DEST_PORT" \
        -servername "$SNI" -alpn h2 </dev/null 2>/dev/null || true)
  else
    REALITY_CHECK=$(openssl s_client -connect "$SNI:$REALITY_DEST_PORT" \
        -servername "$SNI" -alpn h2 </dev/null 2>/dev/null || true)
  fi
  case "$REALITY_CHECK" in
    *TLSv1.3*) ok "destination speaks TLS 1.3" ;;
    *) warn "could not confirm TLS 1.3 from $SNI -- REALITY clients may fail" ;;
  esac
}

# Runs before every start because a container restart resets these settings. Writes
# fail harmlessly where /proc/sys is read-only. Limiting unsent data drops the queue
# that builds when a fast download outruns the client, leaving data in flight alone.
# 1 MiB keeps the socket sending while a CPU quota has sing-box paused.
# The values come from cat because the kernel returns EOF to byte-wise shell reads.
TUNE_COMMAND='for f in /proc/sys/net/ipv4/tcp_rmem /proc/sys/net/ipv4/tcp_wmem; do set -- $(cat "$f" 2>/dev/null); [ "$#" -eq 3 ] && [ "$3" -gt '"$TCP_BUFFER_MAX"' ] && { echo "$1 $2 '"$TCP_BUFFER_MAX"'" > "$f"; } 2>/dev/null; done; { echo 1048576 > /proc/sys/net/ipv4/tcp_notsent_lowat; } 2>/dev/null; :'

rotate_logs() {
  [ -f "$LOG_FILE" ] || return 0
  size=$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)
  [ "$size" -gt "$LOG_MAX_BYTES" ] || return 0
  if tail -c "$LOG_KEEP_BYTES" "$LOG_FILE" > "$LOG_FILE.tmp" 2>/dev/null; then
    cat "$LOG_FILE.tmp" > "$LOG_FILE"
  fi
  rm -f "$LOG_FILE.tmp"
}

# The pid file outlives a reboot, and by then its pid can belong to another process:
# kill -0 alone passed for such a pid and the rotator was never started again.
rotator_running() {
  _rp=$(cat "$ROTATOR_PID_FILE" 2>/dev/null) || return 1
  case "$_rp" in ''|*[!0-9]*) return 1 ;; esac
  [ -r "/proc/$_rp/cmdline" ] && tr '\0' ' ' < "/proc/$_rp/cmdline" | grep -q 'log-rotator'
}

start_rotator() {
  if rotator_running; then
    return 0
  fi
  nohup sh -c '
    while :; do
      sleep 600
      [ -f "$1" ] || continue
      size=$(wc -c < "$1" 2>/dev/null || echo 0)
      [ "$size" -gt "$2" ] || continue
      if tail -c "$3" "$1" > "$1.tmp" 2>/dev/null; then
        cat "$1.tmp" > "$1"
      fi
      rm -f "$1.tmp"
    done
  ' log-rotator "$LOG_FILE" "$LOG_MAX_BYTES" "$LOG_KEEP_BYTES" >/dev/null 2>&1 &
  echo $! > "$ROTATOR_PID_FILE"
  rotate_logs
}

stop_rotator() {
  if rotator_running; then
    kill "$(cat "$ROTATOR_PID_FILE")" 2>/dev/null || true
  fi
  rm -f "$ROTATOR_PID_FILE"
}

stop_existing() {
  case "$INIT" in
    systemd) systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true ;;
    openrc)  rc-service "$SERVICE_NAME" stop >/dev/null 2>&1 || true ;;
  esac
  if [ -f "$PID_FILE" ]; then
    old_pid=$(cat "$PID_FILE")
    kill "$old_pid" 2>/dev/null || true
    i=0
    while kill -0 "$old_pid" 2>/dev/null && [ "$i" -lt 10 ]; do
      sleep 1
      i=$((i + 1))
    done
    rm -f "$PID_FILE"
  fi
  stop_rotator
}

install_service() {
  case "$INIT" in
    systemd)
      cat > "/etc/systemd/system/${SERVICE_NAME}.service" << UNIT
[Unit]
Description=sing-box service
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target
StartLimitIntervalSec=0

[Service]
Type=simple
ExecStartPre=-/bin/sh -c '$(printf '%s' "$TUNE_COMMAND" | sed 's/\$/$$/g')'
ExecStart=$BIN_PATH run -c $CONF_FILE
Environment=GOMEMLIMIT=$GO_MEMORY_LIMIT
Environment=GODEBUG=disablethp=1
Restart=always
RestartSec=3s
LimitNOFILE=infinity
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE CAP_NET_RAW

[Install]
WantedBy=multi-user.target
UNIT
      systemctl daemon-reload
      systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
      ok "systemd unit installed"
      ;;
    openrc)
      sed -e "s|@BIN@|$BIN_PATH|g" \
          -e "s|@CONF@|$CONF_FILE|g" \
          -e "s|@LOG@|$LOG_FILE|g" \
          -e "s|@RPID@|$ROTATOR_PID_FILE|g" \
          -e "s|@RMAX@|$LOG_MAX_BYTES|g" \
          -e "s|@RKEEP@|$LOG_KEEP_BYTES|g" \
          -e "s|@TUNE@|$(printf '%s' "$TUNE_COMMAND" | sed 's/[&\\|]/\\&/g')|g" \
          -e "s|@GOMEMLIMIT@|$GO_MEMORY_LIMIT|g" > "/etc/init.d/$SERVICE_NAME" << 'INITD'
#!/sbin/openrc-run

name="sing-box"
description="sing-box proxy server"

supervisor="supervise-daemon"
command="@BIN@"
command_args="run -c @CONF@"
output_log="@LOG@"
error_log="@LOG@"
respawn_delay=3
respawn_max=0

export GOMEMLIMIT="@GOMEMLIMIT@"
export GODEBUG="disablethp=1"

rotator_pid="@RPID@"

# The pid file outlives a reboot, so check that its pid is still the rotator.
rotator_running() {
  _rp=$(cat "$rotator_pid" 2>/dev/null) || return 1
  case "$_rp" in ''|*[!0-9]*) return 1 ;; esac
  [ -r "/proc/$_rp/cmdline" ] && tr '\0' ' ' < "/proc/$_rp/cmdline" | grep -q 'log-rotator'
}

start_pre() {
  @TUNE@
  if rotator_running; then
    return 0
  fi
  nohup sh -c '
    while :; do
      sleep 600
      [ -f "$1" ] || continue
      size=$(wc -c < "$1" 2>/dev/null || echo 0)
      [ "$size" -gt "$2" ] || continue
      if tail -c "$3" "$1" > "$1.tmp" 2>/dev/null; then
        cat "$1.tmp" > "$1"
      fi
      rm -f "$1.tmp"
    done
  ' log-rotator "@LOG@" @RMAX@ @RKEEP@ >/dev/null 2>&1 &
  echo $! > "$rotator_pid"
  return 0
}

stop_post() {
  if rotator_running; then
    kill "$(cat "$rotator_pid")" 2>/dev/null
  fi
  rm -f "$rotator_pid"
  return 0
}

depend() {
  need net
  after firewall
}
INITD
      chmod 0755 "/etc/init.d/$SERVICE_NAME"
      rc-update add "$SERVICE_NAME" default >/dev/null 2>&1
      ok "openrc service installed"
      ;;
    none)
      warn "no init system found; sing-box will run as a background process"
      ;;
  esac
}

start_service() {
  case "$INIT" in
    systemd) systemctl start "$SERVICE_NAME" ;;
    openrc)  rc-service "$SERVICE_NAME" start >/dev/null 2>&1 ;;
    none)
      sh -c "$TUNE_COMMAND" || :
      GOMEMLIMIT="$GO_MEMORY_LIMIT" GODEBUG=disablethp=1 nohup sh -c '
        trap "kill \$child 2>/dev/null; wait \$child; exit 0" TERM
        while :; do
          "$1" run -c "$2" >>"$3" 2>&1 &
          child=$!
          wait "$child"
          sleep 3
        done
      ' sing-box-supervisor "$BIN_PATH" "$CONF_FILE" "$LOG_FILE" >/dev/null 2>&1 &
      echo $! > "$PID_FILE"
      start_rotator
      ;;
  esac
}

verify_listening() {
  sleep 2
  failed=0
  for p in "$VLESS_PORT/tcp" "$HY2_PORT/udp" "$TUIC_PORT/udp" "$SNELL_V6_PORT/tcp"; do
    port=${p%/*}
    proto=${p#*/}
    if command -v ss >/dev/null 2>&1; then
      if [ "$proto" = tcp ]; then ss_flags=-lnt; else ss_flags=-lnu; fi
      ss "$ss_flags" 2>/dev/null | grep -qE "[:.]${port}[[:space:]]" || failed=1
    elif command -v netstat >/dev/null 2>&1; then
      netstat -an 2>/dev/null | grep -qE "^$proto.*[:.]${port}[[:space:]]" || failed=1
    elif command -v lsof >/dev/null 2>&1; then
      if [ "$proto" = tcp ]; then
        lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1 || failed=1
      else
        lsof -nP -iUDP:"$port" >/dev/null 2>&1 || failed=1
      fi
    fi
  done
  if [ "$failed" -eq 1 ]; then
    warn "one or more ports are not listening -- check the logs:"
    if [ "$INIT" = systemd ]; then
      printf '  journalctl -u %s -n 50 --no-pager\n' "$SERVICE_NAME"
    else
      printf '  tail -n 50 %s\n' "$LOG_FILE"
    fi
    exit 1
  fi
  ok "listening on $VLESS_PORT/tcp, $HY2_PORT/udp, $TUIC_PORT/udp and $SNELL_V6_PORT/tcp"
}

public_ip() {
  for url in https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
    ip=$(curl -4 -fsS --connect-timeout 3 --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]') || ip=""
    case "$ip" in
      *[!0-9a-fA-F:.]*|"") continue ;;
      *) printf '%s' "$ip"; return 0 ;;
    esac
  done
  return 1
}

public_ipv6() {
  for url in https://api6.ipify.org https://ifconfig.me/ip https://icanhazip.com; do
    ip6=$(curl -6 -fsS --connect-timeout 3 --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]') || ip6=""
    case "$ip6" in
      *[!0-9a-fA-F:]*|"") continue ;;
      *:*) printf '%s' "$ip6"; return 0 ;;
    esac
  done
  return 1
}

print_section() {
  section_head="-- $1  $2 "
  section_fill=$((56 - ${#section_head}))
  section_rule=$(printf '%s' '--------------------------------------------------------' | cut -c1-"$section_fill")
  printf '\n%s%s%s%s\n' "$C_BOLD" "$section_head" "$section_rule" "$C_RESET"
}

detect_server() {
  [ -z "$SERVER" ] || return 0
  if [ -z "$SERVER_IPV4" ] && [ -z "$SERVER_IPV6" ]; then
    SERVER_IPV4=$(public_ip) || SERVER_IPV4=""
    SERVER_IPV6=$(public_ipv6) || SERVER_IPV6=""
  fi
  return 0
}

uri_host() {
  case "$1" in
    *:*) printf '[%s]' "$1" ;;
    *)   printf '%s' "$1" ;;
  esac
}

# Builds one "family address" line per selected target into $TARGETS.
build_link_targets() {
  detect_server
  TARGETS=""
  if [ -n "$SERVER" ]; then
    case "$SERVER" in
      *:*) _bt_fam=6 ;;
      *)   _bt_fam=4 ;;
    esac
    TARGETS="$_bt_fam $SERVER"
    if [ -n "$IP_FAMILY" ] && [ "$IP_FAMILY" != "$_bt_fam" ]; then
      warn "SERVER=$SERVER is IPv$_bt_fam but IP family $IP_FAMILY was requested; using SERVER"
    fi
    return 0
  fi
  if [ -n "$IP_FAMILY" ]; then
    if [ "$IP_FAMILY" = 4 ]; then
      if [ -n "$SERVER_IPV4" ]; then TARGETS="4 $SERVER_IPV4"; fi
    else
      if [ -n "$SERVER_IPV6" ]; then TARGETS="6 $SERVER_IPV6"; fi
    fi
  elif [ "$CLIENT_FAMILY" = 6 ]; then
    if [ -n "$SERVER_IPV6" ]; then TARGETS="6 $SERVER_IPV6"; fi
    if [ -n "$SERVER_IPV4" ]; then
      if [ -n "$TARGETS" ]; then TARGETS="$TARGETS
4 $SERVER_IPV4"; else TARGETS="4 $SERVER_IPV4"; fi
    fi
  else
    if [ -n "$SERVER_IPV4" ]; then TARGETS="4 $SERVER_IPV4"; fi
    if [ -n "$SERVER_IPV6" ]; then
      if [ -n "$TARGETS" ]; then TARGETS="$TARGETS
6 $SERVER_IPV6"; else TARGETS="6 $SERVER_IPV6"; fi
    fi
  fi
  [ -n "$TARGETS" ] || return 1
  return 0
}

# Original detailed layout: addresses, links and credentials on separate lines.
show_links_detailed() {
  load_credentials
  build_link_targets || die "could not determine the server's public IP; set SERVER=<address>"
  printf '\n%s========================================================%s\n' "$C_BOLD" "$C_RESET"
  printf '%s  sing-box is running%s\n' "$C_BOLD" "$C_RESET"
  printf '%s========================================================%s\n' "$C_BOLD" "$C_RESET"
  _d_v4=""
  _d_v6=""
  while IFS=' ' read -r _t_fam _t_addr; do
    [ -n "$_t_addr" ] || continue
    case "$_t_fam" in
      4) _d_v4=$_t_addr ;;
      6) _d_v6=$_t_addr ;;
    esac
  done << TARGETS
$TARGETS
TARGETS
  if [ -n "$_d_v4" ]; then
    printf '  ipv4        %s\n' "$_d_v4"
  fi
  if [ -n "$_d_v6" ]; then
    printf '  ipv6        %s\n' "$_d_v6"
  fi

  print_section "VLESS + REALITY" "$VLESS_PORT/tcp"
  while IFS=' ' read -r _t_fam _t_addr; do
    [ -n "$_t_addr" ] || continue
    _t_host=$(uri_host "$_t_addr")
    printf '  vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp#reality-v%s\n' \
      "$VLESS_UUID" "$_t_host" "$VLESS_PORT" "$SNI" "$REALITY_PUBLIC" "$REALITY_SHORT_ID" "$_t_fam"
  done << TARGETS
$TARGETS
TARGETS
  printf '  uuid        %s\n' "$VLESS_UUID"
  printf '  public key  %s\n' "$REALITY_PUBLIC"
  printf '  short id    %s\n' "$REALITY_SHORT_ID"
  printf '  sni         %s\n' "$SNI"

  print_section "Hysteria2" "$HY2_PORT/udp"
  while IFS=' ' read -r _t_fam _t_addr; do
    [ -n "$_t_addr" ] || continue
    _t_host=$(uri_host "$_t_addr")
    printf '  hysteria2://%s@%s:%s?sni=%s&alpn=h3&insecure=1#hysteria2-v%s\n' \
      "$HY2_PASSWORD" "$_t_host" "$HY2_PORT" "$SNI" "$_t_fam"
  done << TARGETS
$TARGETS
TARGETS
  printf '  password    %s\n' "$HY2_PASSWORD"
  printf '  sni         %s\n' "$SNI"

  print_section "TUIC v5" "$TUIC_PORT/udp"
  while IFS=' ' read -r _t_fam _t_addr; do
    [ -n "$_t_addr" ] || continue
    _t_host=$(uri_host "$_t_addr")
    printf '  tuic://%s:%s@%s:%s?sni=%s&alpn=h3&congestion_control=bbr&udp_relay_mode=native&allow_insecure=1#tuic-v%s\n' \
      "$VLESS_UUID" "$HY2_PASSWORD" "$_t_host" "$TUIC_PORT" "$SNI" "$_t_fam"
  done << TARGETS
$TARGETS
TARGETS
  printf '  uuid        %s\n' "$VLESS_UUID"
  printf '  password    %s\n' "$HY2_PASSWORD"
  printf '  sni         %s\n' "$SNI"

  print_section "Snell v6" "$SNELL_V6_PORT/tcp"
  while IFS=' ' read -r _t_fam _t_addr; do
    [ -n "$_t_addr" ] || continue
    printf '  snell-v6 = snell, %s, %s, psk=%s, version=6, reuse=true\n' \
      "$_t_addr" "$SNELL_V6_PORT" "$SNELL_PSK"
  done << TARGETS
$TARGETS
TARGETS
  printf '  psk         %s\n' "$SNELL_PSK"

  printf '\n%s========================================================%s\n\n' "$C_BOLD" "$C_RESET"
}

# Link-only output for --show: one importable entry per line, nothing else.
show_links_only() {
  load_credentials
  build_link_targets || die "could not determine the server's public IP; set SERVER=<address>"
  while IFS=' ' read -r _t_fam _t_addr; do
    [ -n "$_t_addr" ] || continue
    _t_host=$(uri_host "$_t_addr")
    printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp#reality-v%s\n' \
      "$VLESS_UUID" "$_t_host" "$VLESS_PORT" "$SNI" "$REALITY_PUBLIC" "$REALITY_SHORT_ID" "$_t_fam"
  done << TARGETS
$TARGETS
TARGETS
  while IFS=' ' read -r _t_fam _t_addr; do
    [ -n "$_t_addr" ] || continue
    _t_host=$(uri_host "$_t_addr")
    printf 'hysteria2://%s@%s:%s?sni=%s&alpn=h3&insecure=1#hysteria2-v%s\n' \
      "$HY2_PASSWORD" "$_t_host" "$HY2_PORT" "$SNI" "$_t_fam"
  done << TARGETS
$TARGETS
TARGETS
  while IFS=' ' read -r _t_fam _t_addr; do
    [ -n "$_t_addr" ] || continue
    _t_host=$(uri_host "$_t_addr")
    printf 'tuic://%s:%s@%s:%s?sni=%s&alpn=h3&congestion_control=bbr&udp_relay_mode=native&allow_insecure=1#tuic-v%s\n' \
      "$VLESS_UUID" "$HY2_PASSWORD" "$_t_host" "$TUIC_PORT" "$SNI" "$_t_fam"
  done << TARGETS
$TARGETS
TARGETS
  while IFS=' ' read -r _t_fam _t_addr; do
    [ -n "$_t_addr" ] || continue
    printf 'snell-v6 = snell, %s, %s, psk=%s, version=6, reuse=true\n' \
      "$_t_addr" "$SNELL_V6_PORT" "$SNELL_PSK"
  done << TARGETS
$TARGETS
TARGETS
}

# Real IPs for China and LAN answers from 223.5.5.5, fake IPs for everything else,
# so proxied traffic keeps its domain and is resolved on the server. A route
# "resolve" action cannot do this: it hands the proxy the possibly poisoned IP.
# An empty AAAA answer is returned as is, or an IPv4-only China site would get a
# fake IPv6 address and could end up on the proxy. $1 adds platform differences.
singbox_client_config() {
  jq "$1" << CONFIG
{
  "log": {
    "level": "warn",
    "timestamp": true
  },
  "dns": {
    "servers": [
      {
        "type": "udp",
        "tag": "dns-ali",
        "server": "223.5.5.5"
      },
      {
        "type": "local",
        "tag": "dns-local"
      },
      {
        "type": "fakeip",
        "tag": "dns-fake",
        "inet4_range": "198.18.0.0/15",
        "inet6_range": "fc00::/18"
      }
    ],
    "rules": [
      {
        "domain_suffix": ["lan", "local", "home.arpa"],
        "server": "dns-local"
      },
      {
        "query_type": ["HTTPS", "SVCB"],
        "action": "predefined"
      },
      {
        "query_type": ["A", "AAAA"],
        "action": "evaluate",
        "server": "dns-ali"
      },
      {
        "match_response": true,
        "rule_set": "geoip-cn",
        "action": "respond"
      },
      {
        "match_response": true,
        "ip_is_private": true,
        "action": "respond"
      },
      {
        "type": "logical",
        "mode": "and",
        "rules": [
          {
            "query_type": "AAAA"
          },
          {
            "match_response": true,
            "response_rcode": "NOERROR"
          },
          {
            "match_response": true,
            "ip_accept_any": true,
            "invert": true
          }
        ],
        "action": "respond"
      },
      {
        "query_type": ["A", "AAAA"],
        "server": "dns-fake"
      }
    ],
    "final": "dns-ali"
  },
  "http_clients": [
    {
      "tag": "via-proxy",
      "detour": "PROXY"
    }
  ],
  "inbounds": [
    {
      "type": "tun",
      "tag": "tun-in",
      "address": ["172.19.0.1/30", "fdfe:dcba:9876::1/126"],
      "auto_route": true
    }
  ],
  "outbounds": [
    {
      "type": "selector",
      "tag": "PROXY",
      "outbounds": ["reality", "hysteria2", "tuic", "snell-v6"],
      "default": "reality"
    },
    {
      "type": "vless",
      "tag": "reality",
      "server": "$SERVER",
      "server_port": $VLESS_PORT,
      "uuid": "$VLESS_UUID",
      "flow": "xtls-rprx-vision",
      "tls": {
        "enabled": true,
        "server_name": "$SNI",
        "utls": {
          "enabled": true,
          "fingerprint": "chrome"
        },
        "reality": {
          "enabled": true,
          "public_key": "$REALITY_PUBLIC",
          "short_id": "$REALITY_SHORT_ID"
        }
      },
      "multiplex": {
        "enabled": true,
        "protocol": "h2mux",
        "max_connections": 4,
        "min_streams": 4,
        "padding": true
      }
    },
    {
      "type": "hysteria2",
      "tag": "hysteria2",
      "server": "$SERVER",
      "server_port": $HY2_PORT,
      "password": "$HY2_PASSWORD",
      "tls": {
        "enabled": true,
        "server_name": "$SNI",
        "insecure": true,
        "alpn": ["h3"]
      }
    },
    {
      "type": "tuic",
      "tag": "tuic",
      "server": "$SERVER",
      "server_port": $TUIC_PORT,
      "uuid": "$VLESS_UUID",
      "password": "$HY2_PASSWORD",
      "congestion_control": "bbr",
      "udp_relay_mode": "native",
      "tls": {
        "enabled": true,
        "server_name": "$SNI",
        "insecure": true,
        "alpn": ["h3"]
      }
    },
    {
      "type": "snell",
      "tag": "snell-v6",
      "server": "$SERVER",
      "server_port": $SNELL_V6_PORT,
      "version": 6,
      "psk": "$SNELL_PSK",
      "reuse": true
    },
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "rules": [
      {
        "action": "sniff"
      },
      {
        "protocol": "dns",
        "action": "hijack-dns"
      },
      {
        "ip_is_private": true,
        "outbound": "direct"
      },
      {
        "rule_set": "geoip-cn",
        "outbound": "direct"
      }
    ],
    "rule_set": [
      {
        "type": "remote",
        "tag": "geoip-cn",
        "format": "binary",
        "url": "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs"
      }
    ],
    "final": "PROXY",
    "auto_detect_interface": true,
    "default_domain_resolver": "dns-ali",
    "default_http_client": "via-proxy"
  },
  "experimental": {
    "cache_file": {
      "enabled": true,
      "store_fakeip": true
    }
  }
}
CONFIG
}

# Sends LAN traffic around the TUN so devices on the LAN can reach this one.
# 172.19.0.0/16 stays routed because it holds the TUN's own address.
SINGBOX_LAN_ROUTES='.inbounds[0].route_exclude_address = [
  "10.0.0.0/8", "169.254.0.0/16", "172.16.0.0/15", "172.18.0.0/16",
  "172.20.0.0/14", "172.24.0.0/13", "192.168.0.0/16"
]'

singbox_client_pc() {
  singbox_client_config "$SINGBOX_LAN_ROUTES | .inbounds[0].strict_route = true"
}

singbox_client_android() {
  singbox_client_config "$SINGBOX_LAN_ROUTES"
}

singbox_client_ios() {
  singbox_client_config .
}

# mihomo has no Snell v6 client, so that node is left out.
clash_client_common() {
  cat << CONFIG
# Written by sb.sh. Contains credentials, so keep this file private.
mode: rule
log-level: warning
ipv6: true
unified-delay: true
profile:
  store-selected: true
  store-fake-ip: true
geo-auto-update: true
geo-update-interval: 168
geox-url:
  mmdb: "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/country-lite.mmdb"
dns:
  enable: true
  ipv6: true
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  fake-ip-filter:
    - "+.lan"
    - "+.local"
    - "+.home.arpa"
    - "+.msftconnecttest.com"
    - "+.msftncsi.com"
  default-nameserver:
    - 223.5.5.5
  nameserver:
    - 223.5.5.5
  nameserver-policy:
    "+.lan": system
    "+.local": system
    "+.home.arpa": system
proxies:
  - name: reality
    type: vless
    server: "$SERVER"
    port: $VLESS_PORT
    uuid: "$VLESS_UUID"
    flow: xtls-rprx-vision
    packet-encoding: xudp
    udp: true
    tls: true
    servername: "$SNI"
    client-fingerprint: chrome
    reality-opts:
      public-key: "$REALITY_PUBLIC"
      short-id: "$REALITY_SHORT_ID"
    smux:
      enabled: true
      protocol: h2mux
      max-connections: 4
      min-streams: 4
      padding: true
  - name: hysteria2
    type: hysteria2
    server: "$SERVER"
    port: $HY2_PORT
    password: "$HY2_PASSWORD"
    sni: "$SNI"
    skip-cert-verify: true
    alpn:
      - h3
  - name: tuic
    type: tuic
    server: "$SERVER"
    port: $TUIC_PORT
    uuid: "$VLESS_UUID"
    password: "$HY2_PASSWORD"
    congestion-controller: bbr
    udp-relay-mode: native
    sni: "$SNI"
    skip-cert-verify: true
    alpn:
      - h3
proxy-groups:
  - name: PROXY
    type: select
    proxies:
      - reality
      - hysteria2
      - tuic
rules:
  - IP-CIDR,10.0.0.0/8,DIRECT
  - IP-CIDR,127.0.0.0/8,DIRECT
  - IP-CIDR,169.254.0.0/16,DIRECT
  - IP-CIDR,172.16.0.0/12,DIRECT
  - IP-CIDR,192.168.0.0/16,DIRECT
  - IP-CIDR6,::1/128,DIRECT
  - IP-CIDR6,fc00::/7,DIRECT
  - IP-CIDR6,fe80::/10,DIRECT
  - GEOIP,CN,DIRECT
  - MATCH,PROXY
CONFIG
}

clash_client_pc() {
  clash_client_common
  cat << 'CONFIG'
mixed-port: 7890
tun:
  enable: true
  auto-route: true
  auto-detect-interface: true
  strict-route: true
  dns-hijack:
    - any:53
    - tcp://any:53
  route-exclude-address:
    - 10.0.0.0/8
    - 169.254.0.0/16
    - 172.16.0.0/12
    - 192.168.0.0/16
CONFIG
}

# No local proxy port: other apps on a phone could find and use it.
clash_client_mobile() {
  clash_client_common
  cat << 'CONFIG'
find-process-mode: "off"
tun:
  enable: true
  auto-route: true
  auto-detect-interface: true
  dns-hijack:
    - any:53
    - tcp://any:53
CONFIG
}

# Egern has no Snell v6 client, and is only available on Apple devices.
egern_client() {
  cat << CONFIG
# Written by sb.sh. Contains credentials, so keep this file private.
ipv6: true
hijack_dns:
  - "*"
real_ip_domains:
  - "*.lan"
  - "*.local"
  - "*.home.arpa"
dns:
  bootstrap:
    - 223.5.5.5
  forward:
    - domain_suffix:
        match: lan
        value: system
    - domain_suffix:
        match: local
        value: system
    - domain_suffix:
        match: home.arpa
        value: system
proxies:
  - vless:
      name: reality
      server: "$SERVER"
      port: $VLESS_PORT
      user_id: "$VLESS_UUID"
      flow: xtls-rprx-vision
      udp_relay: true
      transport:
        tls:
          sni: "$SNI"
          reality:
            public_key: "$REALITY_PUBLIC"
            short_id: "$REALITY_SHORT_ID"
  - hysteria2:
      name: hysteria2
      server: "$SERVER"
      port: $HY2_PORT
      auth: "$HY2_PASSWORD"
      sni: "$SNI"
      skip_tls_verify: true
  - tuic:
      name: tuic
      server: "$SERVER"
      port: $TUIC_PORT
      uuid: "$VLESS_UUID"
      password: "$HY2_PASSWORD"
      udp_relay_mode: native
      alpn:
        - h3
      sni: "$SNI"
      skip_tls_verify: true
policy_groups:
  - select:
      name: PROXY
      policies:
        - reality
        - hysteria2
        - tuic
rules:
  - ip_cidr:
      match: 10.0.0.0/8
      policy: DIRECT
  - ip_cidr:
      match: 127.0.0.0/8
      policy: DIRECT
  - ip_cidr:
      match: 169.254.0.0/16
      policy: DIRECT
  - ip_cidr:
      match: 172.16.0.0/12
      policy: DIRECT
  - ip_cidr:
      match: 192.168.0.0/16
      policy: DIRECT
  - ip_cidr6:
      match: "::1/128"
      policy: DIRECT
  - ip_cidr6:
      match: "fc00::/7"
      policy: DIRECT
  - ip_cidr6:
      match: "fe80::/10"
      policy: DIRECT
  - geoip:
      match: CN
      policy: DIRECT
  - default:
      policy: PROXY
CONFIG
}

# Local firewall handling. Rules added by this script are tracked in
# $FIREWALL_STATE_FILE so re-installs and --uninstall only touch our own rules.
detect_firewall() {
  FIREWALL=""
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; then
    FIREWALL=ufw
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    FIREWALL=firewalld
  elif command -v iptables >/dev/null 2>&1; then
    if iptables -S INPUT 2>/dev/null | grep -v -e '^-P INPUT ACCEPT$' -e 'sing-box' | grep -q .; then
      FIREWALL=iptables
    fi
  fi
}

current_firewall_rules() {
  printf 'tcp %s\nudp %s\nudp %s\ntcp %s\n' "$VLESS_PORT" "$HY2_PORT" "$TUIC_PORT" "$SNELL_V6_PORT"
}

current_firewall_deny_rules() {
  [ "$BLOCK_MAIL_PORTS" = 1 ] || return 0
  for _fdr_port in $MAIL_PORTS; do
    printf 'tcp %s\n' "$_fdr_port"
  done
}

firewall_rule() {
  _fw_action=$1
  _fw_proto=$2
  _fw_port=$3
  case "$FIREWALL" in
    ufw)
      if [ "$_fw_action" = add ]; then
        ufw allow "$_fw_port/$_fw_proto" >/dev/null 2>&1 || warn "ufw: could not allow $_fw_port/$_fw_proto"
      else
        ufw --force delete allow "$_fw_port/$_fw_proto" >/dev/null 2>&1 || true
      fi
      ;;
    firewalld)
      if [ "$_fw_action" = add ]; then
        firewall-cmd --permanent --add-port="$_fw_port/$_fw_proto" >/dev/null 2>&1 || warn "firewalld: could not allow $_fw_port/$_fw_proto"
      else
        firewall-cmd --permanent --remove-port="$_fw_port/$_fw_proto" >/dev/null 2>&1 || true
      fi
      ;;
    iptables)
      for _fw_bin in iptables ip6tables; do
        command -v "$_fw_bin" >/dev/null 2>&1 || continue
        if [ "$_fw_action" = add ]; then
          if ! "$_fw_bin" -C INPUT -p "$_fw_proto" --dport "$_fw_port" -m comment --comment sing-box -j ACCEPT >/dev/null 2>&1; then
            "$_fw_bin" -I INPUT 1 -p "$_fw_proto" --dport "$_fw_port" -m comment --comment sing-box -j ACCEPT >/dev/null 2>&1 || \
              warn "$_fw_bin: could not allow $_fw_port/$_fw_proto"
          fi
        else
          _fw_n=0
          while [ "$_fw_n" -lt 5 ] && "$_fw_bin" -C INPUT -p "$_fw_proto" --dport "$_fw_port" -m comment --comment sing-box -j ACCEPT >/dev/null 2>&1; do
            "$_fw_bin" -D INPUT -p "$_fw_proto" --dport "$_fw_port" -m comment --comment sing-box -j ACCEPT >/dev/null 2>&1 || break
            _fw_n=$((_fw_n + 1))
          done
        fi
      done
      ;;
  esac
}

firewall_commit() {
  case "$FIREWALL" in
    firewalld)
      firewall-cmd --reload >/dev/null 2>&1 || warn "firewalld: reload failed"
      ;;
    iptables)
      if command -v netfilter-persistent >/dev/null 2>&1; then
        netfilter-persistent save >/dev/null 2>&1 || warn "iptables: netfilter-persistent save failed"
      elif [ -x /etc/init.d/iptables ] && command -v rc-service >/dev/null 2>&1; then
        rc-service iptables save >/dev/null 2>&1 || warn "iptables: rc-service iptables save failed"
        if [ -x /etc/init.d/ip6tables ]; then
          rc-service ip6tables save >/dev/null 2>&1 || true
        fi
      else
        warn "iptables rules are active now but may not survive a reboot; persist them with your distribution's tool"
      fi
      ;;
  esac
}

firewall_deny_exists() {
  _fde_proto=$1
  _fde_port=$2
  case "$FIREWALL" in
    ufw)
      if LC_ALL=C ufw show added 2>/dev/null | grep -Fqx "ufw deny out $_fde_port/$_fde_proto"; then
        return 0
      fi
      LC_ALL=C ufw status 2>/dev/null | awk -v target="$_fde_port/$_fde_proto" '
        $1 == target && $2 == "DENY" && $3 == "OUT" { found = 1 }
        END { exit !found }
      '
      ;;
    firewalld)
      for _fde_family in ipv4 ipv6; do
        if firewall-cmd --permanent --direct --query-rule "$_fde_family" filter OUTPUT 0 \
          -p "$_fde_proto" --dport "$_fde_port" -m comment --comment sing-box -j DROP >/dev/null 2>&1; then
          return 0
        fi
      done
      return 1
      ;;
    iptables)
      for _fde_bin in iptables ip6tables; do
        command -v "$_fde_bin" >/dev/null 2>&1 || continue
        if "$_fde_bin" -C OUTPUT -p "$_fde_proto" --dport "$_fde_port" -m comment --comment sing-box -j DROP >/dev/null 2>&1; then
          return 0
        fi
      done
      return 1
      ;;
  esac
  return 1
}

firewall_deny_rule() {
  _fdr_action=$1
  _fdr_proto=$2
  _fdr_port=$3
  case "$FIREWALL" in
    ufw)
      if [ "$_fdr_action" = add ]; then
        LC_ALL=C ufw deny out "$_fdr_port/$_fdr_proto" >/dev/null 2>&1 || {
          warn "ufw: could not deny out $_fdr_port/$_fdr_proto"
          return 1
        }
      else
        LC_ALL=C ufw --force delete deny out "$_fdr_port/$_fdr_proto" >/dev/null 2>&1 || true
      fi
      ;;
    firewalld)
      _fdr_ok=1
      for _fdr_family in ipv4 ipv6; do
        if [ "$_fdr_action" = add ]; then
          if ! firewall-cmd --permanent --direct --query-rule "$_fdr_family" filter OUTPUT 0 \
            -p "$_fdr_proto" --dport "$_fdr_port" -m comment --comment sing-box -j DROP >/dev/null 2>&1; then
            firewall-cmd --permanent --direct --add-rule "$_fdr_family" filter OUTPUT 0 \
              -p "$_fdr_proto" --dport "$_fdr_port" -m comment --comment sing-box -j DROP >/dev/null 2>&1 || {
                if [ "$_fdr_family" = ipv4 ]; then
                  warn "firewalld: could not deny out $_fdr_port/$_fdr_proto"
                  _fdr_ok=0
                fi
              }
          fi
        else
          firewall-cmd --permanent --direct --remove-rule "$_fdr_family" filter OUTPUT 0 \
            -p "$_fdr_proto" --dport "$_fdr_port" -m comment --comment sing-box -j DROP >/dev/null 2>&1 || true
        fi
      done
      [ "$_fdr_ok" -eq 1 ]
      ;;
    iptables)
      _fdr_ok=1
      for _fdr_bin in iptables ip6tables; do
        command -v "$_fdr_bin" >/dev/null 2>&1 || continue
        if [ "$_fdr_action" = add ]; then
          if ! "$_fdr_bin" -C OUTPUT -p "$_fdr_proto" --dport "$_fdr_port" -m comment --comment sing-box -j DROP >/dev/null 2>&1; then
            "$_fdr_bin" -I OUTPUT 1 -p "$_fdr_proto" --dport "$_fdr_port" -m comment --comment sing-box -j DROP >/dev/null 2>&1 || {
              warn "$_fdr_bin: could not deny out $_fdr_port/$_fdr_proto"
              _fdr_ok=0
            }
          fi
        else
          _fdr_n=0
          while [ "$_fdr_n" -lt 5 ] && "$_fdr_bin" -C OUTPUT -p "$_fdr_proto" --dport "$_fdr_port" -m comment --comment sing-box -j DROP >/dev/null 2>&1; do
            "$_fdr_bin" -D OUTPUT -p "$_fdr_proto" --dport "$_fdr_port" -m comment --comment sing-box -j DROP >/dev/null 2>&1 || break
            _fdr_n=$((_fdr_n + 1))
          done
        fi
      done
      [ "$_fdr_ok" -eq 1 ]
      ;;
  esac
}

open_firewall() {
  detect_firewall
  if [ -z "$FIREWALL" ]; then
    warn "no active local firewall detected; open TCP $VLESS_PORT, UDP $HY2_PORT, UDP $TUIC_PORT, TCP $SNELL_V6_PORT in your cloud security group if needed; outbound SMTP ports $MAIL_PORTS were not blocked"
    return 0
  fi
  _fw_rules=$(current_firewall_rules)
  if [ -f "$FIREWALL_STATE_FILE" ]; then
    while read -r _old_proto _old_port; do
      [ -n "$_old_proto" ] && [ -n "$_old_port" ] || continue
      if ! printf '%s\n' "$_fw_rules" | grep -qx "$_old_proto $_old_port"; then
        firewall_rule remove "$_old_proto" "$_old_port"
      fi
    done < "$FIREWALL_STATE_FILE"
  fi
  printf '%s\n' "$_fw_rules" | while read -r _fw_proto _fw_port; do
    [ -n "$_fw_proto" ] || continue
    firewall_rule add "$_fw_proto" "$_fw_port"
  done

  _fw_deny_rules=$(current_firewall_deny_rules)
  if [ -f "$FIREWALL_DENY_STATE_FILE" ]; then
    while read -r _old_proto _old_port; do
      [ -n "$_old_proto" ] && [ -n "$_old_port" ] || continue
      if ! printf '%s\n' "$_fw_deny_rules" | grep -qx "$_old_proto $_old_port"; then
        firewall_deny_rule remove "$_old_proto" "$_old_port" || true
      fi
    done < "$FIREWALL_DENY_STATE_FILE"
  fi
  _fw_deny_state=""
  if [ -n "$_fw_deny_rules" ]; then
    while IFS= read -r _fw_deny_rule; do
      [ -n "$_fw_deny_rule" ] || continue
      _fw_deny_proto=${_fw_deny_rule% *}
      _fw_deny_port=${_fw_deny_rule#* }
      _fw_deny_pair="$_fw_deny_proto $_fw_deny_port"
      if [ -f "$FIREWALL_DENY_STATE_FILE" ] && grep -qx "$_fw_deny_pair" "$FIREWALL_DENY_STATE_FILE"; then
        firewall_deny_rule add "$_fw_deny_proto" "$_fw_deny_port" || true
        _fw_deny_state="${_fw_deny_state}${_fw_deny_pair}
"
      elif firewall_deny_exists "$_fw_deny_proto" "$_fw_deny_port"; then
        :
      elif firewall_deny_rule add "$_fw_deny_proto" "$_fw_deny_port"; then
        _fw_deny_state="${_fw_deny_state}${_fw_deny_pair}
"
      fi
    done << DENY_RULES
$_fw_deny_rules
DENY_RULES
  fi

  firewall_commit
  (
    umask 077
    mkdir -p "$BASE_DIR"
    printf '%s\n' "$_fw_rules" > "$FIREWALL_STATE_FILE"
    if [ -n "$_fw_deny_state" ]; then
      printf '%s' "$_fw_deny_state" > "$FIREWALL_DENY_STATE_FILE"
    else
      rm -f "$FIREWALL_DENY_STATE_FILE"
    fi
  )
  ok "firewall allowed: TCP $VLESS_PORT, UDP $HY2_PORT, UDP $TUIC_PORT, TCP $SNELL_V6_PORT ($FIREWALL)"
  if [ -n "$_fw_deny_rules" ]; then
    ok "firewall denied outbound: TCP 25, 465, 587 ($FIREWALL)"
  elif [ "$BLOCK_MAIL_PORTS" != 1 ]; then
    warn "outbound SMTP blocking disabled (BLOCK_MAIL_PORTS=$BLOCK_MAIL_PORTS)"
  fi
}

close_firewall() {
  detect_firewall
  _fw_removed=0
  if [ -n "$FIREWALL" ]; then
    if [ -f "$FIREWALL_STATE_FILE" ]; then
      while read -r _old_proto _old_port; do
        [ -n "$_old_proto" ] && [ -n "$_old_port" ] || continue
        firewall_rule remove "$_old_proto" "$_old_port"
      done < "$FIREWALL_STATE_FILE"
      _fw_removed=1
    fi
    if [ -f "$FIREWALL_DENY_STATE_FILE" ]; then
      while read -r _old_proto _old_port; do
        [ -n "$_old_proto" ] && [ -n "$_old_port" ] || continue
        firewall_deny_rule remove "$_old_proto" "$_old_port" || true
      done < "$FIREWALL_DENY_STATE_FILE"
      _fw_removed=1
    fi
    if [ "$_fw_removed" -eq 1 ]; then
      firewall_commit
      ok "removed firewall rules added by sing-box installer"
    fi
  fi
  rm -f "$FIREWALL_STATE_FILE" "$FIREWALL_DENY_STATE_FILE"
  return 0
}

write_client_file() {
  client_file="$BASE_DIR/$1"
  touch "$client_file" && chmod 600 "$client_file" || die "could not create $client_file"
  "$2" > "$client_file" || die "could not write $client_file"
}

write_client_configs() {
  load_credentials
  if [ -z "$SERVER" ]; then
    detect_server
    _wc_pref=${IP_FAMILY:-$CLIENT_FAMILY}
    if [ "$_wc_pref" = 4 ]; then
      SERVER=${SERVER_IPV4:-$SERVER_IPV6}
    else
      SERVER=${SERVER_IPV6:-$SERVER_IPV4}
    fi
  fi
  if [ -z "$SERVER" ]; then
    warn "could not detect this server's public IP; client configs were not written"
    return 1
  fi
  (
    umask 077
    write_client_file clash-pc.yaml clash_client_pc
    write_client_file clash-mobile.yaml clash_client_mobile
    write_client_file singbox-pc.json singbox_client_pc
    write_client_file singbox-android.json singbox_client_android
    write_client_file singbox-ios.json singbox_client_ios
    write_client_file egern.yaml egern_client
    rm -rf "$OLD_CLIENT_DIR"
  ) || return 1

  printf '%s========================================================%s\n' "$C_BOLD" "$C_RESET"
  printf '%s  Config files%s\n' "$C_BOLD" "$C_RESET"
  printf '%s========================================================%s\n' "$C_BOLD" "$C_RESET"
  printf '  %s\n\n' "$BASE_DIR"
  printf '  Clash (PC/Mac)       clash-pc.yaml\n'
  printf '  Clash (Android/iOS)  clash-mobile.yaml\n'
  printf '  sing-box (PC/Mac)    singbox-pc.json\n'
  printf '  sing-box (Android)   singbox-android.json\n'
  printf '  sing-box (iOS)       singbox-ios.json\n'
  printf '  Egern (Apple)        egern.yaml\n\n'
}

uninstall() {
  log "stopping and removing sing-box"
  case "$INIT" in
    systemd)
      systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
      systemctl disable "$SERVICE_NAME" >/dev/null 2>&1 || true
      rm -f "/etc/systemd/system/${SERVICE_NAME}.service"
      systemctl daemon-reload >/dev/null 2>&1 || true
      ;;
    openrc)
      rc-service "$SERVICE_NAME" stop >/dev/null 2>&1 || true
      rc-update del "$SERVICE_NAME" default >/dev/null 2>&1 || true
      rm -f "/etc/init.d/$SERVICE_NAME"
      ;;
  esac
  if [ -f "$PID_FILE" ]; then
    kill "$(cat "$PID_FILE")" 2>/dev/null || true
    rm -f "$PID_FILE"
  fi
  stop_rotator
  close_firewall
  rm -rf "$CONF_DIR" "$OLD_CLIENT_DIR" "$LOG_DIR" "$BIN_PATH" "$PID_FILE" "$ROTATOR_PID_FILE" "$MODE_FILE" "$FIREWALL_STATE_FILE" "$BASE_DIR"/dl.*
  for client_file in $CLIENT_FILES; do
    rm -f "$BASE_DIR/$client_file"
  done
  rmdir "$BASE_DIR" 2>/dev/null || true
  ok "removed sing-box, its configuration, and its service"
}

do_install() {
  log "distribution: $DISTRO ($DISTRO_FAMILY), init: $INIT"
  if [ "$DISTRO_FAMILY" = unknown ] && [ "$INIT" = none ]; then
    warn "unrecognised platform; continuing with manual dependency handling"
  fi

  ensure_deps
  ensure_binary
  ensure_dirs
  generate_credentials

  if load_existing_ports; then
    :
  else
    allocate_ports
  fi

  printf '%s\n' "$VARIANT" > "$MODE_FILE"
  chmod 0644 "$MODE_FILE"
  log "mode $VARIANT (client IPv$CLIENT_FAMILY preferred, outbound IPv$OUTBOUND_FAMILY preferred)"

  log "writing configuration to $CONF_FILE"
  write_config

  if ! "$BIN_PATH" check -c "$CONF_FILE" >/dev/null 2>&1; then
    "$BIN_PATH" check -c "$CONF_FILE" || true
    die "generated configuration failed validation"
  fi
  ok "configuration validated"

  check_reality_dest
  rm -f "$CONF_DIR/tune.sh"

  stop_existing
  install_service
  open_firewall
  log "starting sing-box"
  start_service
  verify_listening
  show_links_detailed
  write_client_configs || warn "client configs were not written; try: $0 --client-config"
}

case "$MODE" in
  install)   do_install ;;
  show)
    [ -f "$CONF_FILE" ] || die "no installation found at $CONF_FILE"
    if [ "$DETAIL" -eq 1 ]; then
      show_links_detailed
    else
      show_links_only
    fi
    ;;
  client-config)
    [ -f "$CONF_FILE" ] || die "no installation found at $CONF_FILE"
    write_client_configs || exit 1
    ;;
  uninstall) uninstall ;;
esac
