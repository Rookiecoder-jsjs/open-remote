# 自建 OpenRemote 服务器

[English](SELF_HOSTING.md) · [项目首页](../README.zh-CN.md)

OpenRemote 的服务端由两个组件构成：`open-remote signal` 负责账号、设备目录、配对与会话信令，并提供网页管理后台；`open-remote relay` 单独运行 STUN / TURN 中继，只在设备无法直连时转发加密流量。两者可部署在同一台主机，也可拆分运行。

> [!WARNING]
> 公网部署**必须使用 HTTPS**（默认 Compose 模板通过 Caddy 自动签发证书）。HTTP 会明文传输密码与登录凭证，只用于本机调试。

## 准备环境

- 一台安装 Docker 与 Docker Compose 的 Linux 服务器。
- 一个公网 IPv4 地址。
- 两个指向该公网 IP 的域名：一个用于账号与信令（`PUBLIC_DOMAIN`），一个用于 STUN / TURN 中继（`TURN_DOMAIN`）。
- 一个可发信的 SMTP 账号（用于发送账号注册与邀请验证码）。

## 使用 Docker Compose 部署

从仓库根目录的 `deploy/` 目录启动服务：

```sh
git clone https://github.com/pepedd864/open-remote.git
cd open-remote/deploy
cp .env.example .env

docker build -t open-remote ..
# 将下一条命令运行两次，为两个密钥分别生成不同的值
docker run --rm open-remote generate-secret
```

编辑 `deploy/.env`，填入真实域名、公网 IPv4、两个不同的密钥（`OPENREMOTE_HOST_KEY` 与 `OPENREMOTE_TURN_SECRET`）、SMTP 邮件配置与管理员邮箱（`OPENREMOTE_ADMIN_EMAILS`），然后启动服务：

```sh
docker compose up -d --build
```

在服务器防火墙与云安全组放行以下端口：

| 端口 | 协议 | 用途 |
| --- | --- | --- |
| 80、443 | TCP | HTTPS 与自动证书签发 |
| 3478 | TCP 和 UDP | STUN / TURN 信令 |
| 49160–49259 | UDP | TURN 中继媒体流量 |

两端使用同一中继实例时，实例会在本机直接转发两端分配的流量，避免重复消耗公网出站带宽；单端中继和跨实例中继需要将分配的 UDP 端口按原端口映射到可达的公网 IPv4。

## 中继控制

### 仅允许直连（启动级开关）

如果不想开放中继流量，在 `deploy/.env` 中设置 `DISABLE_RELAY=true`（命令行参数 `-disable-relay`）：

- 服务器不再签发 TURN 凭证，STUN 仍照常工作。
- 两台设备无法直连时，客户端会明确提示无法直连且服务器未开启中转。
- 该开关不能与 `-relay-only` 同时启用。

### 在线中继策略（`/admin`）

在已配置 TURN 且未开启 `-disable-relay` 时，管理员可在 `https://<你的域名>/admin` →「配置」→「中继策略」实时切换范围（保存在账号目录的 `relay-policy.json`，重启保留，对新会话生效，变更写入审计日志）：

- **全员可用**（默认）：优先 P2P 直连，打不通时自动走中继。
- **仅白名单可用**：仅名单内账号可走中继，其余账号和无账号连接只走直连。
- **除黑名单外可用**：名单内账号只走直连，远程协助中任一方命中均禁用中继。
- **全员禁用**：不重启服务即可临时关闭中继。

删除账号时会自动从白名单/黑名单移除；策略文件损坏时按全员禁用处理。开启 `-disable-relay` 时仍可在后台预配置策略，移除该参数并重启后生效。

如需给单个中继会话设置带宽上限兜底，可在 `.env` 中设置 `RELAY_VIDEO_KBPS`（`-relay-video-kbps`，默认 `0` 表示不额外限速）。

## 管理后台与账号治理

管理后台地址为 `https://<你的域名>/admin`，在 `OPENREMOTE_ADMIN_EMAILS` 中填写管理员邮箱（多个邮箱用逗号分隔）。

- **两步验证**：管理后台默认要求管理员使用密码加两步验证登录（扫码登录不授予后台权限）。自用服务器如不需要强制两步验证，可在 `.env` 中设置 `ADMIN_REQUIRE_2FA=false`（`-admin-require-2fa=false`），未开启两步验证的管理员可凭强密码进入后台；已开启两步验证的管理员仍需验证。
- **关闭公开注册与邀请建号**：新用户自助注册默认开放。管理员可在 `/admin` →「配置」关闭「允许新用户注册」（保存在 `registration.json`），关闭后已发出的自助注册码失效，仅受邀用户可注册，已有账号仍可正常登录与找回密码。在「账号」→「新建账号」输入邮箱可发送 10 分钟有效的六位邀请验证码（需配置 SMTP），收件人在注册页输入邮箱、验证码和自设密码即可完成注册。
- **账号管理**：在「账号」→「管理」中可重发或撤销待验证邀请，对已验证普通账号执行禁用、启用或永久删除（清理会话、设备绑定、协助设置、收藏、壁纸与快捷启动数据；本地局域网配对不受影响）。管理员邮箱不能从后台邀请或删除。
- **连接配额与在线监控**：默认最多注册 `1024` 个账号、保持 `1024` 条长连接，可通过 `MAX_ACCOUNTS` 与 `MAX_CONNECTIONS` 调整。单个账号或单个公网 IP 最多占用连接上限的四分之一（至少 32 条）；每台在线设备最多占 4 条连接。用 systemd 部署时，请将 `LimitNOFILE` 设得高于连接上限。`/admin` 概览实时展示用量、在线用户数（按账号去重，点击可查看列表）与在线客户端版本分布。
- **账号壁纸缩略图**：默认关闭。管理员在告知用户并取得授权后，可在 `/admin` →「配置」开启（保存在 `wallpaper-upload.json`）。关闭时服务端忽略新上传，客户端也不会为账号上传读取本机壁纸；局域网配对设备之间的壁纸缩略图独立于此设置。
- **服务端更新提示**：后台默认低频拉取公开的 Ed25519 签名清单并在 `/admin` 提示服务端新版本（不上报实例信息，也不自动替换或重启）。内网或离线部署可在 `.env` 中设置 `CHECK_UPDATES=false`（`-check-updates=false`）完全关闭。
- **审计与来源 IP**：服务器记录登录、设备连接与会话来源 IP 用于排查异常，审计日志默认保留 90 天（可用 `-audit-retention-days` 调整）。如面向他人提供服务，请事先告知。

## 可选的网页客户端

默认部署后，根路径 `/` 显示服务状态页，`/admin` 独立可用。如需在浏览器中使用 OpenRemote 网页端，请先在装有 Flutter 的机器上从仓库根目录构建：

```sh
(cd apps/openremote && flutter pub get --enforce-lockfile)
./scripts/build-web.sh
test -s .build/web/index.html
```

如果在其他机器构建，将 `.build/web/` 复制到 Docker 主机仓库的相同路径。然后在 [`deploy/compose.yaml`](../deploy/compose.yaml) 的 `signal` 服务 `command` 与 `volumes` 中加入以下两行（保留原有参数和 `account_data` 卷，勿复制 `+` 号）：

```diff
       - -account-dir=/var/lib/open-remote/accounts
+      - -flutter-web-dir=/srv/openremote/web
       - -disable-relay=${DISABLE_RELAY:-false}
@@
     volumes:
       - account_data:/var/lib/open-remote
+      - ../.build/web:/srv/openremote/web:ro
     restart: unless-stopped
```

校验配置并重建服务：

```sh
cd deploy
docker compose config --quiet
docker compose up -d --build
```

打开 `https://<你的域名>/` 即可访问网页版客户端，网页端会自动连接当前服务器。

## 反向代理与升级注意

- **反向代理来源 IP**：Compose 模板中的 Caddy 会覆盖 `X-Real-IP`，`signal` 仅信任该固定内网代理地址（默认 `172.29.247.2`）。若 `172.29.247.0/28` 与本机网络冲突，可在 `.env` 设置 `OPENREMOTE_PROXY_PREFIX`（例如 `172.30.243`）。使用 Nginx 或自定义反代时，请让反代覆盖 `X-Real-IP` 并通过 `-trusted-proxy-ip` 显式指定反代地址。
- **升级顺序**：升级时请**先升级信令服务端，再升级客户端**，并同步更新 `deploy/compose.yaml` 与 `deploy/Caddyfile`（保留原项目名、数据卷与 `.env`）。
- **独立二进制部署**：不想使用 Docker 时，也可直接从 [Releases](https://github.com/pepedd864/open-remote-releases/releases/latest) 下载 `open-remote-server-linux-{amd64,arm64}.tar.gz`，参考 `deploy/linux/` 中的 systemd 模板运行，并用 `./open-remote signal --help` 与 `./open-remote relay --help` 查看完整参数。
