#!/usr/bin/env bash
set -euo pipefail

SCRIPT_VERSION="2.2.0"
CONFIG_DIR="/etc/sing-box"
CONFIG_FILE="${CONFIG_DIR}/config.json"
BACKUP_DIR="${CONFIG_DIR}/backup"
META_FILE="${CONFIG_DIR}/ss2022-meta.env"
SERVICE_NAME="sing-box"
APT_SOURCE_FILE="/etc/apt/sources.list.d/sagernet.sources"
APT_KEY_FILE="/etc/apt/keyrings/sagernet.asc"
GEO_YOUTUBE_URL="https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-youtube.srs"
SWAP_FILE="/swapfile"
BBR_SYSCTL_FILE="/etc/sysctl.d/99-singbox-bbr.conf"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

METHODS=(
  "2022-blake3-aes-128-gcm"
  "2022-blake3-aes-256-gcm"
  "2022-blake3-chacha20-poly1305"
)

msg()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()  { echo -e "${RED}[ERR ]${NC} $*"; }
info() { echo -e "${CYAN}$*${NC}"; }

apply_sysctl_file() {
  local file="$1"
  local line key value failed=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
    key="${line%%=*}"
    value="${line#*=}"
    key=$(echo "$key" | xargs)
    value=$(echo "$value" | sed 's/^[[:space:]]*//')
    if [[ -n "$key" ]]; then
      if ! sysctl -w "${key}=${value}" >/dev/null 2>&1; then
        warn "内核参数不支持或应用失败: ${key}"
        failed=1
      fi
    fi
  done < "$file"
  return $failed
}


require_root() {
  if [[ ${EUID} -ne 0 ]]; then
    err "请使用 root 运行此脚本"
    exit 1
  fi
}

pause() {
  read -r -p "按回车继续..." _ < /dev/tty
}

check_os() {
  if [[ ! -r /etc/os-release ]]; then
    err "无法识别系统"
    exit 1
  fi
  . /etc/os-release
  if [[ "${ID:-}" != "debian" ]]; then
    err "仅支持 Debian 12 / Debian 13"
    exit 1
  fi
  if [[ "${VERSION_ID:-}" != "12" && "${VERSION_ID:-}" != "13" ]]; then
    err "仅支持 Debian 12 / Debian 13，当前为 Debian ${VERSION_ID:-unknown}"
    exit 1
  fi
}

ensure_base_packages() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y ca-certificates curl gnupg jq lsof openssl python3 sed coreutils util-linux kmod
}

install_singbox_repo() {
  mkdir -p /etc/apt/keyrings
  if [[ ! -f "$APT_KEY_FILE" ]]; then
    curl -fsSL https://sing-box.app/gpg.key -o "$APT_KEY_FILE"
    chmod a+r "$APT_KEY_FILE"
  fi

  cat > "$APT_SOURCE_FILE" <<SRC
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: ${APT_KEY_FILE}
SRC

  apt-get update -y
}

install_latest_singbox() {
  msg "安装/升级 sing-box 最新稳定版..."
  apt-get install -y sing-box

  mkdir -p "$CONFIG_DIR" "$BACKUP_DIR" /var/lib/sing-box
  touch "$META_FILE"

  if ! id sing-box >/dev/null 2>&1; then
    useradd --system --home /var/lib/sing-box --shell /usr/sbin/nologin sing-box || true
  fi

  chown -R sing-box:sing-box /var/lib/sing-box || true
  chown -R root:root "$CONFIG_DIR"
  chmod 750 "$CONFIG_DIR"
}

get_public_ip() {
  local ipv4 ipv6
  ipv4=$(curl -4 -fsS --max-time 5 https://api64.ipify.org 2>/dev/null || true)
  ipv6=$(curl -6 -fsS --max-time 5 https://api64.ipify.org 2>/dev/null || true)
  echo "$ipv4|$ipv6"
}

method_key_len() {
  case "$1" in
    2022-blake3-aes-128-gcm) echo 16 ;;
    2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) echo 32 ;;
    *) err "不支持的方法: $1"; exit 1 ;;
  esac
}

generate_password() {
  local len
  len=$(method_key_len "$1")
  openssl rand -base64 "$len" | tr -d '\n'
}

port_in_use() {
  local port="$1"
  ss -H -lntup 2>/dev/null | awk '{print $5}' | grep -Eq "(^|:|\])${port}$"
}

input_port() {
  local port
  while true; do
    read -r -p "请输入监听端口 [1-65535]: " port < /dev/tty
    if [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )); then
      if port_in_use "$port"; then
        warn "端口 ${port} 当前可能已被占用，请确认是否继续使用"
        if confirm_yes "仍然使用该端口？"; then
          echo "$port"
          return
        fi
      else
        echo "$port"
        return
      fi
    else
      warn "端口无效"
    fi
  done
}

choose_method() {
  local choice
  echo >&2
  info "请选择 SS2022 加密方式:" >&2
  echo "  1) 2022-blake3-aes-128-gcm" >&2
  echo "  2) 2022-blake3-aes-256-gcm (默认)" >&2
  echo "  3) 2022-blake3-chacha20-poly1305" >&2
  while true; do
    read -r -p "输入序号 [1-3，默认 2]: " choice < /dev/tty
    choice=${choice:-2}
    case "$choice" in
      1) echo "2022-blake3-aes-128-gcm"; return ;;
      2) echo "2022-blake3-aes-256-gcm"; return ;;
      3) echo "2022-blake3-chacha20-poly1305"; return ;;
      *) warn "输入无效，请重新输入" >&2 ;;
    esac
  done
}

confirm_yes() {
  local prompt="$1" ans
  read -r -p "$prompt [y/N]: " ans < /dev/tty
  [[ "$ans" =~ ^[Yy]$ ]]
}

backup_config() {
  if [[ -f "$CONFIG_FILE" ]]; then
    local ts backup_file
    ts=$(date +%F_%H%M%S)
    backup_file="$BACKUP_DIR/config-${ts}.json"
    cp -a "$CONFIG_FILE" "$backup_file"
    msg "已备份配置到: $backup_file"
  fi
}

write_meta() {
  cat > "$META_FILE" <<EOF_META
SS_METHOD="$1"
SS_PASSWORD="$2"
SS_PORT="$3"
YOUTUBE_IPV6="$4"
EOF_META
  chmod 600 "$META_FILE"
}

load_meta() {
  if [[ -f "$META_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$META_FILE"
  else
    SS_METHOD=""
    SS_PASSWORD=""
    SS_PORT=""
    YOUTUBE_IPV6="off"
  fi
}

build_route_rules_json() {
  local youtube_ipv6="$1"
  if [[ "$youtube_ipv6" == "on" ]]; then
    cat <<'JSON'
[
  {
    "rule_set": ["geosite-youtube"],
    "action": "resolve",
    "strategy": "prefer_ipv6"
  }
]
JSON
  else
    echo '[]'
  fi
}

build_rule_set_json() {
  local youtube_ipv6="$1"
  if [[ "$youtube_ipv6" == "on" ]]; then
    cat <<JSON
[
  {
    "type": "remote",
    "tag": "geosite-youtube",
    "format": "binary",
    "url": "${GEO_YOUTUBE_URL}",
    "download_detour": "direct",
    "update_interval": "1d"
  }
]
JSON
  else
    echo '[]'
  fi
}

write_config() {
  local port="$1" method="$2" password="$3" youtube_ipv6="$4"
  local route_rules_json rule_set_json
  route_rules_json=$(build_route_rules_json "$youtube_ipv6")
  rule_set_json=$(build_rule_set_json "$youtube_ipv6")

  mkdir -p "$CONFIG_DIR"

  python3 - <<PY > "$CONFIG_FILE"
import json
port = int(${port})
method = ${method@Q}
password = ${password@Q}
route_rules = json.loads('''${route_rules_json}''')
rule_set = json.loads('''${rule_set_json}''')

config = {
    "log": {
        "level": "info",
        "timestamp": True
    },
    "dns": {
        "servers": [
            {
                "type": "local",
                "tag": "local"
            }
        ],
        "final": "local",
        "strategy": "prefer_ipv4",
        "independent_cache": True,
        "cache_capacity": 4096
    },
    "inbounds": [
        {
            "type": "shadowsocks",
            "tag": "ss-in",
            "listen": "::",
            "listen_port": port,
            "network": "tcp",
            "method": method,
            "password": password,
            "udp_fragment": True
        }
    ],
    "outbounds": [
        {
            "type": "direct",
            "tag": "direct"
        }
    ],
    "route": {
        "auto_detect_interface": True,
        "final": "direct",
        "default_domain_resolver": {
            "server": "local",
            "strategy": "prefer_ipv4"
        },
        "rules": route_rules,
        "rule_set": rule_set
    },
    "experimental": {
        "cache_file": {
            "enabled": True,
            "store_rdrc": True
        }
    }
}
print(json.dumps(config, ensure_ascii=False, indent=2))
PY

  chmod 640 "$CONFIG_FILE"
  chown root:sing-box "$CONFIG_FILE"
  chown -R sing-box:sing-box /var/lib/sing-box || true
  write_meta "$method" "$password" "$port" "$youtube_ipv6"
}

validate_config() {
  if ! command -v sing-box >/dev/null 2>&1; then
    err "sing-box 未安装"
    return 1
  fi
  if sing-box check -c "$CONFIG_FILE"; then
    msg "配置校验通过"
  else
    err "配置校验失败"
    return 1
  fi
}

restart_service() {
  systemctl daemon-reload || true
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
  systemctl restart "$SERVICE_NAME"
  sleep 1
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    msg "sing-box 已启动"
  else
    err "sing-box 启动失败"
    return 1
  fi
}

start_service() {
  systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
  systemctl start "$SERVICE_NAME"
  msg "已启动 $SERVICE_NAME"
}

stop_service() {
  systemctl stop "$SERVICE_NAME"
  msg "已停止 $SERVICE_NAME"
}

show_service_status() {
  systemctl --no-pager --full status "$SERVICE_NAME" | sed -n '1,18p' || true
}

read_current_values() {
  if [[ ! -f "$CONFIG_FILE" ]]; then
    err "配置文件不存在: $CONFIG_FILE"
    return 1
  fi
  CURRENT_PORT=$(jq -r '.inbounds[0].listen_port // empty' "$CONFIG_FILE")
  CURRENT_METHOD=$(jq -r '.inbounds[0].method // empty' "$CONFIG_FILE")
  CURRENT_PASSWORD=$(jq -r '.inbounds[0].password // empty' "$CONFIG_FILE")
  if jq -e '.route.rule_set[]? | select(.tag == "geosite-youtube")' "$CONFIG_FILE" >/dev/null 2>&1; then
    CURRENT_YOUTUBE="on"
  else
    CURRENT_YOUTUBE="off"
  fi
  if [[ -z "$CURRENT_PORT" || -z "$CURRENT_METHOD" || -z "$CURRENT_PASSWORD" ]]; then
    err "无法从配置中读取当前参数"
    return 1
  fi
}

show_client_info() {
  load_meta
  local hostinfo ipv4 ipv6 host method password port youtube encoded
  method="${SS_METHOD:-}"
  password="${SS_PASSWORD:-}"
  port="${SS_PORT:-}"
  youtube="${YOUTUBE_IPV6:-off}"

  if [[ -z "$method" || -z "$password" || -z "$port" ]]; then
    read_current_values || return 1
    method="$CURRENT_METHOD"
    password="$CURRENT_PASSWORD"
    port="$CURRENT_PORT"
    youtube="$CURRENT_YOUTUBE"
  fi

  hostinfo=$(get_public_ip)
  ipv4=${hostinfo%%|*}
  ipv6=${hostinfo##*|}
  host="${ipv4:-${ipv6:-YOUR_SERVER_IP}}"
  encoded=$(printf '%s' "${method}:${password}@${host}:${port}" | base64 -w0)

  echo
  info "=============== 当前 SS2022 状态 ==============="
  echo "sing-box版本 : $(sing-box version 2>/dev/null | head -n1 || echo unknown)"
  echo "服务状态     : $(systemctl is-active "$SERVICE_NAME" 2>/dev/null || echo unknown)"
  echo "监听端口     : ${port}"
  echo "加密方式     : ${method}"
  echo "密码         : ${password}"
  echo "全局策略     : prefer_ipv4"
  echo "YouTube IPv6 : ${youtube}"
  echo "公网 IPv4    : ${ipv4:-未检测到}"
  echo "公网 IPv6    : ${ipv6:-未检测到}"
  echo "配置文件     : ${CONFIG_FILE}"
  echo
  echo "ss:// 链接:"
  echo "ss://${encoded}#sing-box-ss2022"
  info "================================================"
  echo
}

change_port() {
  read_current_values
  local new_port
  new_port=$(input_port)
  backup_config
  write_config "$new_port" "$CURRENT_METHOD" "$CURRENT_PASSWORD" "$CURRENT_YOUTUBE"
  validate_config
  restart_service
  msg "端口已更新为: $new_port"
}

change_method() {
  read_current_values
  local new_method new_password
  new_method=$(choose_method)
  new_password=$(generate_password "$new_method")
  backup_config
  write_config "$CURRENT_PORT" "$new_method" "$new_password" "$CURRENT_YOUTUBE"
  validate_config
  restart_service
  msg "加密方式已更新，并已重新生成密码"
  show_client_info
}

regenerate_password() {
  read_current_values
  local new_password
  new_password=$(generate_password "$CURRENT_METHOD")
  backup_config
  write_config "$CURRENT_PORT" "$CURRENT_METHOD" "$new_password" "$CURRENT_YOUTUBE"
  validate_config
  restart_service
  msg "密码已重新生成"
  show_client_info
}

set_youtube_ipv6() {
  read_current_values
  local target="$1"
  backup_config
  write_config "$CURRENT_PORT" "$CURRENT_METHOD" "$CURRENT_PASSWORD" "$target"
  validate_config
  restart_service
  msg "YouTube IPv6 已设置为: $target"
}

manual_set_youtube_ipv6() {
  local choice
  read_current_values
  echo
  info "YouTube IPv6 设置"
  echo "1) 开启 YouTube 相关域名优先 IPv6"
  echo "2) 关闭 YouTube 相关域名优先 IPv6"
  echo "0) 返回"
  read -r -p "请选择 [0-2]: " choice < /dev/tty
  case "$choice" in
    1) set_youtube_ipv6 on ;;
    2) set_youtube_ipv6 off ;;
    0) return 0 ;;
    *) warn "无效选择" ;;
  esac
}

edit_config_file() {
  local editor="${EDITOR:-nano}"
  backup_config
  "$editor" "$CONFIG_FILE"
  if validate_config; then
    restart_service
    msg "配置已保存并重启"
  else
    err "配置校验失败，请检查: $CONFIG_FILE"
  fi
}

show_logs() {
  journalctl -u "$SERVICE_NAME" -n 100 --no-pager || true
}

update_singbox() {
  install_singbox_repo
  apt-get update -y
  apt-get install -y --only-upgrade sing-box
  msg "已升级 sing-box"
  show_client_info
}

uninstall_singbox() {
  if ! confirm_yes "确认卸载 sing-box（保留配置和备份）？"; then
    return 0
  fi
  systemctl stop "$SERVICE_NAME" 2>/dev/null || true
  apt-get remove -y sing-box || true
  msg "已卸载 sing-box，配置仍保留在: $CONFIG_DIR"
}

get_mem_mib() {
  awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo
}

recommend_swap_gib() {
  local mem_mib="$1"
  if (( mem_mib <= 512 )); then
    echo 1
  elif (( mem_mib <= 1024 )); then
    echo 2
  elif (( mem_mib <= 2048 )); then
    echo 2
  elif (( mem_mib <= 4096 )); then
    echo 4
  elif (( mem_mib <= 8192 )); then
    echo 4
  elif (( mem_mib <= 16384 )); then
    echo 8
  else
    echo 8
  fi
}

show_swap_status() {
  echo
  info "=============== 虚拟内存状态 ==============="
  echo "物理内存(MiB): $(get_mem_mib)"
  echo
  swapon --show --bytes || true
  echo
  free -h || true
  info "==========================================="
}

ensure_fstab_swap() {
  grep -qE "^${SWAP_FILE//\//\/}[[:space:]]+none[[:space:]]+swap[[:space:]]+sw" /etc/fstab || \
    echo "${SWAP_FILE} none swap sw 0 0" >> /etc/fstab
}

remove_fstab_swap() {
  sed -i "\#^${SWAP_FILE} none swap sw 0 0#d" /etc/fstab
}

apply_swap_size_gib() {
  local gib="$1"
  local mib=$((gib * 1024))

  if swapon --show=NAME | grep -qx "$SWAP_FILE"; then
    swapoff "$SWAP_FILE"
  fi

  rm -f "$SWAP_FILE"
  if command -v fallocate >/dev/null 2>&1; then
    fallocate -l "${gib}G" "$SWAP_FILE" 2>/dev/null || dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$mib" status=progress
  else
    dd if=/dev/zero of="$SWAP_FILE" bs=1M count="$mib" status=progress
  fi
  chmod 600 "$SWAP_FILE"
  mkswap "$SWAP_FILE" >/dev/null
  swapon "$SWAP_FILE"
  remove_fstab_swap
  ensure_fstab_swap
  msg "Swap 已设置为 ${gib} GiB"
}

set_recommended_swap() {
  local mem_mib rec
  mem_mib=$(get_mem_mib)
  rec=$(recommend_swap_gib "$mem_mib")
  msg "检测到物理内存: ${mem_mib} MiB，推荐 Swap: ${rec} GiB"
  if confirm_yes "按推荐值创建/调整 Swap？"; then
    apply_swap_size_gib "$rec"
    show_swap_status
  fi
}

set_custom_swap() {
  local gib
  while true; do
    read -r -p "请输入自定义 Swap 大小 [GiB，正整数]: " gib < /dev/tty
    if [[ "$gib" =~ ^[1-9][0-9]*$ ]]; then
      apply_swap_size_gib "$gib"
      show_swap_status
      return
    fi
    warn "请输入有效的正整数"
  done
}

delete_swap() {
  if [[ ! -f "$SWAP_FILE" ]]; then
    warn "未发现 ${SWAP_FILE}"
    return 0
  fi
  if ! confirm_yes "确认删除当前 Swap？"; then
    return 0
  fi
  swapoff "$SWAP_FILE" 2>/dev/null || true
  rm -f "$SWAP_FILE"
  remove_fstab_swap
  msg "已删除 Swap"
  show_swap_status
}

swap_menu() {
  while true; do
    local mem_mib rec
    mem_mib=$(get_mem_mib)
    rec=$(recommend_swap_gib "$mem_mib")
    echo
    info "================ 虚拟内存管理 ================"
    echo "物理内存: ${mem_mib} MiB"
    echo "推荐 Swap: ${rec} GiB"
    echo "1) 查看当前 Swap 状态"
    echo "2) 按推荐值创建/调整 Swap"
    echo "3) 自定义 Swap 大小"
    echo "4) 删除 Swap"
    echo "0) 返回"
    echo "============================================="
    local choice
    read -r -p "请选择: " choice < /dev/tty
    case "$choice" in
      1) show_swap_status; pause ;;
      2) set_recommended_swap; pause ;;
      3) set_custom_swap; pause ;;
      4) delete_swap; pause ;;
      0) break ;;
      *) warn "无效选择" ;;
    esac
  done
}


show_bbr_status() {
  echo
  info "================ BBR / TCP 优化状态 ================"
  if [[ -f "$BBR_SYSCTL_FILE" ]]; then
    echo "配置文件: ${BBR_SYSCTL_FILE} (已存在)"
  else
    echo "配置文件: ${BBR_SYSCTL_FILE} (未启用)"
  fi
  echo "当前队列算法: $(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)"
  echo "当前拥塞控制: $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)"
  echo
  sysctl net.core.default_qdisc          net.ipv4.tcp_congestion_control          net.ipv4.tcp_fastopen          net.ipv4.tcp_mtu_probing          vm.swappiness          vm.dirty_ratio          vm.overcommit_memory 2>/dev/null || true
  echo
  lsmod 2>/dev/null | grep -E '^tcp_bbr\b' || true
  info "===================================================="
}

write_bbr_sysctl_file() {
  cat > "$BBR_SYSCTL_FILE" <<'EOF_BBR'
# sing-box manager - BBR / TCP optimize
fs.file-max = 1048576
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 32768
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 134217728
net.core.wmem_max = 134217728
net.ipv4.tcp_rmem = 4096 87380 134217728
net.ipv4.tcp_wmem = 4096 65536 134217728
net.ipv4.tcp_mem = 65536 134217728 268435456
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_low_latency = 1
net.ipv4.tcp_notsent_lowat = 32768
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_fin_timeout = 25
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_max_syn_backlog = 20480
net.ipv4.tcp_syncookies = 1
vm.swappiness = 10
vm.dirty_ratio = 20
vm.overcommit_memory = 2
EOF_BBR
}

enable_bbr_tuning() {
  msg "写入 BBR / TCP 优化参数..."
  write_bbr_sysctl_file
  if modprobe tcp_bbr >/dev/null 2>&1; then
    msg "已加载 tcp_bbr 内核模块"
  else
    warn "未能显式加载 tcp_bbr，若内核已内建 BBR 可忽略"
  fi
  if apply_sysctl_file "$BBR_SYSCTL_FILE"; then
    msg "BBR / TCP 优化参数已应用"
  else
    warn "部分参数未能应用，通常是内核不支持个别项；已尽量应用其余参数"
  fi
  show_bbr_status
}

disable_bbr_tuning() {
  if [[ ! -f "$BBR_SYSCTL_FILE" ]]; then
    warn "未检测到已启用的 BBR 优化配置"
    return 0
  fi
  if ! confirm_yes "确认删除 BBR / TCP 优化配置并尝试恢复默认？"; then
    return 0
  fi
  rm -f "$BBR_SYSCTL_FILE"
  local restore_failed=0
  for kv in     "net.core.default_qdisc=fq_codel"     "net.ipv4.tcp_congestion_control=cubic"     "vm.swappiness=60"     "vm.dirty_ratio=20"     "vm.overcommit_memory=0"
  do
    if ! sysctl -w "$kv" >/dev/null 2>&1; then
      restore_failed=1
    fi
  done
  if (( restore_failed == 0 )); then
    msg "已删除配置，并尝试恢复常见默认项"
  else
    warn "已删除配置文件，但部分默认项恢复失败，可重启后由系统默认 sysctl 接管"
  fi
  show_bbr_status
}

bbr_menu() {
  while true; do
    echo
    info "================ BBR / TCP 优化管理 ================"
    echo "1) 查看当前 BBR / TCP 状态"
    echo "2) 开启 BBR 并应用 TCP 优化参数"
    echo "3) 关闭 BBR / TCP 优化配置"
    echo "0) 返回"
    echo "===================================================="
    local choice
    read -r -p "请选择: " choice < /dev/tty
    case "$choice" in
      1) show_bbr_status; pause ;;
      2) enable_bbr_tuning; pause ;;
      3) disable_bbr_tuning; pause ;;
      0) break ;;
      *) warn "无效选择" ;;
    esac
  done
}

install_flow() {
  ensure_base_packages
  install_singbox_repo
  install_latest_singbox

  local port method password youtube_ipv6
  port=$(input_port)
  method=$(choose_method)
  password=$(generate_password "$method")

  echo
  msg "已生成密码: $password"
  if confirm_yes "是否立即启用 YouTube 相关域名优先走 IPv6？"; then
    youtube_ipv6="on"
  else
    youtube_ipv6="off"
  fi

  backup_config
  write_config "$port" "$method" "$password" "$youtube_ipv6"
  validate_config
  restart_service
  warn "如服务器启用了云防火墙/安全组/UFW，请放行 TCP/UDP 端口: ${port}"
  show_client_info
}

manage_menu() {
  if [[ ! -f "$CONFIG_FILE" ]]; then
    warn "未检测到配置，请先执行安装"
    return
  fi
  while true; do
    echo
    info "================ 管理菜单 ================"
    echo "1) 查看当前状态"
    echo "2) 修改端口"
    echo "3) 修改加密方式（自动重置密码）"
    echo "4) 重新生成密码"
    echo "5) YouTube IPv6 设置"
    echo "6) 虚拟内存管理"
    echo "7) BBR / TCP 优化"
    echo "8) 直接编辑 config.json"
    echo "9) 校验配置并重启服务"
    echo "10) 启动服务"
    echo "11) 停止服务"
    echo "12) 查看服务状态"
    echo "13) 查看最近日志"
    echo "14) 升级 sing-box"
    echo "15) 卸载 sing-box"
    echo "0) 返回主菜单"
    echo "=========================================="
    local choice
    read -r -p "请选择: " choice < /dev/tty
    case "$choice" in
      1) show_client_info; pause ;;
      2) change_port; pause ;;
      3) change_method; pause ;;
      4) regenerate_password; pause ;;
      5) manual_set_youtube_ipv6; pause ;;
      6) swap_menu ;;
      7) bbr_menu ;;
      8) edit_config_file; pause ;;
      9) validate_config && restart_service; pause ;;
      10) start_service; pause ;;
      11) stop_service; pause ;;
      12) show_service_status; pause ;;
      13) show_logs; pause ;;
      14) update_singbox; pause ;;
      15) uninstall_singbox; pause ;;
      0) break ;;
      *) warn "无效选择" ;;
    esac
  done
}

main_menu() {
  while true; do
    echo
    info "========== sing-box SS2022 进阶管理脚本 =========="
    echo "版本: ${SCRIPT_VERSION}"
    echo "支持: Debian 12 / Debian 13"
    echo "1) 安装最新版 sing-box 并配置 SS2022（全局 IPv4 优先）"
    echo "2) 管理已安装的 SS2022"
    echo "3) 单独设置 YouTube 走 IPv6"
    echo "4) 查看当前状态"
    echo "5) 虚拟内存管理"
    echo "6) BBR / TCP 优化"
    echo "0) 退出"
    echo "================================================="
    local choice
    read -r -p "请选择: " choice < /dev/tty
    case "$choice" in
      1) install_flow ;;
      2) manage_menu ;;
      3) manual_set_youtube_ipv6; pause ;;
      4) show_client_info; pause ;;
      5) swap_menu ;;
      6) bbr_menu ;;
      0) exit 0 ;;
      *) warn "无效选择" ;;
    esac
  done
}

require_root
check_os
main_menu
