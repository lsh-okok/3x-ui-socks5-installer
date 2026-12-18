# 3x-ui SOCKS5 一键安装

适用于通过 IPv4 SSH 直连的全新 Debian / Ubuntu VPS。安装官方 3x-ui，创建需要账号密码的 Mixed 入站（同一端口支持 SOCKS5 和 HTTP），并用 UFW 限制来源。

## 安装

在 VPS 的 root SSH 会话中执行。建议先阅读 [install.sh](install.sh)。需要 curl，运行时会下载并执行 [3x-ui 官方安装器](https://github.com/MHSanaei/3x-ui/blob/main/install.sh)。

```bash
curl -fsSL https://raw.githubusercontent.com/lsh-okok/3x-ui-socks5-installer/main/install.sh -o /root/3x-ui-socks5.sh && bash /root/3x-ui-socks5.sh
```

按提示输入自己设置的强密码。默认账号 `proxyuser`，端口 `10808`。脚本会在终端明文显示连接信息，避免共享日志或截图。要自定义账号和端口，可在首次运行时将上面最后的 `bash /root/3x-ui-socks5.sh` 替换为以下命令。

```bash
SOCKS_USER=myproxy SOCKS_PORT=10888 bash /root/3x-ui-socks5.sh
```

## 通过 sudo 或 su 切换到 root 后报错

如果 SSH 变量丢失，脚本会根据当前进程的 SSH 父进程和 `ss` 的连接记录尝试恢复。找不到唯一匹配时停止，避免选中其他会话。若已下载脚本，可回到最初通过 SSH 登录的普通用户终端，显式传入连接信息（账号和端口可改）。

```bash
test -n "$SSH_CONNECTION" && sudo env SSH_CONNECTION="$SSH_CONNECTION" SOCKS_USER=myproxy SOCKS_PORT=10808 bash /root/3x-ui-socks5.sh
```

如果是云网页控制台、SSM 或跳板机，建议用自己的电脑直接通过 IPv4 SSH 登录。也可在 root 终端显式设置 `ALLOWED_SOURCE_CIDR` 和 `SSH_PORT`。请使用实际运行代理客户端的网络出口地址，以及服务器上 sshd 的实际监听端口。不要将 VPS 的内网地址或出口地址填入客户端白名单。

## 地址识别

- **客户端** 从 `SSH_CONNECTION` 读取对端公网 IPv4，缺失时尝试 `SSH_CLIENT`，只放行这个地址的 `/32`。SSH 经跳板机、VPN 或浏览器控制台转发时，识别到的可能是中转地址。换网络后白名单不会自动跟随。
- **服务器** 优先使用 SSH 连接的服务器端公网 IPv4。若只有内网地址，脚本向 [ipify](https://www.ipify.org/) 查询出口 IPv4。NAT 出口未必能接收入站连接，请核对云平台公网地址与端口映射。
- **识别失败** 在写防火墙规则和创建代理前停止。仅 IPv6 的 SSH 会话请改用 `ssh -4` 或手动指定客户端 IPv4。当前入站只监听 IPv4。

## 可选参数

| 变量 | 含义 |
| --- | --- |
| `ALLOWED_SOURCE_CIDR` | 指定真实客户端 IPv4 或 CIDR，拒绝 /0 |
| `SERVER_IP` | 手动指定 VPS 公网 IPv4，覆盖显示地址 |
| `SSH_PORT` | VPS 实际 SSH 监听端口，默认从 SSH 会话获取 |
| `SOCKS_USER` / `SOCKS_PORT` | 代理账号和端口 |
| `SOCKS_PASS` | 供自动化使用的单行密码。建议用安全的凭据注入，交互运行可省略 |

## 防火墙与验证

脚本会为指定端口添加允许来源和拒绝其他来源的 TCP/UDP 规则。若 UFW 未启用，会先允许当前 SSH 监听端口，再启用 UFW。这可能中断已有会话或影响其他服务。已有业务请先检查防火墙、备好控制台。若 UFW 已启用，不修改 SSH 规则。安装后续步骤失败时，新增规则仍会保留。

云安全组需要另行允许相同的来源和端口。不要公开面板，建议通过 SSH 隧道管理。SOCKS5 用户名密码认证本身不加密，跨不可信网络使用时请加加密隧道。请妥善保管 `/etc/x-ui/install-result.env`。

在允许的客户端测试，替换 VPS 地址和账号，curl 会提示输入代理密码。

```bash
curl --proxy socks5h://VPS_IP:10808 --proxy-user proxyuser https://api.ipify.org
```

已有官方安装需要有效的 `install-result.env` 和 API Token。脚本会检查端口占用，不用于更新已有入站或刷新旧白名单。仅在自己管理或获授权的服务器上执行。
