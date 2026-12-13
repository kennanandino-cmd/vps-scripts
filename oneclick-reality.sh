#!/usr/bin/env bash
# 一键部署 sing-box 双协议（VLESS+REALITY TCP 443 + Hysteria2 晚高峰 UDP Brutal）
# + BBR + QUIC UDP 缓冲优化 + 防火墙增量放行 + 双节点 Clash 配置生成
# 适用系统：Ubuntu / Debian (amd64 / arm64)
# 安全原则：
#   1. 绝不改动 SSH 端口或关闭现有防火墙规则；
#   2. 密钥/密码/UUID 仅在服务器本地随机生成，全程不回显到终端；
#   3. 遇到已有配置自动停止，不覆盖、不轮换密钥；
#   4. 任一步失败自动停止并屏蔽 sing-box 服务，避免留下半成品监听。
#
# 可选环境变量覆盖：
#   SERVER_IP=1.2.3.4          指定公网 IP（NAT 云主机检测不到时可手填）
#   NODE_NAME=VPS-MyNode       指定 REALITY 节点名（Hysteria2 自动命名为 <前缀>-Hysteria2）
#   REALITY_SNI=www.apple.com  指定 REALITY 伪装目标域名
#   HY2_PORT=34843             指定 Hysteria2 UDP 端口（默认随机 20000-55000）
#   HY2_SNI=www.bing.com       指定 Hysteria2 自签名证书 SNI

set -Eeuo pipefail
export LC_ALL=C

PRIVATE_DIR="/root/singbox-private"
SERVER_CONF="/etc/sing-box/private-gateway.json"
HY2_CERT="/etc/sing-box/hy2-cert.pem"
HY2_KEY="/etc/sing-box/hy2-key.pem"
SYSTEMD_DIR="/etc/systemd/system/sing-box.service.d"
SYSTEMD_OVERRIDE="${SYSTEMD_DIR}/90-private-gateway.conf"

info() { printf '\n=== %s ===\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1" >&2; exit 1; }

on_error() {
  local line="$1"
  trap - ERR
  printf '\n[FAIL] 第 %s 行执行失败；已停止后续步骤。\n' "$line" >&2
  if systemctl list-unit-files sing-box.service >/dev/null 2>&1; then
    systemctl stop sing-box.service >/dev/null 2>&1 || true
    systemctl mask --runtime sing-box.service >/dev/null 2>&1 || true
    printf '[SAFE] sing-box 服务已尝试停止并临时屏蔽；SSH 与防火墙未被破坏。\n' >&2
  fi
  exit 1
}
trap 'on_error $LINENO' ERR

info "1/7 环境与安全预检"
test "$(id -u)" -eq 0 || fail "请使用 root 用户执行。"
command -v apt-get >/dev/null 2>&1 || fail "当前仅支持 Debian / Ubuntu (apt-get)。"
command -v dpkg >/dev/null 2>&1 || fail "缺少 dpkg 命令。"
command -v systemctl >/dev/null 2>&1 || fail "当前系统不支持 systemd。"

ARCH="$(dpkg --print-architecture)"
case "$ARCH" in
  amd64|arm64) ;;
  *) fail "暂不支持架构：$ARCH（仅支持 amd64 / arm64）" ;;
esac
echo "系统架构：$ARCH"

for path in "$PRIVATE_DIR" "$SERVER_CONF" "$SYSTEMD_OVERRIDE" "$HY2_KEY" "$HY2_CERT"; do
  if [ -e "$path" ]; then
    fail "已存在 $path，为避免覆盖或轮换密钥已中止。如需重装请先手动备份并清理。"
  fi
done

if [ -n "$(ss -H -ltn 'sport = :443' 2>/dev/null || true)" ]; then
  fail "TCP 443 端口已被占用，请先确认端口占用情况。"
fi
echo "[OK] TCP 443 空闲"

info "2/7 安装基础工具与官方 sing-box"
NEED_PKGS=()
for cmd_pkg in "curl:curl" "openssl:openssl" "python3:python3"; do
  cmd="${cmd_pkg%%:*}"
  pkg="${cmd_pkg##*:}"
  command -v "$cmd" >/dev/null 2>&1 || NEED_PKGS+=("$pkg")
done
if [ ! -d /etc/ssl/certs ]; then
  NEED_PKGS+=("ca-certificates")
fi
if [ "${#NEED_PKGS[@]}" -gt 0 ]; then
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y "${NEED_PKGS[@]}"
fi

mkdir -p /etc/apt/keyrings
curl --proto '=https' --tlsv1.2 -fsSL --connect-timeout 15 --max-time 60 \
  https://sing-box.app/gpg.key -o /etc/apt/keyrings/sagernet.asc
chmod a+r /etc/apt/keyrings/sagernet.asc

cat > /etc/apt/sources.list.d/sagernet.sources <<EOF
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Architectures: ${ARCH}
Signed-By: /etc/apt/keyrings/sagernet.asc
EOF

systemctl mask --runtime sing-box.service
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y sing-box
id sing-box >/dev/null 2>&1 || fail "未找到 sing-box 系统用户。"
SB_VERSION="$(/usr/bin/sing-box version | awk 'NR==1 {v=$0} END {print v}')"
echo "[OK] 已安装：$SB_VERSION"

info "3/7 检测公网 IP 与 REALITY 伪装目标"
is_private_ipv4() {
  case "$1" in
    10.*|127.*|169.254.*|192.168.*|100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*|172.1[6-9].*|172.2[0-9].*|172.3[01].*)
      return 0 ;;
    *)
      return 1 ;;
  esac
}

if [ -z "${SERVER_IP:-}" ]; then
  CANDIDATE_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}' || true)"
  if [ -n "$CANDIDATE_IP" ] && ! is_private_ipv4 "$CANDIDATE_IP"; then
    SERVER_IP="$CANDIDATE_IP"
  else
    SERVER_IP="$(curl -4 -fsS --connect-timeout 10 --max-time 20 https://api.ipify.org || curl -4 -fsS --connect-timeout 10 --max-time 20 https://ifconfig.me/ip || true)"
  fi
fi
[[ "${SERVER_IP:-}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || fail "无法自动识别公网 IPv4，请通过 SERVER_IP=x.x.x.x 指定后重试。"
echo "公网 IPv4：$SERVER_IP"

IP_TAG="${SERVER_IP%%.*}"
NODE_NAME="${NODE_NAME:-VPS-${IP_TAG}-REALITY}"
HY2_NODE_NAME="${HY2_NODE_NAME:-VPS-${IP_TAG}-Hysteria2}"
HY2_SNI="${HY2_SNI:-www.bing.com}"

if [ -n "${REALITY_SNI:-}" ]; then
  SNI_CANDIDATES=("$REALITY_SNI")
else
  SNI_CANDIDATES=("www.microsoft.com" "www.apple.com" "www.cloudflare.com")
fi

SELECTED_SNI=""
for host in "${SNI_CANDIDATES[@]}"; do
  out="$(timeout 15 openssl s_client -4 -connect "${host}:443" \
    -servername "$host" -tls1_3 -alpn h2 \
    -verify_hostname "$host" -verify_return_error \
    -CApath /etc/ssl/certs </dev/null 2>&1 || true)"
  if grep -Fq 'Verify return code: 0 (ok)' <<<"$out" && grep -Fq 'ALPN protocol: h2' <<<"$out"; then
    SELECTED_SNI="$host"
    echo "[OK] 选定 REALITY 伪装目标：$SELECTED_SNI（TLS 1.3 + h2 验证通过）"
    break
  else
    echo "[SKIP] $host 握手未通过，尝试下一个候选..."
  fi
done
[ -n "$SELECTED_SNI" ] || fail "候选 REALITY 伪装目标均未通过 TLS 1.3 + h2 验证。"

info "4/7 本地生成双协议密钥、证书与 Clash 配置（不回显敏感信息）"
install -d -m 755 /etc/sing-box
openssl ecparam -genkey -name prime256v1 -out "$HY2_KEY"
openssl req -new -x509 -days 3650 -key "$HY2_KEY" -out "$HY2_CERT" \
  -subj "/CN=${HY2_SNI}" -addext "subjectAltName=DNS:${HY2_SNI}"
chown root:sing-box "$HY2_KEY" "$HY2_CERT"
chmod 640 "$HY2_KEY"
chmod 644 "$HY2_CERT"

(
  umask 077
  mkdir -p "$PRIVATE_DIR"
  SERVER_IP="$SERVER_IP" NODE_NAME="$NODE_NAME" HY2_NODE_NAME="$HY2_NODE_NAME" \
  SELECTED_SNI="$SELECTED_SNI" HY2_SNI="$HY2_SNI" HY2_PORT="${HY2_PORT:-}" IP_TAG="$IP_TAG" \
  python3 - <<'PY'
import json, os, pathlib, random, secrets, subprocess, uuid

p = pathlib.Path("/root/singbox-private")
server_ip = os.environ["SERVER_IP"]
node_name = os.environ["NODE_NAME"]
hy2_node_name = os.environ["HY2_NODE_NAME"]
sni = os.environ["SELECTED_SNI"]
hy2_sni = os.environ["HY2_SNI"]
ip_tag = os.environ["IP_TAG"]
hy2_port_env = os.environ.get("HY2_PORT", "").strip()

res = subprocess.run(
    ["/usr/bin/sing-box", "generate", "reality-keypair"],
    capture_output=True, text=True, check=True
)
keys = dict(line.split(": ", 1) for line in res.stdout.strip().splitlines())
assert "PrivateKey" in keys and "PublicKey" in keys

fp_raw = subprocess.run(
    ["openssl", "x509", "-noout", "-fingerprint", "-sha256", "-in", "/etc/sing-box/hy2-cert.pem"],
    capture_output=True, text=True, check=True
).stdout.strip()
hy2_fp = fp_raw.split("=", 1)[1].strip().replace(":", "").upper()

used_udp = subprocess.run(["ss", "-H", "-lun"], capture_output=True, text=True).stdout
if hy2_port_env:
    hy2_port = int(hy2_port_env)
    assert 1 <= hy2_port <= 65535 and f":{hy2_port} " not in used_udp, f"UDP 端口不可用：{hy2_port}"
else:
    hy2_port = None
    for _ in range(50):
        cand = random.randint(20000, 55000)
        if f":{cand} " not in used_udp:
            hy2_port = cand
            break
    assert hy2_port is not None, "未能找到空闲 UDP 端口"

uid = str(uuid.uuid4())
sid = secrets.token_hex(8)
port = 443
flow = "xtls-rprx-vision"
fp = "chrome"
pbk = keys["PublicKey"]
hy2_pass = secrets.token_urlsafe(24)

server = {
    "log": {"level": "info", "timestamp": True},
    "dns": {"servers": [{"type": "local", "tag": "system-dns"}]},
    "inbounds": [
        {
            "type": "vless",
            "tag": "vless-in",
            "listen": "0.0.0.0",
            "listen_port": port,
            "users": [{"name": "private-user", "uuid": uid, "flow": flow}],
            "tls": {
                "enabled": True,
                "server_name": sni,
                "reality": {
                    "enabled": True,
                    "handshake": {"server": sni, "server_port": 443},
                    "private_key": keys["PrivateKey"],
                    "short_id": [sid]
                }
            }
        },
        {
            "type": "hysteria2",
            "tag": "hy2-in",
            "listen": "0.0.0.0",
            "listen_port": hy2_port,
            "up_mbps": 200,
            "down_mbps": 200,
            "users": [{"name": "private-user", "password": hy2_pass}],
            "tls": {
                "enabled": True,
                "server_name": hy2_sni,
                "certificate_path": "/etc/sing-box/hy2-cert.pem",
                "key_path": "/etc/sing-box/hy2-key.pem"
            }
        }
    ],
    "outbounds": [{"type": "direct", "tag": "direct"}],
    "route": {"default_domain_resolver": "system-dns", "final": "direct"}
}

client_info = {
    "name": node_name,
    "server": server_ip,
    "port": port,
    "uuid": uid,
    "flow": flow,
    "servername": sni,
    "public_key": pbk,
    "short_id": sid,
    "client_fingerprint": fp,
    "hysteria2": {
        "name": hy2_node_name,
        "server": server_ip,
        "port": hy2_port,
        "password": hy2_pass,
        "sni": hy2_sni,
        "fingerprint": hy2_fp,
        "up": "50 Mbps",
        "down": "200 Mbps"
    }
}

nodes_yaml = f"""proxies:
  - name: "{node_name}"
    type: vless
    server: {server_ip}
    port: {port}
    uuid: "{uid}"
    network: tcp
    flow: {flow}
    udp: true
    packet-encoding: xudp
    tls: true
    servername: {sni}
    client-fingerprint: {fp}
    skip-cert-verify: false
    reality-opts:
      public-key: "{pbk}"
      short-id: "{sid}"

  - name: "{hy2_node_name}"
    type: hysteria2
    server: {server_ip}
    port: {hy2_port}
    password: "{hy2_pass}"
    up: "50 Mbps"
    down: "200 Mbps"
    sni: "{hy2_sni}"
    alpn:
      - h3
    skip-cert-verify: true
    fingerprint: "{hy2_fp}"
"""

full_yaml = f"""mixed-port: 7897
allow-lan: false
bind-address: "127.0.0.1"
mode: rule
log-level: info
ipv6: false

profile:
  store-selected: true
  store-fake-ip: true

{nodes_yaml}
proxy-groups:
  - name: "PRIVATE-PROXY"
    type: select
    proxies:
      - "{node_name}"
      - "{hy2_node_name}"

rule-providers:
  cn-domain:
    type: http
    behavior: domain
    format: mrs
    path: ./rules/cn-domain.mrs
    url: "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo/geosite/cn.mrs"
    interval: 86400
    proxy: PRIVATE-PROXY
  cn-ip:
    type: http
    behavior: ipcidr
    format: mrs
    path: ./rules/cn-ip.mrs
    url: "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo/geoip/cn.mrs"
    interval: 86400
    proxy: PRIVATE-PROXY
  dev-proxy:
    type: inline
    behavior: domain
    payload:
      - "+.anthropic.com"
      - "+.claude.ai"
      - "+.claude.com"
      - "+.github.com"
      - "+.githubusercontent.com"
      - "+.githubassets.com"
      - "+.google.com"
      - "+.googleapis.com"
      - "+.gstatic.com"
      - "+.googlevideo.com"
      - "+.youtube.com"
      - "+.ytimg.com"
      - "+.cursor.com"
      - "+.cursor.sh"
      - "+.chatgpt.com"
      - "+.openai.com"

dns:
  enable: true
  ipv6: false
  enhanced-mode: fake-ip
  fake-ip-range: 198.19.0.1/16
  fake-ip-filter:
    - "*.lan"
    - "*.local"
    - "localhost"
    - "+.msftconnecttest.com"
    - "+.msftncsi.com"
  respect-rules: true
  prefer-h3: false
  default-nameserver:
    - 223.5.5.5
    - 119.29.29.29
  proxy-server-nameserver:
    - "223.5.5.5#DIRECT"
    - "119.29.29.29#DIRECT"
  direct-nameserver:
    - "223.5.5.5#DIRECT"
    - "119.29.29.29#DIRECT"
  direct-nameserver-follow-policy: true
  nameserver:
    - "https://1.1.1.1/dns-query#PRIVATE-PROXY"
    - "https://8.8.8.8/dns-query#PRIVATE-PROXY"
  nameserver-policy:
    "rule-set:dev-proxy":
      - "https://1.1.1.1/dns-query#PRIVATE-PROXY"
      - "https://8.8.8.8/dns-query#PRIVATE-PROXY"
    "rule-set:cn-domain":
      - "223.5.5.5#DIRECT"
      - "119.29.29.29#DIRECT"

rules:
  - "IP-CIDR,{server_ip}/32,DIRECT,no-resolve"
  - "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve"
  - "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve"
  - "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve"
  - "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve"
  - "IP-CIDR,169.254.0.0/16,DIRECT,no-resolve"
  - "IP-CIDR,224.0.0.0/4,DIRECT,no-resolve"
  - "IP-CIDR6,::1/128,DIRECT,no-resolve"
  - "IP-CIDR6,fc00::/7,DIRECT,no-resolve"
  - "IP-CIDR6,fe80::/10,DIRECT,no-resolve"
  - "IP-CIDR6,ff00::/8,DIRECT,no-resolve"
  - "IP-CIDR6,::/0,REJECT,no-resolve"
  - "DOMAIN-SUFFIX,lan,DIRECT"
  - "DOMAIN-SUFFIX,local,DIRECT"
  - "DOMAIN,localhost,DIRECT"
  - "AND,((NETWORK,UDP),(DST-PORT,443),(RULE-SET,dev-proxy)),REJECT"
  - "RULE-SET,dev-proxy,PRIVATE-PROXY"
  - "RULE-SET,cn-domain,DIRECT"
  - "RULE-SET,cn-ip,DIRECT"
  - "AND,((NETWORK,UDP),(DST-PORT,443)),REJECT"
  - "MATCH,PRIVATE-PROXY"
"""

vless_uri = f"vless://{uid}@{server_ip}:{port}?encryption=none&flow={flow}&security=reality&sni={sni}&fp={fp}&pbk={pbk}&sid={sid}&type=tcp#{node_name}\n"
hy2_uri = f"hysteria2://{hy2_pass}@{server_ip}:{hy2_port}/?sni={hy2_sni}&insecure=1#{hy2_node_name}\n"

(p / "server.json").write_text(json.dumps(server, indent=2) + "\n", encoding="utf-8")
(p / "client-info.json").write_text(json.dumps(client_info, indent=2) + "\n", encoding="utf-8")
(p / "hy2-port.txt").write_text(f"{hy2_port}\n", encoding="utf-8")
(p / f"VPS-{ip_tag}-Clash.yaml").write_text(full_yaml, encoding="utf-8")
(p / f"VPS-{ip_tag}-nodes-only.yaml").write_text(nodes_yaml, encoding="utf-8")
(p / "vless-uri.txt").write_text(vless_uri, encoding="utf-8")
(p / "hy2-uri.txt").write_text(hy2_uri, encoding="utf-8")
print(f"[OK] 双节点配置已生成（Hysteria2 端口：{hy2_port}/udp）")
PY
)

HY2_PORT="$(cat "${PRIVATE_DIR}/hy2-port.txt")"
install -d -o sing-box -g sing-box -m 750 /var/lib/sing-box
install -o root -g sing-box -m 640 "${PRIVATE_DIR}/server.json" "$SERVER_CONF"
/usr/bin/sing-box check -c "$SERVER_CONF"
runuser -u sing-box -- /usr/bin/sing-box check -c "$SERVER_CONF"
echo "[OK] sing-box 双重配置校验通过"

info "5/7 配置低权限 systemd 并启动服务（含开机自启）"
install -d -m 755 "$SYSTEMD_DIR"
cat > "$SYSTEMD_OVERRIDE" <<'UNIT'
[Service]
User=sing-box
Group=sing-box
ExecStart=
ExecStart=/usr/bin/sing-box -D /var/lib/sing-box -c /etc/sing-box/private-gateway.json run
CapabilityBoundingSet=
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
UMask=0077
UNIT
chmod 644 "$SYSTEMD_OVERRIDE"

systemctl unmask --runtime sing-box.service
systemctl daemon-reload
systemctl start sing-box.service
sleep 3
systemctl is-active --quiet sing-box.service || fail "sing-box 未处于 active 状态。"
test "$(systemctl show sing-box.service -p NRestarts --value)" = 0 || fail "sing-box 发生重启，请查看 journalctl -u sing-box。"
ss -H -ltnp 'sport = :443' | grep -F 'sing-box' >/dev/null || fail "未检测到 sing-box 监听 TCP 443。"
ss -H -lunp "sport = :${HY2_PORT}" | grep -F 'sing-box' >/dev/null || fail "未检测到 sing-box 监听 UDP ${HY2_PORT}。"
systemctl enable sing-box.service >/dev/null
echo "[OK] sing-box 双协议运行正常并已设置开机自启"

info "6/7 持久化开启 BBR + fq 与 QUIC UDP 缓冲优化"
modprobe tcp_bbr >/dev/null 2>&1 || true
if sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null | grep -w bbr >/dev/null; then
  printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\nnet.core.rmem_max = 8388608\nnet.core.wmem_max = 8388608\n' > /etc/sysctl.d/99-bbr.conf
  sysctl -p /etc/sysctl.d/99-bbr.conf
  echo "[OK] BBR + fq + 8MB UDP 缓冲已启用并持久化"
else
  printf 'net.core.rmem_max = 8388608\nnet.core.wmem_max = 8388608\n' > /etc/sysctl.d/99-bbr.conf
  sysctl -p /etc/sysctl.d/99-bbr.conf
  echo "[WARN] 当前内核不支持 BBR，已完成 8MB UDP 缓冲优化（不影响节点运行）"
fi

info "7/7 增量放行防火墙 TCP 443 与 UDP ${HY2_PORT}（不动 SSH）"
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -E '^Status: active' >/dev/null; then
  ufw allow 443/tcp comment 'sing-box reality'
  ufw allow "${HY2_PORT}/udp" comment 'sing-box hysteria2'
  echo "[OK] UFW 已放行 443/tcp 与 ${HY2_PORT}/udp"
elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
  firewall-cmd --permanent --add-port=443/tcp
  firewall-cmd --permanent --add-port="${HY2_PORT}/udp"
  firewall-cmd --reload
  echo "[OK] firewalld 已放行 443/tcp 与 ${HY2_PORT}/udp"
else
  echo "[INFO] 未检测到启用的本地防火墙（UFW/firewalld），请确认云厂商后台安全组已放行 TCP 443 与 UDP ${HY2_PORT}。"
fi

printf '\n================ 部署完成 ================\n'
printf '公网 IP      : %s\n' "$SERVER_IP"
printf '日常节点     : %s (TCP 443, REALITY -> %s)\n' "$NODE_NAME" "$SELECTED_SNI"
printf '晚高峰节点   : %s (UDP %s, Hysteria2 Brutal)\n' "$HY2_NODE_NAME" "$HY2_PORT"
printf '程序版本     : %s\n' "$SB_VERSION"
printf '服务状态     : %s (%s)\n' \
  "$(systemctl show sing-box.service -p ActiveState --value)" \
  "$(systemctl show sing-box.service -p UnitFileState --value)"
printf '拥塞控制     : %s / %s\n' \
  "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)" \
  "$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)"
printf '客户端配置   : %s/VPS-%s-Clash.yaml（含双节点一键切换）\n' "$PRIVATE_DIR" "$IP_TAG"
printf '单节点片段   : %s/VPS-%s-nodes-only.yaml\n' "$PRIVATE_DIR" "$IP_TAG"
printf '分享链接     : %s/vless-uri.txt 与 %s/hy2-uri.txt\n' "$PRIVATE_DIR" "$PRIVATE_DIR"
printf '==========================================\n'
printf '下一步：用 FinalShell 从 %s/ 下载 VPS-%s-Clash.yaml 导入 Clash Verge / FlClash 即可。\n' "$PRIVATE_DIR" "$IP_TAG"
