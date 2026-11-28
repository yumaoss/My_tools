#!/usr/bin/env bash
# anytls-manager.sh  AnyTLS + 真实网站 管理脚本 (Cloudflare DNS-01, 输出适配 Mihomo)
# 用法: bash anytls-manager.sh              菜单
#       bash anytls-manager.sh install|core|nginx|site|info|status|renew|bbr
set -euo pipefail

CONF=/etc/anytls-setup.conf
CF_INI=/etc/letsencrypt/cloudflare.ini
MIHOMO_OUT=/root/mihomo-anytls.yaml
SB_PORT=8443       # sing-box 本地监听
WEB_PORT=8444      # nginx 网站本地监听
SITE_HTML_URL="${SITE_HTML_URL:-https://github.com/yumaoss/My_tools/raw/refs/heads/main/index.html}"

[[ $EUID -eq 0 ]] || { echo "请用 root 运行"; exit 1; }

die() { echo "✘ $*" >&2; exit 1; }
load_conf() { [[ -f $CONF ]] && source "$CONF" || true; }
need_installed() { load_conf; [[ -n "${WEB_DOMAIN:-}" ]] || die "尚未安装，请先执行安装"; }

# 版本比较: ver_ge 1.12.1 1.12.0 -> 真
ver_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" == "$2" ]]; }
sb_ver() { local v; v="$(sing-box version | awk 'NR==1{print $3}')"; echo "${v%%-*}"; }
check_sb_ver() {
  ver_ge "$(sb_ver)" "1.12.0" || die "sing-box 版本过低 ($(sb_ver))，AnyTLS 需要 >= 1.12.0"
}

# ---------- Cloudflare API ----------
cf_api() {
  curl -fsS -H "Authorization: Bearer $CF_TOKEN" -H "Content-Type: application/json" "$@"
}
cf_upsert_a() {   # $1=完整域名 $2=IP
  local name="$1" ip="$2" zone id data
  zone="$(cf_api "https://api.cloudflare.com/client/v4/zones?name=$ROOT_DOMAIN" | jq -r '.result[0].id // empty')"
  [[ -n "$zone" ]] || die "在 Cloudflare 找不到域名 $ROOT_DOMAIN，请检查 Token 权限"
  id="$(cf_api "https://api.cloudflare.com/client/v4/zones/$zone/dns_records?type=A&name=$name" | jq -r '.result[0].id // empty')"
  data="{\"type\":\"A\",\"name\":\"$name\",\"content\":\"$ip\",\"ttl\":120,\"proxied\":false}"
  if [[ -n "$id" ]]; then
    cf_api -X PUT "https://api.cloudflare.com/client/v4/zones/$zone/dns_records/$id" --data "$data" >/dev/null
  else
    cf_api -X POST "https://api.cloudflare.com/client/v4/zones/$zone/dns_records" --data "$data" >/dev/null
  fi
  echo "  已设置 $name -> $ip (仅DNS，灰云)"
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

deploy_site() {
  local domain="$1" webroot="/var/www/$1" tmp
  tmp="$(mktemp -d)"
  mkdir -p "$webroot"
  if curl -fL --retry 3 --connect-timeout 15 -o "$tmp/index.html" "$SITE_HTML_URL" \
     && [[ -s "$tmp/index.html" ]] \
     && grep -qiE '<html|<!doctype html' "$tmp/index.html"; then
    cp -f "$tmp/index.html" "$webroot/index.html"
    echo "  已部署 index.html 到 $webroot"
  else
    echo "  下载失败或内容不是 HTML，改用占位页"
    write_placeholder "$webroot"
  fi
  [[ -f "$webroot/robots.txt" ]] || printf 'User-agent: *\nAllow: /\n' > "$webroot/robots.txt"
  chown -R www-data:www-data "$webroot"
  find "$webroot" -type d -exec chmod 755 {} \;
  find "$webroot" -type f -exec chmod 644 {} \;
  rm -rf "$tmp"
}
do_redeploy_site() {
  need_installed
  deploy_site "$WEB_DOMAIN"
  systemctl reload nginx
  echo "✔ 网站已重新部署"
}

# ---------- 安装 ----------
do_install() {
  if [[ -f $CONF ]]; then
    read -rp "检测到已安装，重新安装会生成新密码，继续? (y/N) " a
    [[ "$a" == "y" ]] || exit 0
  fi
  if ss -ltnH 'sport = :443' 2>/dev/null | grep -q .; then
    echo "警告: 443 端口已被占用:"; ss -ltnp 'sport = :443' || true
    read -rp "继续? (y/N) " a; [[ "$a" == "y" ]] || exit 1
  fi

  local detected
  read -rp "主域名 (Cloudflare 上的域名，如 example.com): " ROOT_DOMAIN
  read -rp "网站域名 (如 www.example.com): " WEB_DOMAIN
  read -rp "代理域名 (如 p.example.com): " PROXY_DOMAIN
  read -rp "邮箱 (Let's Encrypt 用): " EMAIL
  read -rsp "Cloudflare API Token: " CF_TOKEN; echo
  [[ -n "$ROOT_DOMAIN" && -n "$WEB_DOMAIN" && -n "$PROXY_DOMAIN" && -n "$EMAIL" && -n "$CF_TOKEN" ]] || die "输入不能为空"
  [[ "$WEB_DOMAIN" != "$PROXY_DOMAIN" ]] || die "网站域名与代理域名必须不同"

  detected="$(curl -s4 --max-time 10 https://api.ipify.org || curl -s4 --max-time 10 https://ifconfig.me || true)"
  read -rp "本机公网 IP [${detected:-请输入}]: " SERVER_IP
  SERVER_IP="${SERVER_IP:-$detected}"
  [[ -n "$SERVER_IP" ]] || die "获取公网 IP 失败"
  read -rp "客户端连接地址 (经前置机中转请填前置机IP/域名) [$SERVER_IP]: " CLIENT_ADDR
  CLIENT_ADDR="${CLIENT_ADDR:-$SERVER_IP}"
  read -rp "节点名称 [AnyTLS-${PROXY_DOMAIN%%.*}]: " NODE_NAME
  NODE_NAME="${NODE_NAME:-AnyTLS-${PROXY_DOMAIN%%.*}}"

  echo "[1/8] 校验 Cloudflare Token"
  cf_api https://api.cloudflare.com/client/v4/user/tokens/verify | jq -e '.success' >/dev/null \
    || die "Cloudflare Token 无效"

  echo "[2/8] 安装依赖"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y nginx libnginx-mod-stream certbot python3-certbot-dns-cloudflare curl jq openssl

  echo "[3/8] 安装 sing-box"
  command -v sing-box >/dev/null || curl -fsSL https://sing-box.app/install.sh | sh
  sing-box version | head -1
  check_sb_ver

  echo "[4/8] 设置 DNS 并申请证书 (DNS-01)"
  umask 077
  printf 'dns_cloudflare_api_token = %s\n' "$CF_TOKEN" > "$CF_INI"
  chmod 600 "$CF_INI"
  umask 022
  cf_upsert_a "$WEB_DOMAIN" "$SERVER_IP"
  cf_upsert_a "$PROXY_DOMAIN" "$SERVER_IP"
  certbot certonly --dns-cloudflare \
    --dns-cloudflare-credentials "$CF_INI" \
    --dns-cloudflare-propagation-seconds 30 \
    --cert-name "$WEB_DOMAIN" \
    -d "$WEB_DOMAIN" -d "$PROXY_DOMAIN" \
    --email "$EMAIL" --agree-tos --no-eff-email --non-interactive

  echo "[5/8] 证书续期钩子"
  mkdir -p /etc/sing-box/certs /etc/letsencrypt/renewal-hooks/deploy
  cat > /etc/letsencrypt/renewal-hooks/deploy/reload.sh <<EOF
#!/bin/bash
L=/etc/letsencrypt/live/$WEB_DOMAIN
cp \$L/fullchain.pem /etc/sing-box/certs/fullchain.pem
cp \$L/privkey.pem   /etc/sing-box/certs/privkey.pem
chmod 644 /etc/sing-box/certs/fullchain.pem
chown root:root /etc/sing-box/certs/*.pem
if getent group sing-box >/dev/null; then chgrp sing-box /etc/sing-box/certs/privkey.pem; fi
chmod 640 /etc/sing-box/certs/privkey.pem
systemctl reload nginx 2>/dev/null || true
systemctl restart sing-box 2>/dev/null || true
EOF
  chmod +x /etc/letsencrypt/renewal-hooks/deploy/reload.sh
  bash /etc/letsencrypt/renewal-hooks/deploy/reload.sh || true

  echo "[6/8] 部署静态网站"
  deploy_site "$WEB_DOMAIN"

  echo "[7/8] 配置 nginx (stream 分流 + 本地网站)"
  rm -f /etc/nginx/sites-enabled/default /etc/nginx/conf.d/00-http.conf
  mkdir -p /etc/nginx/stream.d
  cat > /etc/nginx/stream.d/sni.conf <<EOF
map \$ssl_preread_server_name \$backend {
    $PROXY_DOMAIN   127.0.0.1:$SB_PORT;
    default         127.0.0.1:$WEB_PORT;
}
server {
    listen 443;
    ssl_preread on;
    proxy_pass \$backend;
    proxy_connect_timeout 10s;
}
EOF
  grep -q "stream.d" /etc/nginx/nginx.conf || \
    printf '\nstream {\n    include /etc/nginx/stream.d/*.conf;\n}\n' >> /etc/nginx/nginx.conf

  cat > /etc/nginx/conf.d/10-site.conf <<EOF
server {
    listen 127.0.0.1:$WEB_PORT ssl http2 default_server;
    server_name $WEB_DOMAIN _;
    server_tokens off;
    ssl_certificate     /etc/letsencrypt/live/$WEB_DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$WEB_DOMAIN/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    root /var/www/$WEB_DOMAIN;
    index index.html;
    location / { try_files \$uri \$uri/ =404; }
}
EOF
  nginx -t
  systemctl enable nginx
  systemctl restart nginx

  echo "[8/8] 配置 sing-box (AnyTLS)"
  PASSWORD="$(openssl rand -hex 12)"
  cat > /etc/sing-box/config.json <<EOF
{
  "log": { "level": "warn" },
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
      "certificate_path": "/etc/sing-box/certs/fullchain.pem",
      "key_path": "/etc/sing-box/certs/privkey.pem"
    }
  }],
  "outbounds": [{ "type": "direct" }]
}
EOF
  sing-box check -c /etc/sing-box/config.json
  systemctl enable sing-box
  systemctl restart sing-box

  cat > "$CONF" <<EOF
ROOT_DOMAIN="$ROOT_DOMAIN"
WEB_DOMAIN="$WEB_DOMAIN"
PROXY_DOMAIN="$PROXY_DOMAIN"
PASSWORD="$PASSWORD"
SERVER_IP="$SERVER_IP"
CLIENT_ADDR="$CLIENT_ADDR"
NODE_NAME="$NODE_NAME"
EOF
  chmod 600 "$CONF"

  selfcheck || true
  show_info
}

# ---------- 自检 ----------
selfcheck() {
  need_installed
  echo "---- 自检 ----"
  systemctl is-active --quiet nginx    && echo "✔ nginx 运行中"    || echo "✘ nginx 未运行"
  systemctl is-active --quiet sing-box && echo "✔ sing-box 运行中" || echo "✘ sing-box 未运行"
  ss -ltnH 'sport = :443'      | grep -q . && echo "✔ 443 已监听"           || echo "✘ 443 未监听"
  ss -ltnH "sport = :$SB_PORT" | grep -q . && echo "✔ $SB_PORT 已监听 (sing-box)" || echo "✘ $SB_PORT 未监听"
  local code
  code="$(curl -sk --max-time 10 --resolve "$WEB_DOMAIN:443:127.0.0.1" -o /dev/null -w '%{http_code}' "https://$WEB_DOMAIN/" || true)"
  [[ "$code" == "200" ]] && echo "✔ 网站 HTTPS 返回 200" || echo "✘ 网站 HTTPS 返回 [$code]"
}

# ---------- 更新 sing-box 内核 ----------
do_core_update() {
  need_installed
  local bin old new ch
  bin="$(command -v sing-box)"
  old="$(sing-box version | head -1)"
  echo "当前: $old"
  read -rp "安装通道 [1]稳定版 [2]测试版 (默认1): " ch
  cp -a "$bin" "$bin.bak"
  cp -a /etc/sing-box/config.json /etc/sing-box/config.json.bak
  if [[ "${ch:-1}" == "2" ]]; then
    curl -fsSL https://sing-box.app/install.sh | sh -s -- --beta
  else
    curl -fsSL https://sing-box.app/install.sh | sh
  fi
  new="$(sing-box version | head -1)"
  echo "更新后: $new"
  if sing-box check -c /etc/sing-box/config.json \
     && systemctl restart sing-box && sleep 2 && systemctl is-active --quiet sing-box; then
    echo "✔ sing-box 更新成功"
  else
    echo "✘ 新版本启动失败，回滚到旧版本"
    cp -a "$bin.bak" "$bin"
    systemctl restart sing-box || true
    exit 1
  fi
}

# ---------- 更新 nginx ----------
do_nginx_update() {
  need_installed
  local bk="/root/nginx-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
  echo "当前: $(nginx -v 2>&1)"
  tar czf "$bk" /etc/nginx 2>/dev/null && echo "配置已备份: $bk"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y --only-upgrade \
    -o Dpkg::Options::="--force-confold" \
    nginx nginx-common libnginx-mod-stream
  echo "更新后: $(nginx -v 2>&1)"
  if nginx -t && systemctl restart nginx; then
    echo "✔ nginx 更新成功"
  else
    echo "✘ 配置校验失败，恢复备份"
    tar xzf "$bk" -C /
    nginx -t && systemctl restart nginx
    exit 1
  fi
}

# ---------- BBR ----------
do_bbr() {
  cat > /etc/sysctl.d/99-bbr.conf <<'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
  sysctl --system >/dev/null
  echo "当前拥塞控制: $(sysctl -n net.ipv4.tcp_congestion_control)"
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
  printf '%s\n' "$yaml" > "$MIHOMO_OUT"
  chmod 600 "$MIHOMO_OUT"

  cat <<EOF

================ 部署信息 ================
本机 IP   : $SERVER_IP
连接地址  : $CLIENT_ADDR
网站域名  : $WEB_DOMAIN   (浏览器访问应看到网页)
代理域名  : $PROXY_DOMAIN (仅用作客户端 SNI)
密码      : $PASSWORD
sing-box  : $(sing-box version | head -1)
nginx     : $(nginx -v 2>&1)

---------- Mihomo 节点 (已保存到 $MIHOMO_OUT) ----------
$yaml

---------- proxy-groups 示例 ----------
proxy-groups:
  - name: PROXY
    type: select
    proxies:
      - "$NODE_NAME"

说明:
  1. 需要较新的 Mihomo 内核 (支持 anytls)。
  2. 防火墙只需放行 443，无需 80。
  3. 两条 DNS 记录必须是灰云(仅DNS)。
EOF
}

do_status() { need_installed; selfcheck; }
do_renew_test() { certbot renew --dry-run; }

# ---------- 入口 ----------
menu() {
  cat <<'EOF'
=========== AnyTLS 管理 ===========
 1) 安装 (sing-box + nginx + 证书 + DNS + 网站)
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
    1) do_install ;; 2) do_core_update ;; 3) do_nginx_update ;;
    4) show_info ;; 5) do_redeploy_site ;; 6) do_status ;;
    7) do_renew_test ;; 8) do_bbr ;; *) exit 0 ;;
  esac
}

case "${1:-}" in
  install) do_install ;; core) do_core_update ;; nginx) do_nginx_update ;;
  info) show_info ;; site) do_redeploy_site ;; status) do_status ;;
  renew) do_renew_test ;; bbr) do_bbr ;; *) menu ;;
esac
