# 《托梦》（TuoMeng）单节点自托管与回退指南（2G Linux VPS 适用）

> 本文档为 100% 开源通用部署手册。文中所有示例 IP 均使用 RFC 5737 文档保留地址（`203.0.113.10`），域名均使用 `example.com`；实际部署时请替换为你自己的服务器地址与域名，且**严禁把真实服务器信息、`.env` 或签名私钥提交到 Git 仓库**。

---

## 1. 架构与资源预算（为什么单台 2G 广州型 VPS 就够用）

首版《托梦》面向「约 ≤100 总用户、重点保障 5～10 人开黑小队流畅语音并支持多房间」场景，采用**国内单节点架构**：

- **全部核心链路都在你自己的单台节点闭环**：建房、进房、语音通话、断网重连与客户端更新检查，均不依赖海外节点，也不依赖 GitHub 在线。
- **单机两件套 + 独立更新目录**：
  1. `livekit-server`：负责实时低延迟 UDP 语音转发（SFU），5～10 人纯语音小队常驻内存约 50～120 MB。
  2. `tuomeng-server`（Node.js 24）：负责私有邀请建房/进房、15 分钟短期凭证签发、房主管控，以及直接对外提供 `/api/v1/updates/*` 自托管版本清单和安装包下载（无需额外搭建后台或数据库），常驻内存约 40～80 MB。
  3. 反向代理（如 Caddy / Nginx）：只代理 HTTPS / WSS 信令与更新下载，**语音媒体流始终走 UDP 直连，绝不经过纯 HTTP/TCP 隧道代理**。

---

## 2. 端口与防火墙规划

请在云服务器安全组与本机防火墙（`ufw` / `nftables`）中按最小暴露面开放端口：

| 端口 / 协议 | 用途 | 是否公网开放 | 备注 |
| :--- | :--- | :--- | :--- |
| `443/tcp`（+ `80/tcp`） | HTTPS / WSS 入口（托梦 API、更新下载、LiveKit 信令反代） | 是 | 由 Caddy / Nginx 统一终结 TLS，自动申请证书 |
| `7881/tcp` | LiveKit ICE/TCP 兜底通道 | 是 | 仅在极端企业/校园网完全封禁 UDP 时兜底 |
| `7882/udp`（推荐默认） | LiveKit 单端口 UDP 复用媒体端口 | 是 | `deploy/docker/docker-compose.yml` 默认配置，2G 轻量 VPS 最省资源 |
| `50000-50100/udp`（可选） | LiveKit 收敛 UDP 媒体端口段 | 仅切换端口段模式时开放 | 若改为宿主机 `network_mode: host` 或裸机运行，可按 `livekit.yaml.example` 注释切换 |
| `127.0.0.1:8780/tcp` | `tuomeng-server` HTTP API 与更新接口 | **仅本机回环** | 通过反代暴露到 `https://voice.example.com` |
| `127.0.0.1:7880/tcp` | `livekit-server` WebSocket 信令与控制 API | **仅本机回环** | 通过反代暴露到 `wss://rtc.example.com` |

> **端口避让提醒**：如果宿主机已有其他网站或代理占用了 `80/443`，可把托梦反代挂载到已有 Caddy/Nginx 的独立子域名虚拟主机，或改用非标 HTTPS 端口（如 `8443/tcp`）；只需保持客户端填写的服务器地址带端口即可（如 `https://voice.example.com:8443`）。

---

## 3. 部署前准备（DNS + 目录 + 强随机密钥）

1. **配置两条 DNS A 记录**（直连解析，不要套纯 HTTP 代理盾）：
   - `voice.example.com` → `203.0.113.10`（托梦房间 API 与更新清单入口）
   - `rtc.example.com` → `203.0.113.10`（LiveKit WSS 信令与 UDP 语音入口）

2. **创建隔离部署目录**（宿主机推荐 `/opt/tuomeng`，更新清单与安装包独立挂载在 `/opt/tuomeng/updates`）：
   ```bash
   sudo mkdir -p /opt/tuomeng/updates/test /opt/tuomeng/updates/friends-beta /opt/tuomeng/updates/stable
   sudo chown -R "$USER":"$USER" /opt/tuomeng
   ```

3. **准备生产配置文件**（基于仓库内的 `.env.example` 与 `deploy/docker/livekit.yaml.example`，**严禁在公网开启 `TUOMENG_ALLOW_DEV_DEFAULTS=true`**）：
   ```bash
   cd /opt/tuomeng
   # 生成高强度随机密钥（每项至少 32 字符）
   openssl rand -hex 32   # 填入 SESSION_SIGNING_SECRET
   openssl rand -hex 32   # 填入 LIVEKIT_API_SECRET
   openssl rand -hex 24   # 填入 ROOM_CREATE_SECRET（可选，用于限制只有你知道口令才能建房）
   ```

4. **填写 `/opt/tuomeng/.env`（字段名与仓库 `.env.example` / `deploy/docker/docker-compose.yml` 完全一致，权限必须锁死为 `600`）**：
   ```env
   HOST=0.0.0.0
   PORT=8780
   TUOMENG_ALLOW_DEV_DEFAULTS=false

   # 必填：随机强密钥（严禁在公网使用示例值或 devkey/secret）
   LIVEKIT_API_KEY=replace_with_your_livekit_api_key
   LIVEKIT_API_SECRET=replace_with_at_least_32_char_random_livekit_secret
   SESSION_SIGNING_SECRET=replace_with_at_least_32_char_random_session_secret

   # 可选：建房口令（留空则连接该私服的好友均可建房，建议按需开启）
   ROOM_CREATE_SECRET=replace_with_optional_create_secret

   # LiveKit 内部通信地址与客户端公网 WSS 入口
   LIVEKIT_URL=http://livekit:7880
   LIVEKIT_PUBLIC_URL=wss://rtc.example.com
   LIVEKIT_PUBLIC_PORT=7880
   LIVEKIT_USE_EXTERNAL_IP=true

   # 反向代理设置（位于 Caddy / Nginx 之后务必开启 TRUST_PROXY=true）
   PUBLIC_BASE_URL=https://voice.example.com
   TRUST_PROXY=true

   # 房间容量（默认单房 20 人，不写死 10 人上限）
   MAX_MEMBERS_PER_ROOM=20

   # 独立自托管更新清单目录（宿主机目录只读挂载至容器 /data/updates）
   UPDATES_HOST_DIR=/opt/tuomeng/updates
   UPDATES_DIR=/data/updates
   ```
   锁死文件权限：
   ```bash
   chmod 600 /opt/tuomeng/.env
   ```

5. **可选：自定义 `/opt/tuomeng/livekit.yaml`**（`deploy/docker/docker-compose.yml` 已内置单端口 `7882/udp` 轻量配置；如需单独微调或切到 `50000-50100/udp` 端口段，可参考 `deploy/docker/livekit.yaml.example`）：
   ```yaml
   port: 7880
   bind_addresses:
     - "0.0.0.0"
   rtc:
     tcp_port: 7881
     udp_port: 7882
     # 如改用宿主机 network_mode: host 并使用收敛端口段，可注释 udp_port 并改为：
     # port_range_start: 50000
     # port_range_end: 50100
     use_external_ip: true
     node_ip: 203.0.113.10
   room:
     empty_timeout: 300
     departure_timeout: 60
     max_participants: 20
   keys:
     replace_with_your_livekit_api_key: replace_with_at_least_32_char_random_livekit_secret
   logging:
     level: info
     pion_level: warn
   ```
   如使用自定义配置文件，同样锁死权限：`chmod 600 /opt/tuomeng/livekit.yaml`。

---

## 4. 启动服务与配置反向代理

### 4.1 使用 Docker Compose 启动（单机轻量编排）

拉取仓库后进入部署目录（基于 `deploy/docker/docker-compose.yml` 与你的 `/opt/tuomeng/.env`），确认：
- `livekit` 默认仅映射 `7880/tcp`、`7881/tcp` 和单复用端口 `7882/udp`（若在公网由 Caddy 代理 `7880/tcp`，建议在生产覆盖配置中把 `7880` 与 `8780` 绑定为 `127.0.0.1:7880:7880` 与 `127.0.0.1:8780:8780`，避免绕过 TLS 直连）。
- `tuomeng-server` 通过 `UPDATES_HOST_DIR=/opt/tuomeng/updates` 以只读（`:ro`）挂载宿主机更新目录到容器 `/data/updates`（**服务端只需要读清单与安装包，永远不持有更新签名私钥**）。
- 两容器已在 `docker-compose.yml` 中配置内存护栏（LiveKit `mem_limit: 512m`、TuoMeng Server `mem_limit: 256m`），防止极端波动影响同机其他服务。

启动并检查健康状态：
```bash
cd /opt/tuomeng
docker compose up -d
curl -fsS http://127.0.0.1:8780/healthz
```
正常应返回 `{"ok":true,"service":"tuomeng-server",...,"livekitReady":true,"devMode":false}`。

### 4.2 Caddy 反向代理示例（自动 HTTPS + WSS）

```caddyfile
voice.example.com {
    encode zstd gzip
    reverse_proxy 127.0.0.1:8780
}

rtc.example.com {
    reverse_proxy 127.0.0.1:7880
}
```

配置完成后验证公网入口：
```bash
curl -fsS https://voice.example.com/healthz
```

---

## 5. 自托管更新清单与离线签名发布流程

> **安全红线**：
> 1. Ed25519 **签名私钥绝不上服务器、绝不进 Git 仓库**，仅保存在服主离线电脑或 GitHub Actions Release Secrets 中。
> 2. **测试渠道（`test`）与朋友正式内测渠道（`friends-beta` / `stable`）使用两套物理分离的 Ed25519 密钥对与 Android Keystore**，`publish-release.mjs` 会主动拦截跨渠道混签。

### 5.1 离线生成渠道密钥（首次执行一次）

在仓库外安全目录（或在 `.gitignore` 忽略的本地隔离目录）生成：
```bash
# 生成测试渠道密钥
node packaging/updates/keygen.mjs --channel test --out-dir ../tuomeng-private-keys

# 生成朋友正式内测渠道密钥（与 test 物理分离）
node packaging/updates/keygen.mjs --channel friends-beta --out-dir ../tuomeng-private-keys
```
将输出的 32 字节 Base64 公钥配置进客户端构建参数（或 GitHub Repository Variables）：
- 测试版：`--dart-define=TUOMENG_UPDATE_CHANNEL=test --dart-define=TUOMENG_UPDATE_PUBKEY=<test_pubkey>`
- 朋友版：`--dart-define=TUOMENG_UPDATE_CHANNEL=friends-beta --dart-define=TUOMENG_UPDATE_PUBKEY=<friends_beta_pubkey>`

### 5.2 发布新版安装包与原子切换清单

Windows 首装和升级都使用 `TuoMeng-<版本>-windows-x64-setup.exe`，只给朋友一个下载按钮。升级要沿用原来的 AppId、当前用户和安装目录。不要复制已安装目录或用户数据来制作安装包。

为好友预设登录地址时，在私有构建机上准备全新的 Flutter Windows Release 输出目录，在 `tuomeng.exe` 旁放入仅含一行 HTTPS 服务入口的 `tuomeng-endpoint.txt`。用 `packaging/windows/package-windows.ps1` 指定 `-Version`、`-SourceDir` 和空的 `-OutputDir`。核对生成的校验文件，用这同一个 EXE 做受限下载和更新签名。预设入口对安装者可见，内测码和其他凭据不得放入安装包。公开构建不能携带该文件。

方式 A（使用 GitHub Actions Draft Release 产出的已签名更新包）：
```bash
# 在本地核对 SHA256SUMS.txt 后上传解压到服务器独立更新目录
scp TuoMeng-0.1.1-friends-beta-update-bundle.tar.gz user@203.0.113.10:/tmp/
ssh user@203.0.113.10 '
  set -euo pipefail
  STAGE="/opt/tuomeng/updates/.incoming-$(date +%s)"
  mkdir -p "$STAGE"
  tar -xzf /tmp/TuoMeng-0.1.1-friends-beta-update-bundle.tar.gz -C "$STAGE"
  # 先复制二进制安装包，再备份旧清单，最后原子替换 manifest.sig 与 manifest.json
  cp -f "$STAGE"/friends-beta/*.exe "$STAGE"/friends-beta/*.apk /opt/tuomeng/updates/friends-beta/ 2>/dev/null || true
  cp -f /opt/tuomeng/updates/friends-beta/manifest.json /opt/tuomeng/updates/friends-beta/manifest.prev.json 2>/dev/null || true
  cp -f /opt/tuomeng/updates/friends-beta/manifest.sig /opt/tuomeng/updates/friends-beta/manifest.prev.sig 2>/dev/null || true
  mv -f "$STAGE"/friends-beta/manifest.sig /opt/tuomeng/updates/friends-beta/manifest.sig
  mv -f "$STAGE"/friends-beta/manifest.json /opt/tuomeng/updates/friends-beta/manifest.json
  rm -rf "$STAGE" /tmp/TuoMeng-0.1.1-friends-beta-update-bundle.tar.gz
'
```

方式 B（在服主本机调用 `publish-release.mjs` 生成再同步）：
```bash
node packaging/updates/publish-release.mjs \
  --channel friends-beta \
  --updates-dir updates-staging/prod-mirror \
  --private-key ../tuomeng-private-keys/friends-beta/update-signing-friends-beta.ed25519.key \
  --version 0.1.1 \
  --build-number 2 \
  --notes "修复断网重连与音质稳定性" \
  --windows-file updates-staging/windows/TuoMeng-0.1.1-windows-x64-setup.exe \
  --android-file updates-staging/android/TuoMeng-0.1.1-android-universal.apk
```
> 若某一端本次构建失败，省略该端参数即可保留上次可用的更新。已停用的 Windows 压缩包会从新清单中排除。

### 5.3 线上验签复检

发布完成后，直接对线上公网入口执行一次独立验签测试：
```bash
node packaging/updates/verify-manifest.mjs \
  --base-url https://voice.example.com \
  --channel friends-beta \
  --platform windows-x64 \
  --pubkey <friends_beta_pubkey_base64>
```

---

## 6. 通用客户端接入与切换服务器

公开开源版《托梦》客户端**不写死任何私人服务器地址**，同一份安装包可以连接任意自建服：

1. **方式一（推荐，一键粘贴邀请链接）**：
   - 房主建房后点击「复制邀请链接」，发给好友：
     `tuomeng://join?server=https%3A%2F%2Fvoice.example.com&code=TM-XXXX-XXXX`
   - 好友粘贴到客户端首页，客户端会自动解析并本地保存服务器地址与邀请码。
2. **方式二（手动填写）**：
   - 在客户端「服务器地址」填入 `https://voice.example.com`（本地联调可填 `http://127.0.0.1:8780` 或局域网地址 `http://192.168.1.10:8780`），输入昵称和邀请码即可进房。
3. **本机双开测试多身份隔离**：
   - Windows 端支持命令行参数 `--profile=alice` 与 `--profile=bob`，两个窗口独立保存配置与服务器地址，互不覆盖。

---

## 7. 故障回退步骤（服务端回退 & 更新清单秒级回退）

### 7.1 更新清单秒级回退（发现新版本有严重 Bug 时）

`publish-release.mjs` 与推荐上线流程在每次切换前都会保留 `manifest.prev.json` 和 `manifest.prev.sig`（且旧版安装包仍在目录中）。执行以下命令即可立即把渠道回切到上一版本：

```bash
ssh user@203.0.113.10 '
  set -euo pipefail
  CH="/opt/tuomeng/updates/friends-beta"
  test -f "$CH/manifest.prev.json" && test -f "$CH/manifest.prev.sig"
  cp -f "$CH/manifest.prev.sig" "$CH/manifest.sig.rollback"
  cp -f "$CH/manifest.prev.json" "$CH/manifest.json.rollback"
  mv -f "$CH/manifest.sig.rollback" "$CH/manifest.sig"
  mv -f "$CH/manifest.json.rollback" "$CH/manifest.json"
'
```

回退后立即用 `verify-manifest.mjs` 复验线上清单签名与旧版安装包完整性：
```bash
node packaging/updates/verify-manifest.mjs \
  --base-url https://voice.example.com \
  --channel friends-beta \
  --platform windows-x64 \
  --pubkey <friends_beta_pubkey_base64>
```
若需彻底暂停更新推送，只需把 `<channel>/manifest.json` 暂时移出目录（接口返回 `404`）；按客户端安全铁律，更新服务返回 `404`/超时绝不影响正常启动、进房和语音通话。

### 7.2 服务端镜像与配置回退

1. 在升级前为当前正常运行的镜像打固定本地回退标签（例如 `tuomeng-server:last-known-good`）并备份 `docker-compose.yml` 与 `livekit.yaml`。
2. 如新版服务端出现异常，切回上一个已验证镜像标签并重启：
   ```bash
   cd /opt/tuomeng
   # 将 compose 文件中的镜像标签改回上一个已知稳定版本后执行：
   docker compose up -d --no-deps tuomeng-server
   curl -fsS http://127.0.0.1:8780/healthz
   ```
3. 查看异常日志（注意服务端遵循隐私底线，日志中不包含聊天正文与完整凭证）：
   ```bash
   docker compose logs --tail=100 tuomeng-server
   docker compose logs --tail=100 livekit
   ```

### 8. 可选的 TURN/TLS 备用语音通道

普通网络优先用原有的语音连接。如果玩家所在的网络挡住了 UDP 和 7881 端口，LiveKit 可以提供一条加密的 443 中继线路。这个选项默认关闭。客户端通过原有的 LiveKit 会话获取短期中继凭证，无需手填地址和密码。

本例由 LiveKit 直接处理 TLS。需要另一个能独占 443/TCP 的本机 IPv4 地址，以及专用域名和匹配的受信任证书。只加一个指向原本服务器的域名无法解决端口占用。如果已有网页服务监听所有地址的 443，请先规划独立入口，勿直接覆盖网页、更新或语音信令入口。普通 HTTP 反代无法转发这条连接。

1. 保留原部署配置。将专用域名解析到独立公网入口，让它的 443/TCP 到达准备好的本机地址。为该域名签发证书。将完整证书链 `fullchain.pem` 和对应 `privkey.pem` 放进仅管理员和 LiveKit 可读的独立目录，避免挂载整个证书仓库或放入 Git。
2. 给现有部署环境添加以下三个值。下例均为文档示例，实际部署时换成自己的域名、可绑定的本机地址以及上述目录的绝对路径。

   ```dotenv
   LIVEKIT_TURN_DOMAIN=turn.example.com
   LIVEKIT_TURN_BIND_IP=192.0.2.20
   LIVEKIT_TURN_CERT_DIR=/etc/tuomeng/turn-tls
   ```

3. 在仓库根目录检查组合后的配置。需要保留原先使用的项目名、部署环境和已有的生产覆盖文件。下列命令适用于只用基础模板的部署。第二条会重建语音容器，应安排在无人通话时执行。

   ```bash
   docker compose --env-file /opt/tuomeng/.env -f deploy/docker/docker-compose.yml -f deploy/docker/docker-compose.turn.yml config --quiet
   docker compose --env-file /opt/tuomeng/.env -f deploy/docker/docker-compose.yml -f deploy/docker/docker-compose.turn.yml up -d --no-deps livekit
   ```

4. 从服务外部用下列命令确认域名、证书链和握手。证书换新后要重启或重建 LiveKit 以加载新证书。再在限制 UDP 和 7881 的测试网络中使用两个账号通话，确认实际选用的连接类型为 `relay`，并检查双向语音。如果只验证了 TLS 握手，仍无法确认媒体已通过中继。

   ```bash
   openssl s_client -brief -verify_return_error -verify_hostname turn.example.com -connect turn.example.com:443 -servername turn.example.com </dev/null
   ```

5. 回退时去掉 `-f deploy/docker/docker-compose.turn.yml`，以原部署参数重建 `livekit`。基础模板和原有的 7880、7881、7882 端口均保留。

本地回归可运行 `node scripts/test-turn-relay.mjs`。测试使用已缓存的 LiveKit 镜像和带 OpenSSL 的 Flutter 构建镜像，在禁用外部网络的临时容器里检查端口、原有配置和真实 TLS 握手。参数可指定另一份已缓存且含 `sh` 和 `openssl` 的工具镜像。测试不会发布主机端口。

详细配置见 [LiveKit 自托管说明](https://docs.livekit.io/transport/self-hosting/deployment/) 和 [本项目所用的 LiveKit 1.8.4 配置样例](https://github.com/livekit/livekit/blob/v1.8.4/config-sample.yaml)。
