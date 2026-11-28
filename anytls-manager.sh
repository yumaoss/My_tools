#!/usr/bin/env bash
# anytls-manager.sh
# AnyTLS (sing-box) + 真实网站 (nginx) 一键管理脚本
# 证书: Let's Encrypt 通配符证书 (Cloudflare DNS-01)
# 输出: Mihomo (Clash.Meta) 节点配置
#
# 用法: bash anytls-manager.sh                交互菜单
#       bash anytls-manager.sh install        安装
#       bash anytls-manager.sh core           更新 sing-box 内核
#       bash anytls-manager.sh nginx          更新 nginx
#       bash anytls-manager.sh site           重新部署网站
#       bash anytls-manager.sh info           查看节点信息 (Mihomo)
#       bash anytls-manager.sh status         运行状态自检
#       bash anytls-manager.sh renew          测试证书续期
#       bash anytls-manager.sh bbr            开启 BBR

set -Eeuo pipefail

# ======================== 可调整参数 ========================
CONF=/etc/anytls-setup.conf
MIHOMO_OUT=/root/mihomo-anytls.yaml
SB_PORT=8443        # sing-box 本地监听 (仅 127.0.0.1)
WEB_PORT=8444       # nginx 网站本地监听 (仅 127.0.0.1)
SITE_HTML_URL="${SITE_HTML_URL:-https://github.com/yumaoss/My_tools/raw/refs/heads/main/index.html}"

SB_DIR=/etc/sing-box
SB_CERT_DIR=$SB_DIR/certs
NGX_DIR=/etc/nginx
LE_DIR=/etc/letsencrypt
CF_INI=$LE_DIR/cloudflare.ini
WWW_DIR=/var/www
# ===========================================================

CF_TOKEN=""
CF_ZONE_ID=""

# ---------- 输出与错误处理 ----------
on_err() { echo "✘ 脚本在第 $1 行出错（退出码 $2）" >&2; }
trap 'on_err "$LINENO" "$?"' ERR

die()  { echo "✘ $*" >&2; exit 1; }
warn() { echo "! $*" >&2; }
info() { echo "• $*"; }
ok()   { echo "✔ $*"; }

confirm() { local a; read -rp "$1 (y/N) " a; [[ "$a" == [yY] ]]; }

# ---------- 环境检查 ----------
require_root() { [[ $EUID -eq 0 ]] || die "请使用 root 运行"; }
require_tty()  { [[ -t 0 ]] || die "需要交互式终端，请先下载脚本再运行，不要通过管道执行"; }
require_os() {
  local os
  [[ -r /etc/os-release ]] || die "无法识别系统"
  os="$(. /etc/os-release; echo "${ID:-} ${ID_LIKE:-}")"
  case "$os" in
    *debian*|*ubuntu*) ;;
    *) die "仅支持 Debian / Ubuntu（当前: $os）" ;;
  esac
  command -v apt-get >/dev/null 2>&1 || die "未找到 apt-get"
  [[ -d /run/systemd/system ]] || die "需要 systemd"
}

# ---------- 校验函数 ----------
RE_DOMAIN='^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{1,62}$'
RE_EMAIL='^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'
RE_TOKEN='^[A-Za-z0-9_-]{20,100}$'

is_domain() { [[ "$1" =~ $RE_DOMAIN ]]; }
is_email()  { [[ "$1" =~ $RE_EMAIL ]]; }
is_token()  { [[ "$1" =~ $RE_TOKEN ]]; }
is_ipv4() {
  local ip="$1" o n
  [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS=. read -ra o <<<"$ip"
  for n in "${o[@]}"; do
    (( 10#$n <= 255 )) || return 1
  done
  return 0
}

# ver_ge A B: A >= B 时返回 0
ver_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | sed -n 1p)" == "$2" ]]; }

# 通配符证书只覆盖一级子域名
check_subdomain() {  # $1=域名 $2=说明
  local d="$1" label="$2" prefix
  is_domain "$d" || die "$label 格式不正确: $d"
  [[ "$d" == *".$ROOT_DOMAIN" ]] || die "$label 必须是 $ROOT_DOMAIN 的子域名: $d"
  prefix="${d%".$ROOT_DOMAIN"}"
  [[ "$prefix" != *.* ]] || die "$label 必须是一级子域名（通配符证书只覆盖一级）: $d"
}

sb_ver() { sing-box version 2>/dev/null | awk 'NR==1{print $3}' | sed 's/-.*//'; }
check_sb_ver() {
  local v; v="$(sb_ver)"
  [[ -n "$v" ]] || die "无法读取 sing-box 版本"
  ver_ge "$v" "1.12.0" || die "sing-box 版本过低 ($v)，AnyTLS 需要 >= 1.12.0"
}

port_listening() { [[ -n "$(ss -ltnH "sport = :$1" 2>/dev/null || true)" ]]; }

check_port_443() {
  local occ
  occ="$(ss -ltnpH 'sport = :443' 2>/dev/null || true)"
  if [[ -n "$occ" && "$occ" != *'"nginx"'* ]]; then
    warn "443 端口已被其他程序占用:"
    echo "$occ" >&2
    confirm "仍要继续吗?" || exit 1
  fi
}

# ---------- 配置文件读写 ----------
load_conf() { if [[ -f $CONF ]]; then . "$CONF"; fi; }
need_installed() {
  load_conf
  [[ -n "${WEB_DOMAIN:-}" ]] || die "尚未安装，请先执行安装"
}
save_conf() {
  : > "$CONF"
  chmod 600 "$CONF"
  {
    printf 'ROOT_DOMAIN=%q\n'   "$ROOT_DOMAIN"
    printf 'WEB_DOMAIN=%q\n'    "$WEB_DOMAIN"
    printf 'PROXY_DOMAIN=%q\n'  "$PROXY_DOMAIN"
    printf 'PASSWORD=%q\n'      "$PASSWORD"
    printf 'SERVER_IP=%q\n'     "$SERVER_IP"
    printf 'CLIENT_ADDR=%q\n'   "$CLIENT_ADDR"
    printf 'NODE_NAME=%q\n'     "$NODE_NAME"
  } >> "$CONF"
}

# ---------- 服务辅助 ----------
wait_active() {  # $1=服务名
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if systemctl is-active --quiet "$1"; then return 0; fi
    sleep 1
  done
  return 1
}
restart_checked() {  # $1=服务名
  systemctl restart "$1" || true
  sleep 2
  if ! wait_active "$1"; then
    journalctl -u "$1" -n 20 --no-pager >&2 || true
    die "$1 启动失败，请查看上方日志"
  fi
}

# ---------- Cloudflare API ----------
cf_api() {
  curl -sS --max-time 30 \
    -H "Authorization: Bearer $CF_TOKEN" \
    -H "Content-Type: application/json" "$@"
}
cf_check() {  # $1=响应 $2=操作描述
  local msg
  if ! jq -e '.success == true' <<<"$1" >/dev/null 2>&1; then
    msg="$(jq -r '.errors[0].message // empty' <<<"$1" 2>/dev/null || true)"
    die "$2 失败: ${msg:-无法解析 Cloudflare 响应}"
  fi
}
cf_zone() {
  local resp
  resp="$(cf_api "https://api.cloudflare.com/client/v4/zones?name=$ROOT_DOMAIN")" \
    || die "无法连接 Cloudflare API，请检查网络"
  cf_check "$resp" "查询域名 $ROOT_DOMAIN"
  CF_ZONE_ID="$(jq -r '.result[0].id // empty' <<<"$resp")"
  [[ -n "$CF_ZONE_ID" ]] \
    || die "Cloudflare 上找不到 $ROOT_DOMAIN；请确认域名已添加，且 Token 含 Zone:Zone:Read 并包含该域名"
}
cf_upsert_a() {  # $1=完整域名 $2=IP
  local name="$1" ip="$2" resp id data base
  base="https://api.cloudflare.com/client/v4/zones/$CF_ZONE_ID/dns_records"
  resp="$(cf_api "$base?type=A&name=$name")" || die "查询 DNS 记录失败 ($name)"
  cf_check "$resp" "查询 DNS 记录 $name（需要 Zone:DNS:Edit 权限）"
  id="$(jq -r '.result[0].id // empty' <<<"$resp")"
  data="$(jq -nc --arg n "$name" --arg c "$ip" \
          '{type:"A",name:$n,content:$c,ttl:120,proxied:false}')"
  if [[ -n "$id" ]]; then
    resp="$(cf_api -X PUT "$base/$id" --data "$data")" || die "更新 DNS 记录失败 ($name)"
  else
    resp="$(cf_api -X POST "$base" --data "$data")" || die "创建 DNS 记录失败 ($name)"
  fi
  cf_check "$resp" "设置 DNS 记录 $name（如存在同名 CNAME 请先删除）"
  ok "DNS: $name -> $ip (仅DNS/灰云)"
}

# ---------- 静态网站 ----------
write_placeholder() {
  cat > "$1/index.html" <<'EOF'
<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Welcome</title>
<style>body{font-family:system-ui,sans-serif;max-width:640px;margin:15vh auto;padding:0 1rem;color:#333}</style>
</head><body><h1>Welcome</h1><p>Our site is under construction. Please check back soon.</p></body></html>
EOF
}

deploy_site() {  # $1=网站域名
  local webroot="$WWW_DIR/$1" tmp
  tmp="$(mktemp -d)"
  mkdir -p "$webroot"
  if curl -fL --retry 3 --connect-timeout 15 --max-time 60 --max-filesize 5242880 \
       -o "$tmp/index.html" "$SITE_HTML_URL" 2>/dev/null \
     && [[ -s "$tmp/index.html" ]] \
     && grep -qiE '<html|<!doctype html' "$tmp/index.html"; then
    cp -f "$tmp/index.html" "$webroot/index.html"
    ok "已部署 index.html 到 $webroot"
  else
    warn "下载失败或内容不是 HTML，改用占位页（可稍后执行 site 重新部署）"
    write_placeholder "$webroot"
  fi
  if [[ ! -f "$webroot/robots.txt" ]]; then
    printf 'User-agent: *\nAllow: /\n' > "$webroot/robots.txt"
  fi
  chown -R www-data:www-data "$webroot" 2>/dev/null || true
  find "$webroot" -type d -exec chmod 755 {} +
  find "$webroot" -type f -exec chmod 644 {} +
  rm -rf "$tmp"
}

do_redeploy_site() {
  need_installed
  deploy_site "$WEB_DOMAIN"
  nginx -t || die "nginx 配置校验失败"
  systemctl reload nginx
  ok "网站已重新部署"
}

# ---------- 证书 ----------
issue_cert() {
  local live="$LE_DIR/live/$WEB_DOMAIN" san=""
  if [[ -s "$live/fullchain.pem" ]]; then
    san="$(openssl x509 -in "$live/fullchain.pem" -noout -ext subjectAltName 2>/dev/null || true)"
    if [[ "$san" == *"DNS:*.$ROOT_DOMAIN"* ]]; then
      if openssl x509 -in "$live/fullchain.pem" -noout -checkend 2592000 >/dev/null 2>&1; then
        ok "已有有效的 *.$ROOT_DOMAIN 证书（剩余 30 天以上），跳过申请"
        return 0
      fi
    else
      warn "现有证书不是 *.$ROOT_DOMAIN 通配符证书，将删除后重新申请"
      certbot delete --cert-name "$WEB_DOMAIN" --non-interactive >/dev/null 2>&1 || true
    fi
  fi

  certbot certonly --dns-cloudflare \
    --dns-cloudflare-credentials "$CF_INI" \
    --dns-cloudflare-propagation-seconds 30 \
    --cert-name "$WEB_DOMAIN" \
    -d "*.$ROOT_DOMAIN" \
    --email "$EMAIL" --agree-tos --no-eff-email --non-interactive \
    || die "证书申请失败，请检查 Token 权限(Zone:DNS:Edit + Zone:Zone:Read)与 /var/log/letsencrypt/letsencrypt.log"

  [[ -s "$live/fullchain.pem" && -s "$live/privkey.pem" ]] || die "证书文件缺失: $live"
  ok "通配符证书已签发: *.$ROOT_DOMAIN"
}

write_hook() {
  local hook="$LE_DIR/renewal-hooks/deploy/anytls-reload.sh"
  install -d -m 755 "$SB_CERT_DIR" "$LE_DIR/renewal-hooks/deploy"
  cat > "$hook" <<EOF
#!/bin/bash
set -e
L="$LE_DIR/live/$WEB_DOMAIN"
install -d -m 755 "$SB_CERT_DIR"
cp -f "\$L/fullchain.pem" "$SB_CERT_DIR/fullchain.pem"
cp -f "\$L/privkey.pem"   "$SB_CERT_DIR/privkey.pem"
chown root:root "$SB_CERT_DIR/fullchain.pem" "$SB_CERT_DIR/privkey.pem"
chmod 644 "$SB_CERT_DIR/fullchain.pem"
if getent group sing-box >/dev/null 2>&1; then chgrp sing-box "$SB_CERT_DIR/privkey.pem"; fi
chmod 640 "$SB_CERT_DIR/privkey.pem"
systemctl reload nginx 2>/dev/null || true
systemctl restart sing-box 2>/dev/null || true
EOF
  chmod 755 "$hook"
  "$hook" || die "证书同步到 sing-box 失败"
  systemctl enable --now certbot.timer >/dev/null 2>&1 || true
}

# ---------- nginx / sing-box 配置 ----------
tune_nginx_main() {
  local f="$NGX_DIR/nginx.conf"
  [[ -f "$f" ]] || die "未找到 $f"
  if [[ ! -f "$f.anytls.bak" ]]; then cp -a "$f" "$f.anytls.bak"; fi
  if ! grep -q '^worker_rlimit_nofile' "$f"; then
    sed -i '1i worker_rlimit_nofile 65535;' "$f"
  fi
  sed -i 's/^\([[:space:]]*\)worker_connections[[:space:]]\+[0-9]\+;/\1worker_connections 4096;/' "$f"
  if ! grep -q 'stream.d' "$f"; then
    printf '\nstream {\n    include %s/stream.d/*.conf;\n}\n' "$NGX_DIR" >> "$f"
  fi
}

write_nginx_conf() {
  local nv listen_opts="ssl http2" http2_dir=""
  nv="$(nginx -v 2>&1 | sed -n 's#.*nginx/\([0-9][0-9.]*\).*#\1#p')"
  if [[ -n "$nv" ]] && ver_ge "$nv" "1.25.1"; then
    listen_opts="ssl"
    http2_dir="http2 on;"
  fi

  rm -f "$NGX_DIR/sites-enabled/default" "$NGX_DIR/conf.d/00-http.conf"
  install -d "$NGX_DIR/stream.d" "$NGX_DIR/conf.d"

  cat > "$NGX_DIR/stream.d/sni.conf" <<EOF
map \$ssl_preread_server_name \$backend {
    $PROXY_DOMAIN   127.0.0.1:$SB_PORT;
    default         127.0.0.1:$WEB_PORT;
}
server {
    listen 443;
    ssl_preread on;
    proxy_pass \$backend;
    proxy_connect_timeout 10s;
    proxy_timeout 1h;
}
EOF

  cat > "$NGX_DIR/conf.d/10-site.conf" <<EOF
server {
    listen 127.0.0.1:$WEB_PORT $listen_opts default_server;
    $http2_dir
    server_name $WEB_DOMAIN _;
    server_tokens off;
    ssl_certificate     $LE_DIR/live/$WEB_DOMAIN/fullchain.pem;
    ssl_certificate_key $LE_DIR/live/$WEB_DOMAIN/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    root $WWW_DIR/$WEB_DOMAIN;
    index index.html;
    location / { try_files \$uri \$uri/ =404; }
}
EOF
}

write_singbox_conf() {
  local cfg="$SB_DIR/config.json"
  if [[ -f "$cfg" ]]; then cp -a "$cfg" "$cfg.bak.$(date +%Y%m%d%H%M%S)"; fi
  cat > "$cfg" <<EOF
{
  "log": { "level": "warn", "timestamp": true },
  "inbounds": [{
    "type": "anytls",
    "tag": "anytls-in",
    "listen": "127.0.0.1",
    "listen_port": $SB_PORT,
    "users": [{ "name": "user", "password": "$PASSWORD" }],
    "tls": {
      "enabled": true,
      "server_name": "$PROXY_DOMAIN",
      "alpn": ["h2", "http/1.1"],
      "certificate_path": "$SB_CERT_DIR/fullchain.pem",
      "key_path": "$SB_CERT_DIR/privkey.pem"
    }
  }],
  "outbounds": [{ "type": "direct", "tag": "direct" }]
}
EOF
  chmod 750 "$SB_DIR" 2>/dev/null || true
  if getent group sing-box >/dev/null 2>&1; then
    chgrp sing-box "$SB_DIR" "$cfg"
  fi
  chmod 640 "$cfg"
}

# ---------- sing-box 安装器 ----------
run_sb_installer() {  # $1=空 或 --beta
  local tmp rc=0
  tmp="$(mktemp)"
  if ! curl -fsSL --retry 3 --max-time 60 -o "$tmp" https://sing-box.app/install.sh; then
    rm -f "$tmp"
    return 1
  fi
  # shellcheck disable=SC2086
  sh "$tmp" ${1:-} || rc=$?
  rm -f "$tmp"
  return "$rc"
}

# ---------- 安装 ----------
prompt_inputs() {
  local rnd detected d

  read -rp "主域名 (Cloudflare 上的域名，如 example.com): " ROOT_DOMAIN
  ROOT_DOMAIN="${ROOT_DOMAIN,,}"
  is_domain "$ROOT_DOMAIN" || die "主域名格式不正确"

  read -rp "网站域名 (一级子域名，如 www.$ROOT_DOMAIN): " WEB_DOMAIN
  WEB_DOMAIN="${WEB_DOMAIN,,}"
  check_subdomain "$WEB_DOMAIN" "网站域名"

  rnd="$(openssl rand -hex 5)"
  read -rp "代理域名 (一级子域名，回车使用随机 $rnd.$ROOT_DOMAIN): " PROXY_DOMAIN
  PROXY_DOMAIN="${PROXY_DOMAIN,,}"
  PROXY_DOMAIN="${PROXY_DOMAIN:-$rnd.$ROOT_DOMAIN}"
  check_subdomain "$PROXY_DOMAIN" "代理域名"
  [[ "$WEB_DOMAIN" != "$PROXY_DOMAIN" ]] || die "网站域名与代理域名必须不同"
  case "${PROXY_DOMAIN%%.*}" in
    p|proxy|vpn|node|www|web|api|cdn|ss|ssr|v2|v2ray|trojan|anytls|tls|gfw|fq)
      warn "代理域名 ${PROXY_DOMAIN%%.*} 太容易被猜到，建议使用随机子域名"
      confirm "仍要使用吗?" || exit 1 ;;
  esac

  read -rp "邮箱 (Let's Encrypt 用): " EMAIL
  is_email "$EMAIL" || die "邮箱格式不正确"

  read -rsp "Cloudflare API Token (输入不回显): " CF_TOKEN; echo
  is_token "$CF_TOKEN" || die "Token 格式不正确（请使用 API Token，不要使用 Global API Key，且不要带空格或引号）"

  detected="$(detect_ip || true)"
  read -rp "本机公网 IPv4 [${detected:-请输入}]: " SERVER_IP
  SERVER_IP="${SERVER_IP:-$detected}"
  is_ipv4 "$SERVER_IP" || die "公网 IPv4 格式不正确"

  read -rp "客户端连接地址 (经前置机中转请填前置机 IP/域名) [$SERVER_IP]: " CLIENT_ADDR
  CLIENT_ADDR="${CLIENT_ADDR:-$SERVER_IP}"
  if ! is_ipv4 "$CLIENT_ADDR" && ! is_domain "${CLIENT_ADDR,,}"; then
    die "客户端连接地址格式不正确"
  fi

  read -rp "节点名称 [AnyTLS-${PROXY_DOMAIN%%.*}]: " NODE_NAME
  NODE_NAME="${NODE_NAME:-AnyTLS-${PROXY_DOMAIN%%.*}}"
  NODE_NAME="${NODE_NAME//[\"\\]/}"   # 去掉 YAML 中会出问题的字符
  [[ -n "$NODE_NAME" ]] || NODE_NAME="AnyTLS"

  echo
  echo "-------- 请确认 --------"
  echo "主域名    : $ROOT_DOMAIN"
  echo "网站域名  : $WEB_DOMAIN"
  echo "代理域名  : $PROXY_DOMAIN"
  echo "证书      : *.$ROOT_DOMAIN (通配符)"
  echo "本机 IP   : $SERVER_IP"
  echo "连接地址  : $CLIENT_ADDR"
  echo "------------------------"
  confirm "确认开始安装?" || exit 0
}

detect_ip() {
  local ip u
  for u in https://api.ipify.org https://ifconfig.me/ip https://ipv4.icanhazip.com; do
    ip="$(curl -s4 --max-time 8 "$u" 2>/dev/null | tr -d '[:space:]')" || ip=""
    if is_ipv4 "$ip"; then echo "$ip"; return 0; fi
  done
  return 1
}

do_install() {
  require_os
  if [[ -f $CONF ]]; then
    warn "检测到已有安装，重新安装会生成新密码并覆盖配置"
    confirm "继续?" || exit 0
  fi
  check_port_443

  info "安装基础工具"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y curl jq openssl ca-certificates

  prompt_inputs

  echo "[1/8] 校验 Cloudflare Token 与域名"
  cf_zone
  ok "域名 $ROOT_DOMAIN 校验通过 (zone: ${CF_ZONE_ID:0:8}…)"

  echo "[2/8] 安装 nginx / certbot"
  apt-get install -y nginx libnginx-mod-stream certbot python3-certbot-dns-cloudflare
  nginx -V 2>&1 | grep -q 'stream' || warn "未检测到 stream 模块标识，将在 nginx -t 时进一步验证"

  echo "[3/8] 安装 sing-box"
  if ! command -v sing-box >/dev/null 2>&1; then
    run_sb_installer "" || die "sing-box 安装失败"
  fi
  command -v sing-box >/dev/null 2>&1 || die "未找到 sing-box"
  sing-box version | sed -n 1p
  check_sb_ver

  echo "[4/8] 设置 DNS 并申请通配符证书 (DNS-01)"
  install -d -m 700 "$LE_DIR"
  ( umask 077; printf 'dns_cloudflare_api_token = %s\n' "$CF_TOKEN" > "$CF_INI" )
  chmod 600 "$CF_INI"
  cf_upsert_a "$WEB_DOMAIN" "$SERVER_IP"
  cf_upsert_a "$PROXY_DOMAIN" "$SERVER_IP"
  issue_cert

  echo "[5/8] 配置证书同步与续期钩子"
  write_hook

  echo "[6/8] 部署静态网站"
  deploy_site "$WEB_DOMAIN"

  echo "[7/8] 配置 nginx (SNI 分流 + 本地网站)"
  tune_nginx_main
  write_nginx_conf
  nginx -t || die "nginx 配置校验失败（如提示 ssl_preread 未知，请确认 libnginx-mod-stream 已安装）"
  systemctl enable nginx >/dev/null 2>&1 || true
  restart_checked nginx

  echo "[8/8] 配置 sing-box (AnyTLS)"
  PASSWORD="$(openssl rand -hex 12)"
  write_singbox_conf
  sing-box check -c "$SB_DIR/config.json" || die "sing-box 配置校验失败"
  systemctl enable sing-box >/dev/null 2>&1 || true
  restart_checked sing-box

  save_conf
  echo
  selfcheck || true
  show_info
}

# ---------- 自检 ----------
selfcheck() {
  need_installed
  local code out enddate
  echo "---- 自检 ----"
  if systemctl is-active --quiet nginx;    then ok "nginx 运行中";    else warn "nginx 未运行"; fi
  if systemctl is-active --quiet sing-box; then ok "sing-box 运行中"; else warn "sing-box 未运行"; fi
  if port_listening 443;        then ok "443 已监听";                  else warn "443 未监听"; fi
  if port_listening "$SB_PORT"; then ok "$SB_PORT 已监听 (sing-box)"; else warn "$SB_PORT 未监听"; fi
  if port_listening "$WEB_PORT"; then ok "$WEB_PORT 已监听 (网站)";   else warn "$WEB_PORT 未监听"; fi

  code="$(curl -sk --max-time 10 --resolve "$WEB_DOMAIN:443:127.0.0.1" \
          -o /dev/null -w '%{http_code}' "https://$WEB_DOMAIN/" 2>/dev/null || true)"
  if [[ "$code" == "200" ]]; then ok "网站域名 HTTPS 返回 200"; else warn "网站域名 HTTPS 返回 [${code:-无}]"; fi

  out="$(timeout 10 openssl s_client -connect 127.0.0.1:443 -servername "$PROXY_DOMAIN" \
         </dev/null 2>&1 || true)"
  if [[ "$out" == *"Verify return code: 0"* ]]; then
    ok "代理域名 TLS 握手正常（已进入 AnyTLS）"
  else
    warn "代理域名握手未通过校验: $(grep -m1 'Verify return code' <<<"$out" || echo '无输出')"
  fi

  if [[ -s "$LE_DIR/live/$WEB_DOMAIN/fullchain.pem" ]]; then
    enddate="$(openssl x509 -in "$LE_DIR/live/$WEB_DOMAIN/fullchain.pem" -noout -enddate 2>/dev/null | cut -d= -f2)"
    info "证书到期: ${enddate:-未知}"
  fi
  return 0
}

# ---------- 更新 sing-box 内核 ----------
do_core_update() {
  require_os
  need_installed
  local bin old new ch flag=""
  bin="$(command -v sing-box)" || die "未找到 sing-box"
  old="$(sing-box version | sed -n 1p)"
  info "当前: $old"
  echo "提示: 稳定版与测试版包名不同，切换通道失败时会自动回滚二进制"
  read -rp "安装通道 [1]稳定版 [2]测试版 (默认1): " ch
  if [[ "${ch:-1}" == "2" ]]; then flag="--beta"; fi

  cp -a "$bin" "$bin.bak"
  cp -a "$SB_DIR/config.json" "$SB_DIR/config.json.bak"

  if ! run_sb_installer "$flag"; then
    warn "安装器执行失败，回滚到旧版本"
    cp -af "$bin.bak" "$bin"
    systemctl restart sing-box || true
    exit 1
  fi

  new="$(sing-box version | sed -n 1p)"
  info "更新后: $new"
  if sing-box check -c "$SB_DIR/config.json" \
     && systemctl restart sing-box && sleep 2 && systemctl is-active --quiet sing-box; then
    ok "sing-box 更新成功"
  else
    warn "新版本启动失败，回滚到旧版本"
    cp -af "$bin.bak" "$bin"
    cp -af "$SB_DIR/config.json.bak" "$SB_DIR/config.json"
    systemctl restart sing-box || true
    exit 1
  fi
}

# ---------- 更新 nginx ----------
do_nginx_update() {
  require_os
  need_installed
  local bk
  bk="/root/nginx-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
  info "当前: $(nginx -v 2>&1)"
  tar czf "$bk" "$NGX_DIR" 2>/dev/null || die "配置备份失败，已中止更新"
  ok "配置已备份: $bk"

  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  if ! apt-get install -y --only-upgrade \
        -o Dpkg::Options::="--force-confold" \
        nginx nginx-common libnginx-mod-stream; then
    warn "apt 更新失败，恢复配置备份"
    tar xzf "$bk" -C /
    systemctl restart nginx || true
    exit 1
  fi
  info "更新后: $(nginx -v 2>&1)"

  if nginx -t && systemctl restart nginx && sleep 1 && systemctl is-active --quiet nginx; then
    ok "nginx 更新成功"
  else
    warn "配置校验或启动失败，恢复备份"
    tar xzf "$bk" -C /
    nginx -t && systemctl restart nginx || true
    exit 1
  fi
}

# ---------- BBR ----------
do_bbr() {
  modprobe tcp_bbr 2>/dev/null || true
  if [[ "$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null)" != *bbr* ]]; then
    die "当前内核不支持 BBR"
  fi
  echo tcp_bbr > /etc/modules-load.d/bbr.conf
  cat > /etc/sysctl.d/99-bbr.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
  sysctl --system >/dev/null
  ok "当前拥塞控制: $(sysctl -n net.ipv4.tcp_congestion_control)"
}

# ---------- 节点信息 (Mihomo) ----------
show_info() {
  need_installed
  local yaml
  yaml="$(cat <<EOF
proxies:
  - name: "$NODE_NAME"
    type: anytls
    server: $CLIENT_ADDR
    port: 443
    password: "$PASSWORD"
    client-fingerprint: chrome
    udp: true
    idle-session-check-interval: 30
    idle-session-timeout: 30
    min-idle-session: 0
    sni: "$PROXY_DOMAIN"
    alpn:
      - h2
      - http/1.1
    skip-cert-verify: false
EOF
)"
  ( umask 077; printf '%s\n' "$yaml" > "$MIHOMO_OUT" )

  cat <<EOF

================ 部署信息 ================
本机 IP   : $SERVER_IP
连接地址  : $CLIENT_ADDR
网站域名  : $WEB_DOMAIN   (浏览器访问应看到网页)
代理域名  : $PROXY_DOMAIN (仅用作客户端 SNI；浏览器直接访问它不会有网页，属正常)
证书      : *.$ROOT_DOMAIN (通配符)
密码      : $PASSWORD
sing-box  : $(sing-box version | sed -n 1p)
nginx     : $(nginx -v 2>&1)

---------- Mihomo 节点 (已保存到 $MIHOMO_OUT) ----------
$yaml

---------- proxy-groups 示例 ----------
proxy-groups:
  - name: PROXY
    type: select
    proxies:
      - "$NODE_NAME"

注意:
  1. 需要支持 anytls 的较新 Mihomo 内核。
  2. 防火墙只需放行 443/TCP，无需 80。
  3. Cloudflare 中两条 A 记录必须是灰云(仅DNS)。
EOF
}

do_status()     { need_installed; selfcheck; }
do_renew_test() { certbot renew --dry-run; }

# ---------- 入口 ----------
usage() {
  cat <<'EOF'
用法: bash anytls-manager.sh [命令]
  (无参数)  交互菜单
  install   安装 (sing-box + nginx + 通配符证书 + DNS + 网站)
  core      更新 sing-box 内核
  nginx     更新 nginx
  site      重新部署网站
  info      查看节点信息 (Mihomo)
  status    运行状态自检
  renew     测试证书续期
  bbr       开启 BBR
EOF
}

menu() {
  local n
  cat <<'EOF'
=========== AnyTLS 管理 ===========
 1) 安装 (sing-box + nginx + 通配符证书 + DNS + 网站)
 2) 更新 sing-box 内核
 3) 更新 nginx
 4) 查看节点信息 (Mihomo)
 5) 重新部署网站
 6) 运行状态自检
 7) 测试证书续期
 8) 开启 BBR
 0) 退出
EOF
  read -rp "请选择: " n
  case "$n" in
    1) do_install ;;
    2) do_core_update ;;
    3) do_nginx_update ;;
    4) show_info ;;
    5) do_redeploy_site ;;
    6) do_status ;;
    7) do_renew_test ;;
    8) do_bbr ;;
    *) exit 0 ;;
  esac
}

main() {
  case "${1:-}" in
    -h|--help|help) usage; return 0 ;;
  esac
  require_root
  case "${1:-}" in
    install) require_tty; do_install ;;
    core)    require_tty; do_core_update ;;
    nginx)   do_nginx_update ;;
    site)    do_redeploy_site ;;
    info)    show_info ;;
    status)  do_status ;;
    renew)   do_renew_test ;;
    bbr)     do_bbr ;;
    "")      require_tty; menu ;;
    *)       usage; exit 1 ;;
  esac
}

# 被 source 时不执行（便于测试）
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
