#!/usr/bin/env bash
set -Eeuo pipefail

APP_NAME="vast-ssh-proxy"
CONFIG_DIR="/etc/${APP_NAME}"
CONFIG_FILE="${CONFIG_DIR}/config.env"
KEY_FILE="${CONFIG_DIR}/id_ed25519"
KNOWN_HOSTS_FILE="${CONFIG_DIR}/known_hosts"
RUNTIME_SCRIPT="/usr/local/sbin/vast-ssh-proxyd"
SERVICE_FILE="/etc/systemd/system/${APP_NAME}.service"

DEFAULT_RELAY_USER="root"
DEFAULT_RELAY_PORT="22"
DEFAULT_PORTS="7060-7090"
DEFAULT_SCOPE="controller"
DEFAULT_CONTROLLER_PORTS="7060-7090"
DEFAULT_VAST_USER="vastai_kaalia"
DEFAULT_SOCKS_PORT="17080"
DEFAULT_REDSOCKS_PORT="17081"
DEFAULT_HEALTH_INTERVAL="5"

usage() {
  cat <<'USAGE'
Vast SSH transparent relay installer

Usage:
  sudo bash install.sh --relay-ip <ip> [options]
  sudo bash install.sh --uninstall

Options:
  --relay-ip <ip>          Relay server IPv4 address. Required for install.
  --relay-user <user>      Relay SSH user. Default: root.
  --relay-port <port>      Relay SSH port. Default: 22.
  --relay-pass <password>  Relay SSH password for first-time key installation.
  --ask-pass               Prompt for the relay SSH password through /dev/tty.
  --scope <controller|all> Proxy scope. Default: controller.
  --controller-ip <ip>     Seed a Vast controller IP. Can be repeated.
  --controller-ports <csv> Controller ports/ranges for controller scope. Default: 7060-7090.
  --vast-user <user>       Only proxy traffic from this local user. Default: vastai_kaalia.
  --ports <start-end>      TCP destination port range for --scope all. Default: 7060-7090.
  --socks-port <port>      Local SSH SOCKS listen port. Default: 17080.
  --redsocks-port <port>   Local redsocks listen port. Default: 17081.
  --health-interval <sec>  Runtime health check interval. Default: 5.
  --no-start               Install files but do not start the systemd service.
  --uninstall              Stop service and remove installed files/rules.
  -h, --help               Show this help.

Example:
  curl -fsSL https://raw.githubusercontent.com/<owner>/vast-ssh-proxy/v1/install.sh | sudo bash -s -- \
    --relay-ip 1.2.3.4 --relay-user root --relay-pass 'YOUR_PASSWORD'
USAGE
}

log() {
  printf '[%s] %s\n' "$APP_NAME" "$*"
}

die() {
  printf '[%s] ERROR: %s\n' "$APP_NAME" "$*" >&2
  exit 1
}

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "run as root, for example: curl ... | sudo bash -s -- --relay-ip <ip> ..."
  fi
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

valid_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( "$1" >= 1 && "$1" <= 65535 ))
}

valid_ipv4() {
  local ip="$1" IFS=. parts part
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  read -r -a parts <<< "$ip"
  for part in "${parts[@]}"; do
    [[ "$part" =~ ^[0-9]+$ ]] || return 1
    (( part >= 0 && part <= 255 )) || return 1
  done
}

parse_port_range() {
  local range="$1" start end
  if [[ "$range" =~ ^([0-9]+)-([0-9]+)$ ]]; then
    start="${BASH_REMATCH[1]}"
    end="${BASH_REMATCH[2]}"
  elif [[ "$range" =~ ^[0-9]+$ ]]; then
    start="$range"
    end="$range"
  else
    die "invalid --ports value: ${range}; expected start-end, for example 7060-7090"
  fi
  valid_port "$start" || die "invalid start port in --ports: $start"
  valid_port "$end" || die "invalid end port in --ports: $end"
  (( start <= end )) || die "invalid --ports value: start port must be <= end port"
  (( end - start <= 512 )) || die "refusing to create more than 513 redirect rules"
  PORT_START_PARSED="$start"
  PORT_END_PARSED="$end"
}

parse_controller_ports() {
  local csv="$1" token start end
  [[ "$csv" =~ ^[0-9]+(-[0-9]+)?(,[0-9]+(-[0-9]+)?)*$ ]] || die "invalid --controller-ports value: $csv"
  IFS=',' read -r -a CONTROLLER_PORTS_PARSED <<< "$csv"
  for token in "${CONTROLLER_PORTS_PARSED[@]}"; do
    if [[ "$token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
      start="${BASH_REMATCH[1]}"
      end="${BASH_REMATCH[2]}"
      valid_port "$start" || die "invalid controller port: $start"
      valid_port "$end" || die "invalid controller port: $end"
      (( start <= end )) || die "invalid controller port range: $token"
    else
      valid_port "$token" || die "invalid controller port: $token"
    fi
  done
}

shell_quote() {
  printf '%q' "$1"
}

delete_nft_table() {
  if command -v nft >/dev/null 2>&1 && nft list table ip vast_ssh_proxy >/dev/null 2>&1; then
    nft delete table ip vast_ssh_proxy || true
  fi
}

uninstall() {
  need_root
  log "stopping ${APP_NAME}"
  systemctl disable --now "${APP_NAME}.service" >/dev/null 2>&1 || true
  delete_nft_table
  rm -f "$SERVICE_FILE" "$RUNTIME_SCRIPT"
  rm -rf "$CONFIG_DIR"
  systemctl daemon-reload >/dev/null 2>&1 || true
  log "uninstalled"
}

install_dependencies() {
  local packages=()
  command -v ssh >/dev/null 2>&1 || packages+=(openssh-client)
  command -v sshpass >/dev/null 2>&1 || packages+=(sshpass)
  command -v redsocks >/dev/null 2>&1 || packages+=(redsocks)
  command -v nft >/dev/null 2>&1 || packages+=(nftables)
  command -v curl >/dev/null 2>&1 || packages+=(curl)

  if ((${#packages[@]} == 0)); then
    return
  fi

  command -v apt-get >/dev/null 2>&1 || die "apt-get not found; this installer supports Debian/Ubuntu clients"
  log "installing dependencies: ${packages[*]}"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends ca-certificates "${packages[@]}"
}

write_runtime_script() {
  cat > "$RUNTIME_SCRIPT" <<'DAEMON'
#!/usr/bin/env bash
set -Eeuo pipefail

APP_NAME="vast-ssh-proxy"
CONFIG_FILE="/etc/${APP_NAME}/config.env"
RUN_DIR="/run/${APP_NAME}"
NFT_TABLE="vast_ssh_proxy"
NFT_FAMILY="ip"
NFT_FILE="${RUN_DIR}/rules.nft"
NFT_ACTIVE_FILE="${RUN_DIR}/rules.active.nft"
REDSOCKS_CONF="${RUN_DIR}/redsocks.conf"
SSH_PID_FILE="${RUN_DIR}/ssh.pid"
REDSOCKS_PID_FILE="${RUN_DIR}/redsocks.pid"
NFT_ENABLED_FILE="${RUN_DIR}/nft.enabled"

log() {
  printf '[%s] %s\n' "$APP_NAME" "$*"
}

load_config() {
  if [[ ! -r "$CONFIG_FILE" ]]; then
    log "missing config: $CONFIG_FILE"
    exit 1
  fi
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
  : "${RELAY_IP:?missing RELAY_IP}"
  : "${RELAY_USER:?missing RELAY_USER}"
  : "${RELAY_PORT:?missing RELAY_PORT}"
  : "${PORT_START:?missing PORT_START}"
  : "${PORT_END:?missing PORT_END}"
  : "${PROXY_SCOPE:=controller}"
  : "${CONTROLLER_PORTS:=7060-7090}"
  : "${CONTROLLER_IPS:=}"
  : "${VAST_USER:=vastai_kaalia}"
  : "${SOCKS_BIND:=127.0.0.1}"
  : "${SOCKS_PORT:?missing SOCKS_PORT}"
  : "${REDSOCKS_BIND:=127.0.0.1}"
  : "${REDSOCKS_PORT:?missing REDSOCKS_PORT}"
  : "${HEALTH_INTERVAL:=5}"
  : "${KEY_FILE:=/etc/${APP_NAME}/id_ed25519}"
  : "${KNOWN_HOSTS_FILE:=/etc/${APP_NAME}/known_hosts}"
}

pid_alive() {
  local pid_file="$1" pid
  [[ -s "$pid_file" ]] || return 1
  pid="$(<"$pid_file")"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" >/dev/null 2>&1
}

stop_pid_file() {
  local pid_file="$1" name="$2" pid
  [[ -s "$pid_file" ]] || return 0
  pid="$(<"$pid_file")"
  if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" >/dev/null 2>&1; then
    log "stopping ${name} pid ${pid}"
    kill "$pid" >/dev/null 2>&1 || true
    for _ in {1..20}; do
      kill -0 "$pid" >/dev/null 2>&1 || break
      sleep 0.1
    done
    kill -9 "$pid" >/dev/null 2>&1 || true
  fi
  rm -f "$pid_file"
}

port_open() {
  local host="$1" port="$2"
  if command -v ss >/dev/null 2>&1; then
    ss -H -ltn "sport = :${port}" 2>/dev/null | grep -q .
    return
  fi
  # Fallback for very small systems without ss. This creates a short local
  # connection, so prefer ss whenever it is available.
  timeout 1 bash -c "cat < /dev/null > /dev/tcp/${host}/${port}" >/dev/null 2>&1
}

valid_ipv4() {
  local ip="$1" IFS=. parts part
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  read -r -a parts <<< "$ip"
  for part in "${parts[@]}"; do
    [[ "$part" =~ ^[0-9]+$ ]] || return 1
    (( part >= 0 && part <= 255 )) || return 1
  done
}

port_in_controller_list() {
  local needle="$1" token start end
  IFS=',' read -r -a _ports <<< "$CONTROLLER_PORTS"
  for token in "${_ports[@]}"; do
    if [[ "$token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
      start="${BASH_REMATCH[1]}"
      end="${BASH_REMATCH[2]}"
      if (( needle >= start && needle <= end )); then
        return 0
      fi
    elif [[ "$needle" == "$token" ]]; then
      return 0
    fi
  done
  return 1
}

append_unique_ip() {
  local ip="$1" existing
  valid_ipv4 "$ip" || return 0
  for existing in "${DISCOVERED_CONTROLLER_IPS[@]:-}"; do
    [[ "$existing" == "$ip" ]] && return 0
  done
  DISCOVERED_CONTROLLER_IPS+=("$ip")
}

discover_controller_ips() {
  local token ip port file
  DISCOVERED_CONTROLLER_IPS=()

  for token in ${CONTROLLER_IPS//,/ }; do
    append_unique_ip "$token"
  done

  if [[ -r /var/lib/vastai_kaalia/controller_connection ]]; then
    token="$(tr -d '[:space:]' < /var/lib/vastai_kaalia/controller_connection)"
    ip="${token%:*}"
    port="${token##*:}"
    if [[ "$ip" != "$token" ]] && port_in_controller_list "$port"; then
      append_unique_ip "$ip"
    fi
  fi

  for file in /var/lib/vastai_kaalia/kaalia.log /var/lib/vastai_kaalia/kaalia.1.log; do
    [[ -r "$file" ]] || continue
    while IFS= read -r token; do
      ip="${token%:*}"
      port="${token##*:}"
      port_in_controller_list "$port" && append_unique_ip "$ip"
    done < <(tail -n 10000 "$file" 2>/dev/null | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]+' || true)
  done

  printf '%s\n' "${DISCOVERED_CONTROLLER_IPS[@]:-}"
}

vast_uid() {
  if [[ "$VAST_USER" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$VAST_USER"
    return 0
  fi
  getent passwd "$VAST_USER" | awk -F: '{print $3}'
}

nft_port_expr() {
  local token out=""
  IFS=',' read -r -a _ports <<< "$CONTROLLER_PORTS"
  for token in "${_ports[@]}"; do
    if [[ -z "$out" ]]; then
      out="$token"
    else
      out="${out}, ${token}"
    fi
  done
  if [[ "$out" == *,* ]]; then
    printf '{ %s }\n' "$out"
  else
    printf '%s\n' "$out"
  fi
}

write_redsocks_conf() {
  cat > "$REDSOCKS_CONF" <<EOF
base {
  log_debug = off;
  log_info = on;
  log = "syslog:daemon";
  daemon = off;
  redirector = iptables;
}

redsocks {
  local_ip = ${REDSOCKS_BIND};
  local_port = ${REDSOCKS_PORT};
  ip = ${SOCKS_BIND};
  port = ${SOCKS_PORT};
  type = socks5;
}
EOF
}

start_redsocks() {
  if pid_alive "$REDSOCKS_PID_FILE" && port_open "$REDSOCKS_BIND" "$REDSOCKS_PORT"; then
    return 0
  fi

  stop_pid_file "$REDSOCKS_PID_FILE" "redsocks"
  write_redsocks_conf
  log "starting redsocks on ${REDSOCKS_BIND}:${REDSOCKS_PORT}"
  redsocks -c "$REDSOCKS_CONF" &
  echo "$!" > "$REDSOCKS_PID_FILE"
  sleep 0.3
  pid_alive "$REDSOCKS_PID_FILE" && port_open "$REDSOCKS_BIND" "$REDSOCKS_PORT"
}

start_ssh() {
  if pid_alive "$SSH_PID_FILE" && port_open "$SOCKS_BIND" "$SOCKS_PORT"; then
    return 0
  fi

  stop_pid_file "$SSH_PID_FILE" "ssh"
  log "starting SSH SOCKS tunnel ${SOCKS_BIND}:${SOCKS_PORT} -> ${RELAY_USER}@${RELAY_IP}:${RELAY_PORT}"
  ssh \
    -N \
    -D "${SOCKS_BIND}:${SOCKS_PORT}" \
    -i "$KEY_FILE" \
    -p "$RELAY_PORT" \
    -o BatchMode=yes \
    -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=15 \
    -o ServerAliveCountMax=2 \
    -o TCPKeepAlive=yes \
    -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile="$KNOWN_HOSTS_FILE" \
    "${RELAY_USER}@${RELAY_IP}" &
  echo "$!" > "$SSH_PID_FILE"

  for _ in {1..20}; do
    if pid_alive "$SSH_PID_FILE" && port_open "$SOCKS_BIND" "$SOCKS_PORT"; then
      return 0
    fi
    sleep 0.25
  done
  return 1
}

write_nft_file() {
  local out_file="$1" uid ip port_expr first_ip=1
  uid="$(vast_uid)"
  if [[ -z "$uid" ]]; then
    log "local user not found for nft skuid match: ${VAST_USER}"
    return 1
  fi

  {
    echo "table ${NFT_FAMILY} ${NFT_TABLE} {"
    if [[ "$PROXY_SCOPE" == "controller" ]]; then
      mapfile -t controller_ips < <(discover_controller_ips)
      if ((${#controller_ips[@]} == 0)); then
        log "no Vast controller IPs discovered yet; transparent redirect stays disabled"
        return 1
      fi
      echo "  set controller_ips {"
      echo "    type ipv4_addr;"
      printf '    elements = { '
      for ip in "${controller_ips[@]}"; do
        if [[ "$first_ip" == "1" ]]; then
          printf '%s' "$ip"
          first_ip=0
        else
          printf ', %s' "$ip"
        fi
      done
      echo ' }'
      echo "  }"
    fi
    echo "  chain output {"
    echo "    type nat hook output priority -100; policy accept;"
    echo "    ip daddr 0.0.0.0/8 return"
    echo "    ip daddr 10.0.0.0/8 return"
    echo "    ip daddr 100.64.0.0/10 return"
    echo "    ip daddr 127.0.0.0/8 return"
    echo "    ip daddr 169.254.0.0/16 return"
    echo "    ip daddr 172.16.0.0/12 return"
    echo "    ip daddr 192.168.0.0/16 return"
    echo "    ip daddr 224.0.0.0/4 return"
    echo "    ip daddr 240.0.0.0/4 return"
    echo "    ip daddr ${RELAY_IP} return"
    if [[ "$PROXY_SCOPE" == "controller" ]]; then
      port_expr="$(nft_port_expr)"
      echo "    meta skuid ${uid} ip daddr @controller_ips meta l4proto tcp tcp dport ${port_expr} redirect to :${REDSOCKS_PORT}"
    else
      for ((port = PORT_START; port <= PORT_END; port++)); do
        echo "    meta skuid ${uid} meta l4proto tcp tcp dport ${port} redirect to :${REDSOCKS_PORT}"
      done
    fi
    echo "  }"
    echo "}"
  } > "$out_file"
}

enable_nft() {
  local new_file="${NFT_FILE}.new"
  write_nft_file "$new_file" || {
    rm -f "$new_file"
    return 1
  }
  if [[ -f "$NFT_ENABLED_FILE" && -f "$NFT_ACTIVE_FILE" ]] && cmp -s "$new_file" "$NFT_ACTIVE_FILE"; then
    rm -f "$new_file"
    return 0
  fi
  nft delete table "$NFT_FAMILY" "$NFT_TABLE" >/dev/null 2>&1 || true
  if nft -f "$new_file"; then
    mv "$new_file" "$NFT_ACTIVE_FILE"
    touch "$NFT_ENABLED_FILE"
    if [[ "$PROXY_SCOPE" == "controller" ]]; then
      log "enabled controller redirect for ${VAST_USER} to TCP ${CONTROLLER_PORTS}"
    else
      log "enabled broad redirect for ${VAST_USER} TCP ${PORT_START}-${PORT_END}"
    fi
    return 0
  fi
  rm -f "$new_file"
  rm -f "$NFT_ENABLED_FILE"
  log "failed to enable transparent redirect"
  return 1
}

disable_nft() {
  if nft list table "$NFT_FAMILY" "$NFT_TABLE" >/dev/null 2>&1; then
    nft delete table "$NFT_FAMILY" "$NFT_TABLE" || true
    log "disabled transparent redirect"
  fi
  rm -f "$NFT_ENABLED_FILE" "$NFT_ACTIVE_FILE" "${NFT_FILE}.new"
}

cleanup() {
  disable_nft
  stop_pid_file "$REDSOCKS_PID_FILE" "redsocks"
  stop_pid_file "$SSH_PID_FILE" "ssh"
}

healthy() {
  pid_alive "$SSH_PID_FILE" &&
    pid_alive "$REDSOCKS_PID_FILE" &&
    port_open "$SOCKS_BIND" "$SOCKS_PORT" &&
    port_open "$REDSOCKS_BIND" "$REDSOCKS_PORT"
}

main_loop() {
  mkdir -p "$RUN_DIR"
  trap cleanup INT TERM EXIT

  while true; do
    if start_ssh && start_redsocks && healthy; then
      enable_nft || disable_nft
    else
      disable_nft
      stop_pid_file "$SSH_PID_FILE" "ssh"
    fi

    sleep "$HEALTH_INTERVAL"

    if ! healthy; then
      disable_nft
      stop_pid_file "$SSH_PID_FILE" "ssh"
    fi
  done
}

main() {
  if [[ "${1:-}" == "--cleanup" ]]; then
    mkdir -p "$RUN_DIR"
    disable_nft
    stop_pid_file "$REDSOCKS_PID_FILE" "redsocks"
    stop_pid_file "$SSH_PID_FILE" "ssh"
    exit 0
  fi

  load_config
  main_loop
}

main "$@"
DAEMON
  chmod 0755 "$RUNTIME_SCRIPT"
}

write_service_file() {
  cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Vast SSH transparent relay proxy
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
ExecStart=${RUNTIME_SCRIPT}
ExecStopPost=${RUNTIME_SCRIPT} --cleanup
Restart=always
RestartSec=3
KillMode=control-group

[Install]
WantedBy=multi-user.target
EOF
  chmod 0644 "$SERVICE_FILE"
}

write_config_file() {
  local port_start="$1" port_end="$2"
  local old_umask
  old_umask="$(umask)"
  umask 077
  cat > "$CONFIG_FILE" <<EOF
RELAY_IP=$(shell_quote "$RELAY_IP")
RELAY_USER=$(shell_quote "$RELAY_USER")
RELAY_PORT=$(shell_quote "$RELAY_PORT")
PROXY_SCOPE=$(shell_quote "$PROXY_SCOPE")
CONTROLLER_PORTS=$(shell_quote "$CONTROLLER_PORTS")
CONTROLLER_IPS=$(shell_quote "${CONTROLLER_IPS[*]}")
VAST_USER=$(shell_quote "$VAST_USER")
PORT_START=$(shell_quote "$port_start")
PORT_END=$(shell_quote "$port_end")
SOCKS_BIND=127.0.0.1
SOCKS_PORT=$(shell_quote "$SOCKS_PORT")
REDSOCKS_BIND=127.0.0.1
REDSOCKS_PORT=$(shell_quote "$REDSOCKS_PORT")
HEALTH_INTERVAL=$(shell_quote "$HEALTH_INTERVAL")
KEY_FILE=$(shell_quote "$KEY_FILE")
KNOWN_HOSTS_FILE=$(shell_quote "$KNOWN_HOSTS_FILE")
EOF
  chmod 0600 "$CONFIG_FILE"
  umask "$old_umask"
}

ensure_key() {
  if [[ -f "$KEY_FILE" ]]; then
    chmod 0600 "$KEY_FILE"
    return
  fi
  log "generating client SSH key: $KEY_FILE"
  ssh-keygen -t ed25519 -N '' -f "$KEY_FILE" -C "${APP_NAME}@$(hostname -f 2>/dev/null || hostname)" >/dev/null
  chmod 0600 "$KEY_FILE"
  chmod 0644 "${KEY_FILE}.pub"
}

can_login_with_key() {
  ssh \
    -i "$KEY_FILE" \
    -p "$RELAY_PORT" \
    -o BatchMode=yes \
    -o ConnectTimeout=8 \
    -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile="$KNOWN_HOSTS_FILE" \
    "${RELAY_USER}@${RELAY_IP}" true >/dev/null 2>&1
}

install_public_key() {
  local pub_key
  pub_key="$(<"${KEY_FILE}.pub")"

  if can_login_with_key; then
    log "relay key login already works"
    return
  fi

  if [[ -z "${RELAY_PASS}" ]]; then
    die "key login failed and no relay password was provided; use --relay-pass or --ask-pass"
  fi

  require_cmd sshpass
  log "installing public key on relay ${RELAY_USER}@${RELAY_IP}:${RELAY_PORT}"
  SSHPASS="$RELAY_PASS" sshpass -e ssh \
    -p "$RELAY_PORT" \
    -o ConnectTimeout=10 \
    -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile="$KNOWN_HOSTS_FILE" \
    "${RELAY_USER}@${RELAY_IP}" \
    'umask 077; mkdir -p ~/.ssh; touch ~/.ssh/authorized_keys; read -r key; grep -qxF "$key" ~/.ssh/authorized_keys || printf "%s\n" "$key" >> ~/.ssh/authorized_keys' \
    <<< "$pub_key"

  unset RELAY_PASS

  can_login_with_key || die "public key was installed, but key login still failed"
}

install_client() {
  need_root
  valid_ipv4 "$RELAY_IP" || die "--relay-ip must be an IPv4 address"
  valid_port "$RELAY_PORT" || die "invalid --relay-port: $RELAY_PORT"
  valid_port "$SOCKS_PORT" || die "invalid --socks-port: $SOCKS_PORT"
  valid_port "$REDSOCKS_PORT" || die "invalid --redsocks-port: $REDSOCKS_PORT"
  [[ "$SOCKS_PORT" != "$REDSOCKS_PORT" ]] || die "--socks-port and --redsocks-port must differ"
  [[ "$HEALTH_INTERVAL" =~ ^[0-9]+$ ]] || die "invalid --health-interval: $HEALTH_INTERVAL"
  (( HEALTH_INTERVAL >= 1 && HEALTH_INTERVAL <= 300 )) || die "--health-interval must be between 1 and 300"
  [[ "$PROXY_SCOPE" == "controller" || "$PROXY_SCOPE" == "all" ]] || die "--scope must be controller or all"
  [[ -n "$VAST_USER" ]] || die "--vast-user cannot be empty"
  parse_controller_ports "$CONTROLLER_PORTS"
  local controller_ip
  for controller_ip in "${CONTROLLER_IPS[@]}"; do
    valid_ipv4 "$controller_ip" || die "invalid --controller-ip: $controller_ip"
  done

  local port_start port_end
  parse_port_range "$PORTS"
  port_start="$PORT_START_PARSED"
  port_end="$PORT_END_PARSED"

  install_dependencies
  require_cmd ssh
  require_cmd ssh-keygen
  require_cmd redsocks
  require_cmd nft
  require_cmd systemctl

  mkdir -p "$CONFIG_DIR"
  chmod 0700 "$CONFIG_DIR"
  touch "$KNOWN_HOSTS_FILE"
  chmod 0600 "$KNOWN_HOSTS_FILE"

  if systemctl list-unit-files redsocks.service >/dev/null 2>&1; then
    systemctl disable --now redsocks.service >/dev/null 2>&1 || true
  fi

  ensure_key
  install_public_key
  write_config_file "$port_start" "$port_end"
  write_runtime_script
  write_service_file

  systemctl daemon-reload
  systemctl enable "${APP_NAME}.service" >/dev/null

  if [[ "$NO_START" == "0" ]]; then
    log "starting ${APP_NAME}.service"
    systemctl restart "${APP_NAME}.service"
    sleep 1
    systemctl --no-pager --full status "${APP_NAME}.service" || true
  else
    log "installed; service not started because --no-start was used"
  fi

  log "done"
}

RELAY_IP=""
RELAY_USER="$DEFAULT_RELAY_USER"
RELAY_PORT="$DEFAULT_RELAY_PORT"
RELAY_PASS="${RELAY_PASS:-}"
ASK_PASS=0
PROXY_SCOPE="$DEFAULT_SCOPE"
CONTROLLER_PORTS="$DEFAULT_CONTROLLER_PORTS"
CONTROLLER_IPS=()
VAST_USER="$DEFAULT_VAST_USER"
PORTS="$DEFAULT_PORTS"
SOCKS_PORT="$DEFAULT_SOCKS_PORT"
REDSOCKS_PORT="$DEFAULT_REDSOCKS_PORT"
HEALTH_INTERVAL="$DEFAULT_HEALTH_INTERVAL"
NO_START=0
PORT_START_PARSED=""
PORT_END_PARSED=""
CONTROLLER_PORTS_PARSED=()

while (($#)); do
  case "$1" in
    --relay-ip)
      [[ $# -ge 2 ]] || die "--relay-ip requires a value"
      RELAY_IP="$2"
      shift 2
      ;;
    --relay-user)
      [[ $# -ge 2 ]] || die "--relay-user requires a value"
      RELAY_USER="$2"
      shift 2
      ;;
    --relay-port)
      [[ $# -ge 2 ]] || die "--relay-port requires a value"
      RELAY_PORT="$2"
      shift 2
      ;;
    --relay-pass)
      [[ $# -ge 2 ]] || die "--relay-pass requires a value"
      RELAY_PASS="$2"
      shift 2
      ;;
    --ask-pass)
      ASK_PASS=1
      shift
      ;;
    --scope)
      [[ $# -ge 2 ]] || die "--scope requires a value"
      PROXY_SCOPE="$2"
      shift 2
      ;;
    --controller-ip)
      [[ $# -ge 2 ]] || die "--controller-ip requires a value"
      CONTROLLER_IPS+=("$2")
      shift 2
      ;;
    --controller-ports)
      [[ $# -ge 2 ]] || die "--controller-ports requires a value"
      CONTROLLER_PORTS="$2"
      shift 2
      ;;
    --vast-user)
      [[ $# -ge 2 ]] || die "--vast-user requires a value"
      VAST_USER="$2"
      shift 2
      ;;
    --ports)
      [[ $# -ge 2 ]] || die "--ports requires a value"
      PORTS="$2"
      shift 2
      ;;
    --socks-port)
      [[ $# -ge 2 ]] || die "--socks-port requires a value"
      SOCKS_PORT="$2"
      shift 2
      ;;
    --redsocks-port)
      [[ $# -ge 2 ]] || die "--redsocks-port requires a value"
      REDSOCKS_PORT="$2"
      shift 2
      ;;
    --health-interval)
      [[ $# -ge 2 ]] || die "--health-interval requires a value"
      HEALTH_INTERVAL="$2"
      shift 2
      ;;
    --no-start)
      NO_START=1
      shift
      ;;
    --uninstall)
      uninstall
      exit 0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

if [[ "$ASK_PASS" == "1" ]]; then
  if [[ -n "${RELAY_PASS}" ]]; then
    die "use either --relay-pass or --ask-pass, not both"
  fi
  if [[ ! -r /dev/tty ]]; then
    die "--ask-pass requires an interactive tty"
  fi
  printf 'Relay SSH password: ' > /dev/tty
  IFS= read -r -s RELAY_PASS < /dev/tty
  printf '\n' > /dev/tty
fi

[[ -n "$RELAY_IP" ]] || die "--relay-ip is required"
install_client
