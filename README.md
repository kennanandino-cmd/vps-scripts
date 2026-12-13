# vps-scripts

Ubuntu / Debian 服务器一键部署 `sing-box`（VLESS + REALITY，TCP 443）+ BBR + 防火墙放行 + Clash 配置生成。

## 一键部署命令（新服务器 root 执行）

```bash
curl -fsSL https://raw.githubusercontent.com/kennanandino-cmd/vps-scripts/main/oneclick-reality.sh | bash
```

## 部署完成后获取配置

- **推荐（带国内直连 + 海外分流）**：在 FinalShell 进入 `/root/singbox-private/`，下载 `VPS-xxx-Clash.yaml` 导入 Clash Verge / FlClash。
- **快速复制单节点链接**（在 FinalShell 运行后复制）：

```bash
cat /root/singbox-private/vless-uri.txt
```

## 可选自定义参数

```bash
SERVER_IP=1.2.3.4 NODE_NAME=VPS-US-02 REALITY_SNI=www.apple.com bash <(curl -fsSL https://raw.githubusercontent.com/kennanandino-cmd/vps-scripts/main/oneclick-reality.sh)
```
