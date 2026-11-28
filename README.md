wget -qO - https://raw.githubusercontent.com/yumaoss/my_tools/refs/heads/main/archive.key | sudo gpg --dearmor -vo /etc/apt/keyrings/xanmod-archive-keyring.gpg


wget https://raw.githubusercontent.com/yumaoss/my_tools/refs/heads/main/check_x86-64_psabi.sh && chmod +x check_x86-64_psabi.sh && ./check_x86-64_psabi.sh

openwrt tcp

cd immortalwrt

mkdir -p files/etc/sysctl.d/

cd sysctl.d

wget https://raw.githubusercontent.com/yumaoss/My_tools/refs/heads/main/10-tcp-buffer.conf

# AnyTLS + 真实网站 一键管理脚本

在一台 VPS 上一键部署 **sing-box AnyTLS** 与一个**真实的 HTTPS 静态网站**，两者共用 443 端口，通过 SNI 自动分流。证书使用 Let's Encrypt（Cloudflare DNS-01 验证），安装完成后直接输出可粘贴的 **Mihomo (Clash.Meta)** 节点配置。

> 仅供自建自用与学习研究，请遵守所在地区的法律法规。

---

## 工作原理

```
                       443/TCP
  客户端 / 浏览器 / 探测者 ──────►  nginx (stream, ssl_preread 读取 SNI)
                                      │
              SNI = 代理域名 ─────────┼──────► sing-box AnyTLS  (127.0.0.1:8443)
                                      │
              其他一切(网站域名/IP) ──┴──────► nginx 真实网站     (127.0.0.1:8444)
```

- 只有你的客户端知道**代理域名**，并用它作为 SNI，流量进入 AnyTLS。
- 浏览器访问、直连 IP、主动探测等，看到的都是一个带有效证书的正常网站。
- 这也是需要**两个域名**的原因：同一个 SNI 无法区分"代理"和"网站"。两个域名可以是同一主域名下的两个子域名。

## 功能

| 功能 | 说明 |
|---|---|
| 一键安装 | nginx + sing-box + 证书 + DNS + 网站，全自动 |
| Cloudflare 集成 | 通过 API Token 自动创建/更新 A 记录，DNS-01 申请证书，**无需开放 80 端口** |
| 真实网站 | 默认部署 `index.html`，下载失败自动使用占位页 |
| Mihomo 输出 | 安装完成与"查看节点信息"均输出 `proxies` 片段，并保存到 `/root/mihomo-anytls.yaml` |
| sing-box 内核更新 | 稳定版 / 测试版可选，更新失败自动回滚 |
| nginx 更新 | 更新前备份配置，校验失败自动恢复 |
| 证书自动续期 | certbot 续期后通过钩子同步证书并重载服务 |
| 状态自检 | 检查服务、端口与网站响应 |
| BBR | 一键开启 |

## 环境要求

- **系统**：Debian / Ubuntu（root 运行）。
- **sing-box ≥ 1.12.0**（AnyTLS 入站需要，脚本会检查）。
- **nginx 带 stream 模块**（脚本会安装 `libnginx-mod-stream`）。
- **域名托管在 Cloudflare**。
- 443 端口未被其他程序占用。

## 安装前准备

### 1. 创建 Cloudflare API Token

1. Cloudflare 控制台 → 右上角头像 → **My Profile → API Tokens → Create Token**。
2. 选择 **Edit zone DNS** 模板，或自定义：
   - 权限：`Zone` → `DNS` → `Edit`
   - 资源：`Include` → `Specific zone` → 选择你的域名
3. 创建后复制 Token，运行脚本时粘贴（输入不回显）。

### 2. 规划两个域名

| 用途 | 示例 | 说明 |
|---|---|---|
| 网站域名 | `www.example.com` | 对外展示的真实网站 |
| 代理域名 | `p.example.com` | 仅用作客户端 SNI，不要对外公开 |

脚本会自动在 Cloudflare 创建这两条 A 记录，并设置为**仅 DNS（灰云）**。

> ⚠️ 两条记录**不能开启橙云代理**。443 上跑的是 AnyTLS 而非 HTTP，Cloudflare 代理无法转发。

### 3. 防火墙放行

只需放行 **443/TCP**（不需要 80）。nftables 示例：

```nft
tcp dport 443 accept
```

如果你使用前置机 DNAT 转发 443 到落地机，则在落地机放行来自前置机的 443 即可，例如：

```nft
ip saddr 前置机IP tcp dport 443 accept
```

## 快速开始

```bash
# 下载脚本（如脚本路径不同，请按仓库实际位置修改）
curl -fsSL -o anytls-manager.sh \
  https://github.com/yumaoss/My_tools/raw/refs/heads/main/anytls-manager.sh

# 运行（菜单模式）
bash anytls-manager.sh
```

选择 **1) 安装**，按提示依次输入：

| 提示 | 示例 | 说明 |
|---|---|---|
| 主域名 | `example.com` | Cloudflare 上的 Zone |
| 网站域名 | `www.example.com` | 真实网站 |
| 代理域名 | `p.example.com` | 客户端 SNI |
| 邮箱 | `me@example.com` | Let's Encrypt 注册用 |
| Cloudflare API Token | （不回显） | 见上文 |
| 本机公网 IP | 自动检测，回车确认 | DNS 记录会指向此 IP |
| 客户端连接地址 | 默认同上 | 经前置机中转时填**前置机 IP/域名** |
| 节点名称 | `AnyTLS-p` | 显示在 Mihomo 中的名称 |

安装完成后会自动执行自检并输出节点信息。

## 命令行用法

```bash
bash anytls-manager.sh              # 交互菜单
bash anytls-manager.sh install      # 安装
bash anytls-manager.sh core         # 更新 sing-box 内核
bash anytls-manager.sh nginx        # 更新 nginx
bash anytls-manager.sh site         # 重新部署网站
bash anytls-manager.sh info         # 查看节点信息 (Mihomo)
bash anytls-manager.sh status       # 运行状态自检
bash anytls-manager.sh renew        # 测试证书续期 (dry-run)
bash anytls-manager.sh bbr          # 开启 BBR
```

## Mihomo 客户端配置

安装完成后输出类似下面的内容（同时保存在 `/root/mihomo-anytls.yaml`）：

```yaml
proxies:
  - name: "AnyTLS-p"
    type: anytls
    server: 203.0.113.10          # 连接地址（直连填落地机 IP；中转填前置机）
    port: 443
    password: "随机生成的密码"
    client-fingerprint: chrome
    udp: true
    idle-session-check-interval: 30
    idle-session-timeout: 30
    min-idle-session: 0
    sni: "p.example.com"          # 必须是代理域名
    alpn:
      - h2
      - http/1.1
    skip-cert-verify: false

proxy-groups:
  - name: PROXY
    type: select
    proxies:
      - "AnyTLS-p"
```

要点：

- 需要**较新的 Mihomo 内核**（支持 `anytls` 类型）。
- `sni` 必须填**代理域名**；填网站域名或 IP 只会看到网站。
- 证书由 Let's Encrypt 签发且包含代理域名，**不需要** `skip-cert-verify: true`。
- 觉得首次连接延迟偏高，可把 `min-idle-session` 调到 2 到 5。

## 更新

### 更新 sing-box 内核

```bash
bash anytls-manager.sh core
```

可选稳定版或测试版。更新前备份二进制与配置；更新后会校验配置并重启，若失败则**自动回滚**到旧版本。

### 更新 nginx

```bash
bash anytls-manager.sh nginx
```

更新前备份 `/etc/nginx` 到 `/root/nginx-backup-时间.tar.gz`；`nginx -t` 不通过则自动恢复。

> 建议**手动**更新内核，因为新版本偶尔会调整配置字段。nginx 的 apt 小版本更新较稳，如需无人值守可自行用 cron 调用 `nginx` 选项。

## 更换网站内容

默认从以下地址下载 `index.html`：

```
https://github.com/yumaoss/My_tools/raw/refs/heads/main/index.html
```

三种方式更换：

```bash
# 1. 指定其他 URL 后重新部署
SITE_HTML_URL="https://example.com/your/index.html" bash anytls-manager.sh site

# 2. 直接把你的静态站点文件放到网站目录
#    /var/www/你的网站域名/

# 3. 放好文件后重载 nginx
systemctl reload nginx
```

部署前建议检查页面源码，确认没有不想要的第三方统计或广告脚本，并用浏览器 F12 查看是否有失败的外部请求。

## 文件位置

| 路径 | 说明 |
|---|---|
| `/etc/anytls-setup.conf` | 脚本保存的安装参数（权限 600） |
| `/root/mihomo-anytls.yaml` | Mihomo 节点片段（权限 600） |
| `/etc/sing-box/config.json` | sing-box 配置 |
| `/etc/sing-box/certs/` | 供 sing-box 使用的证书副本 |
| `/etc/nginx/stream.d/sni.conf` | SNI 分流配置 |
| `/etc/nginx/conf.d/10-site.conf` | 本地网站配置 |
| `/var/www/网站域名/` | 网站文件 |
| `/etc/letsencrypt/cloudflare.ini` | Cloudflare Token（权限 600） |
| `/etc/letsencrypt/renewal-hooks/deploy/reload.sh` | 续期后同步证书并重载服务 |

## 验证与排错

```bash
# 服务状态
systemctl status nginx sing-box
bash anytls-manager.sh status

# 网站应返回 200
curl -I https://你的网站域名

# 以代理域名做 SNI 测试握手（成功后会停住等待输入，Ctrl+C 退出）
openssl s_client -connect 服务器IP:443 -servername 代理域名

# 查看日志
journalctl -u sing-box -e
nginx -t

# 测试证书续期
certbot renew --dry-run
```

### 常见问题

**安装时提示 443 被占用**
先停止占用 443 的程序（`ss -ltnp 'sport = :443'` 查看），再重新安装。

**证书申请失败**
检查 Token 权限是否为 `Zone → DNS → Edit` 且包含对应域名；DNS 传播较慢时可重试。

**sing-box 提示不支持 anytls**
版本低于 1.12.0。执行 `bash anytls-manager.sh core` 更新。

**客户端连不上**

1. 确认两条 DNS 记录是灰云。
2. 确认客户端 `sni` 是代理域名。
3. 确认防火墙放行 443（以及前置机到落地机的链路）。
4. 确认 Mihomo 内核版本支持 AnyTLS。

**证书到期**
certbot 的 systemd timer 会自动续期，续期后钩子会同步证书并重启 sing-box。可用 `certbot renew --dry-run` 确认。

**能否过墙**
握手成功只说明服务端配置正确，不能代表国内网络下一定稳定。需要在国内各运营商网络下实测，并观察数天。IP 本身的信誉与线路质量影响很大。

## 卸载

```bash
systemctl disable --now sing-box
apt-get purge -y sing-box nginx libnginx-mod-stream
rm -rf /etc/sing-box /etc/nginx/stream.d /etc/nginx/conf.d/10-site.conf \
       /etc/anytls-setup.conf /root/mihomo-anytls.yaml /var/www/你的网站域名
certbot delete --cert-name 你的网站域名
rm -f /etc/letsencrypt/cloudflare.ini
```

别忘了到 Cloudflare 删除对应的 DNS 记录，并按需撤销 API Token。

## 免责声明

本项目仅供学习与自建自用。使用者需自行确保使用方式符合所在地区的法律法规，作者不对因使用本项目造成的任何后果负责。
