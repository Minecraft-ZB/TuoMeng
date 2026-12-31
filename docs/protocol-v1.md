# 《托梦》（TuoMeng）v1 统一协议与工程契约

> 本文档为服务端、Windows/Android/iOS 客户端及更新发布体系的**唯一冻结契约**。所有模块必须严格遵循以下标识、接口路径、字段名、权限规则与错误码。

---

## 1. 应用标识与版本规则（首版即固定，不可随意变更）

| 项 | 固定值 | 说明 |
| :--- | :--- | :--- |
| 产品中文名 / 英文名 | `托梦` / `TuoMeng` | 应用显示名、窗口标题、安装包名称统一 |
| Android `applicationId` | `io.github.minecraftzb.tuomeng` | 固定不变以保障持续覆盖升级；开发测试签名与朋友正式内测签名使用不同 Keystore，绝不混用 |
| iOS Bundle ID | `io.github.minecraftzb.tuomeng` | 供 TestFlight 与原生音频会话标识使用 |
| Windows 安装器 AppId | `{B7A3F91C-4E6D-4A28-9C51-7F2E8D1B6A04}` | Inno Setup 固定 GUID，默认当前用户目录安装（普通权限、无 UAC 弹窗） |
| 版本号格式 | `<major>.<minor>.<patch>+<buildNumber>` | 如 `0.1.0+1`、`0.1.1+2`，`buildNumber` 单调严格递增 |

---

## 2. 服务端接入与邀请链接约定

- 公开通用客户端**绝不硬编码任何私人服务器地址**。
- 登录版优先使用预置的服务入口。登录后可以创建或加入持久服务器，详见第 5 节。
- 原有临时房间仍支持以下两种接入方式，配置后本地持久化，支持多身份 `--profile=<id>` 隔离。
  1. 粘贴邀请链接：`tuomeng://join?server=<urlEncodedBaseUrl>&code=<inviteCode>` 或 `https://<host>/#join?server=<urlEncodedBaseUrl>&code=<inviteCode>`
  2. 手动输入服务器地址（如 `http://127.0.0.1:8780` 或 `https://voice.example.com`）与邀请码。
- **LiveKit 地址解析规则**：
  - 服务端环境变量 `LIVEKIT_PUBLIC_URL` 为空或 `auto` 时，自动根据客户端请求 `Host` 与 `LIVEKIT_PUBLIC_PORT`（默认 `7880`）拼出 `ws://<host>:7880`（HTTPS 请求则为 `wss://<host>:7880`），确保本机回环与局域网手机测试无缝直通。
  - 若配置了显式 `LIVEKIT_PUBLIC_URL`（如 `wss://rtc.example.com`），则原样返回。

---

## 3. 房间、邀请、短期凭证与房主管控 HTTP API

基础前缀：`/api/v1`；请求/响应体均为 `application/json; charset=utf-8`。

### 3.1 健康检查
- `GET /healthz`
  - 响应 `200`：`{ "ok": true, "service": "tuomeng-server", "version": "0.1.0", "livekitReady": true, "devMode": false }`

### 3.2 创建房间（默认私有邀请，不提供公开房间列表）
- `POST /api/v1/rooms`
  - 可选请求头：`X-Create-Secret: <secret>`（服务端配置 `ROOM_CREATE_SECRET` 时必填）
  - 请求体：`{ "nickname": "张三", "clientId": "<uuid>", "roomName": "周五开黑" }`（`roomName` 可选，默认 `托梦小队`；`nickname` 1~24 字符）
  - 响应 `201`：
    ```json
    {
      "roomId": "rm_xxxxxxxxxxxx",
      "roomName": "周五开黑",
      "inviteCode": "TM-XXXX-XXXX",
      "inviteLink": "tuomeng://join?server=...&code=TM-XXXX-XXXX",
      "participantId": "p_xxxxxxxxxxxx",
      "nickname": "张三",
      "role": "host",
      "isLocked": false,
      "isHostMuted": false,
      "sessionToken": "<jwt>",
      "sessionExpiresAt": "2026-12-30T08:15:00.000Z",
      "livekitUrl": "ws://127.0.0.1:7880",
      "livekitToken": "<livekit-jwt>",
      "serverVersion": "0.1.0"
    }
    ```

### 3.3 邀请码进房
- `POST /api/v1/rooms/join`
  - 请求体：`{ "inviteCode": "TM-XXXX-XXXX", "nickname": "李四", "clientId": "<uuid>" }`
  - 校验顺序：输入合法性 → 频率限制 → 邀请码有效且未撤销 → 房间未锁定（已是房内成员重连不受锁房限制）→ 未被踢出 → 未超过房间上限。
  - 响应 `200`：同 `3.2`（非房主不返回 `inviteCode` / `inviteLink`，或仅当房主权限时返回；房主重连保留 `role: "host"`）。

### 3.4 短期凭证续期 / 断网重连
- `POST /api/v1/sessions/renew`
  - 请求头：`Authorization: Bearer <sessionToken>`
  - 校验：会话签名有效（允许宽限期内的重连凭证策略或有效期 `15 分钟`，客户端应在到期前或断网重连时调用）、房间仍存在、成员未被踢。
  - 响应 `200`：`{ "roomId", "roomName", "participantId", "role", "isLocked", "isHostMuted", "sessionToken", "sessionExpiresAt", "livekitUrl", "livekitToken" }`
  - 权限绑定：若 `isHostMuted === true`，签发的 `livekitToken` 强制 `canPublish: false`。

### 3.5 查询房间状态与离开
- `GET /api/v1/rooms/:roomId/state`（需 `Bearer <sessionToken>`）
  - 响应 `200`：`{ "roomId", "roomName", "isLocked", "inviteActive": true, "inviteCode": "<仅房主可见或null>", "members": [{ "participantId", "nickname", "role", "isHostMuted", "joinedAt" }] }`
- `POST /api/v1/rooms/:roomId/leave`（需 `Bearer <sessionToken>`）
  - 响应 `200`：`{ "ok": true }`；房主离开时若房内还有成员，自动顺延给最早加入的在线成员，房间空时自动清理。

### 3.6 房主管控接口（服务端强制校验 `role === "host"`）
- `POST /api/v1/rooms/:roomId/lock` -> `{ "locked": true }` -> `200 { "ok": true, "isLocked": true }`
- `POST /api/v1/rooms/:roomId/invite/rotate` -> `200 { "ok": true, "inviteCode": "...", "inviteLink": "..." }`（旧码立刻失效）
- `POST /api/v1/rooms/:roomId/invite/revoke` -> `200 { "ok": true, "inviteActive": false }`（禁止新邀请进房，已入房不受影响）
- `POST /api/v1/rooms/:roomId/kick` -> `{ "targetParticipantId": "p_..." }` -> `200 { "ok": true }`（写入本房拉黑名单 + 调用 LiveKit 踢出连接）
- `POST /api/v1/rooms/:roomId/mute` -> `{ "targetParticipantId": "p_...", "muted": true }` -> `200 { "ok": true, "isHostMuted": true }`（调用 LiveKit 撤销/恢复发布权限并静音当前音轨）

### 3.7 统一错误返回格式
所有非 2xx 响应均返回：
```json
{
  "error": {
    "code": "INVITE_INVALID_OR_REVOKED",
    "message": "邀请码无效或已被房主撤销",
    "retryable": false
  }
}
```
固定错误码枚举：
- `INVALID_INPUT` (400)
- `UNAUTHORIZED` (401)
- `CREATE_SECRET_REQUIRED` (403)
- `FORBIDDEN_HOST_ONLY` (403)
- `ROOM_LOCKED` (403)
- `PARTICIPANT_KICKED` (403)
- `ROOM_NOT_FOUND` (404)
- `INVITE_INVALID_OR_REVOKED` (404)
- `ROOM_FULL` (409)
- `RATE_LIMITED` (429)
- `LIVEKIT_UNAVAILABLE` (503, `retryable: true`)
- `INTERNAL_ERROR` (500, `retryable: true`)

### 3.8 房间实时数据通道（LiveKit DataChannel）
- 临时文字聊天 Topic：`tuomeng.chat`
  - Payload UTF-8 JSON：`{ "type": "chat", "id": "<uuid>", "senderId": "p_...", "senderName": "张三", "text": "...", "sentAt": 1735545600000 }`
  - 文本长度 ≤500 字符；客户端仅保留最近 100 条在内存，服务端**严禁落盘或打印正文**。
- 成员状态同步 Topic：`tuomeng.state`
  - Payload UTF-8 JSON：`{ "type": "state", "senderId": "p_...", "muted": false, "deafened": false, "inputMode": "ptt" }`

- 同频道延迟使用独立主题 `tuomeng.rtt.v1`，不触发开关麦提示音。示例为 `{"senderId":"p_example","seq":1,"rttMs":24}`。
  - 通过 LiveKit 发给当前通话的成员，使用允许丢包的数据通道，至多每两秒一次。仅发送通话成员编号、递增序号和网络往返毫秒数。有数据发送权限的闭麦成员同样可分享。
  - 接收方只接受当前其他成员发来的消息，发送方编号需与连接身份一致。消息上限 256 字节。读数为大于 0 且不超过 60000 的有限数值，`null` 表示清空。忽略旧序号和无效数据，按本地接收时间 7 秒过期。前端按通话成员编号匹配，不根据昵称推断。
  - 读数由各客户端自行报告，供通话质量参考。断线、换端、退房时清除，服务器不保存为聊天或成员记录。

---

## 4. 自托管版本清单与更新下载协议

- `GET /api/v1/updates/manifest?channel=beta&platform=windows&arch=x64`（`channel` 默认 `stable`，可填 `beta`/`test`；`platform`/`arch` 可选，传则返回匹配 `target` 字段同时保留 `platforms`）
  - 响应 `200` JSON + 响应头 `X-TuoMeng-Manifest-Signature: <base64-ed25519-sig>`（对原始响应体字节签名）
  - 结构：
    ```json
    {
      "schemaVersion": 1,
      "channel": "test",
      "generatedAt": "2026-12-30T08:00:00.000Z",
      "platforms": {
        "windows-x64": {
          "version": "0.1.1",
          "buildNumber": 2,
          "minSupportedBuild": 1,
          "mandatory": false,
          "notes": "修复连接稳定性并支持覆盖升级",
          "url": "/api/v1/updates/downloads/test/TuoMeng-0.1.1-windows-x64-setup.exe",
          "sha256": "<64位小写hex>",
          "sizeBytes": 12345678,
          "fileSignatureEd25519": "<base64>",
          "installerType": "inno-setup"
        },
        "android-universal": {
          "version": "0.1.1",
          "buildNumber": 2,
          "minSupportedBuild": 1,
          "mandatory": false,
          "notes": "修复连接稳定性并支持覆盖升级",
          "url": "/api/v1/updates/downloads/test/TuoMeng-0.1.1-android-universal.apk",
          "sha256": "<64位小写hex>",
          "sizeBytes": 23456789,
          "fileSignatureEd25519": "<base64>",
          "applicationId": "io.github.minecraftzb.tuomeng",
          "signingCertSha256": "<sha256>"
        },
        "ios": {
          "version": "0.1.1",
          "buildNumber": 2,
          "notes": "通过 TestFlight 分发",
          "distribution": "testflight",
          "testflightUrl": ""
        }
      }
    }
    ```
- `GET /api/v1/updates/downloads/:channel/:filename`：严格校验文件名仅允许 `[A-Za-z0-9._-]`，流式返回安装包。
- 客户端升级安全铁律：
  1. 验签使用内置（或可配置测试公钥覆盖）Ed25519 公钥，同时校验文件 SHA-256 与文件签名；任一不匹配立刻删除临时文件并拒绝安装。
  2. 更新检查失败、超时、取消或更新服务不可用，绝不阻碍启动、进房和通话。
  3. 正在语音通话中禁止自动重启安装，必须等待用户离房或明确点“立即更新”。

---

## 5. 登录与持久服务器（v1 增量）

### 5.1 朋友如何使用

**服务入口**是客户端连接的托梦后端。**服务器**是朋友在同一入口内创建的小队空间，协议中叫 `space`。点击「创建服务器」只会建立一个私有空间，不会开通新的云主机。

1. 有效登录保存在本机时，点本地头像继续。首次登录或登录失效时，按此入口提供的方式登录。昵称可以修改，重名也不会合并账号。
2. 在大厅创建服务器，或输入服主分享的 `TS-XXXX-XXXX` 加入。双方需要使用同一服务入口。单独一个邀请码不包含入口地址。
3. 点进语音后才开始本次通话。离开语音后，服务器仍保留在个人列表中。`TM-XXXX-XXXX` 和旧邀请链接继续走第 3 节的临时房间流程，不增加持久服务器成员关系。

| 场景 | 入口和登录状态 |
| :--- | :--- |
| 官方内测发行包 | 从 0.2.5 起，公开发行、内测下载和应用内更新分发同一平台同一个文件。构建时注入 `TUOMENG_DEFAULT_SERVER`，朋友无需手填地址，应用不含内测码。 |
| 无预设入口的自建版本 | 通过完整邀请或接入设置选定服务。跨设备测试需要双方都能访问的服务入口和 LiveKit 地址。 |
| 切换本地身份或入口 | 账号令牌保存到设备的安全存储，按 `--profile=<id>` 和服务入口共同隔离。切换入口时不得把原入口的账号令牌发送给新入口，点头像继续时仍需由对应服务端验证。邀请链接指向其他入口时，当前大厅拒绝加入。 |

### 5.2 选择登录方式

本节接口沿用 `/api/v1` 前缀。下表路径均相对于该前缀。除浏览器回调及附件的原始字节传输外，请求体和响应使用 JSON，错误沿用 3.7 节。

`GET /auth/options` 无需登录，返回 `200`。客户端只展示当前后端实际支持的入口。

可选字段 `inviteBaseUrl` 来自服务端配置的 `PUBLIC_BASE_URL`。桌面端本机连接时可用这个地址生成手机能打开的邀请。已登录的客户端只接受当前服务或其声明的分享地址，登录凭据始终发往原服务。

| 字段 | 含义 |
| :--- | :--- |
| `service` | 固定为 `tuomeng-server` |
| `providers` | 已配置的第三方登录方式列表，可包含 `qq`、`wechat` |
| `local` | 只有开发模式且未启用任何第三方登录时才为 `true` |
| `createSecretRequired` | 是否需要额外的创建口令，适用于创建服务器和创建临时房间 |

生产环境未启用任何第三方登录时，新用户不能通过本地试用进入大厅。开发环境可用 `POST /auth/local` 提交 `nickname`，成功返回 `201` 和登录结果。每次本地试用都会创建独立身份，退出后再次填写相同昵称也无法恢复先前的成员关系。

### 5.3 从授权到登录

| 步骤 | 协议和返回结果 |
| :--- | :--- |
| 1. 客户端发起 | `POST /auth/start` 提交 `provider`，值为 `qq` 或 `wechat`。成功返回 `200` 和 `authorizationUrl`、`pollToken`。应用只把授权网址交给系统浏览器，自己保留轮询凭据。 |
| 2. 浏览器授权 | QQ 使用网站登录，微信使用开放平台网站扫码登录。授权后平台回到 `GET /auth/callback/qq` 或 `GET /auth/callback/wechat`。服务端校验平台及一次性 `state`，用 `code` 换取用户在当前应用的身份标识 OpenID。浏览器看到结果页，成功为 `200`，授权未完成通常为 `400`，不向网页传递托梦登录令牌。 |
| 3. 客户端取结果 | `POST /auth/poll` 提交 `pollToken`。等待时返回 `202` 和 `{"pending":true}`，客户端间隔 2 秒再查。成功返回 `200` 和登录结果，领取一次即失效。用户拒绝授权、登录失败或请求过期时，应用收到 `401` 后需重新发起。若浏览器只是被关闭且没有回调，请求会等到过期。 |
| 4. 保存身份 | 登录结果为 `{ user: { id, nickname }, token }`。账号令牌 `token` 有效期 30 天。后续账号和服务器操作使用 `Authorization: Bearer <token>`。 |

每次授权从发起到领取结果最多 5 分钟，待处理请求保存在服务端内存中，重启后需要重新发起。第三方登录只取 OpenID，不另取平台昵称或头像。首次登录会分配可修改的昵称，同一平台同一应用再次登录时保留之前选定的昵称。QQ 和微信各自对应独立账号。

- `POST /auth/profile` 提交 `nickname`，去除首尾空白后须为 1～24 个字符且不含控制字符。成功返回 `200` 和 `{ user }`。
- 0.3.2 起，`GET /auth/avatar` 读取本人头像，`GET /spaces/:id/avatar` 读取服务器头像，`GET /spaces/:id/members/:userId/avatar` 读取同服现有成员的头像。使用与大厅相同的账号凭据。读取服务器和同服成员头像时检查成员资格及拉黑状态。资料中的 `avatarVersion` 可省略，读取时可带 `?v=版本`，版本已变化或图片不存在时返回 404。响应为 `image/webp`，设置 `Cache-Control: private, no-store`。
- 仅本人或房主分别向 `POST /auth/avatar` 或 `POST /spaces/:id/avatar` 上传原图字节。向对应路径追加 `/clear` 并 POST 空对象即可移除。成功返回 `{ avatarVersion }`，移除时版本为 null。输入上限 10 MiB，静态照片和动画还须满足图像尺寸检查，动图最多 180 帧。输出在 256 × 256 内保持原比例，上限 2 MiB，保留 GIF 和动态 WebP 的帧间隔。处理期间重复提交可能返回 429。
- `POST /auth/logout` 返回 `200` 和 `{"ok":true}`，撤销当前设备登记和对应账号令牌。其他设备保持登录。退出账号与退出服务器是两个独立操作。

当 `GET /auth/options` 返回 `local: true` 和 `deviceLogin: true` 时，昵称与内测码用于建立新身份。账号身份以服务端的用户 ID 为准，昵称允许重复。以下操作供本地账号使用。

| 接口 | 输入和结果 |
| --- | --- |
| `POST /auth/device` | 用有效账号令牌登记本机，返回 `deviceKey`。客户端将其放在本机安全存储。 |
| `POST /auth/renew` | 携带本机的 `deviceKey` 作为 Bearer，换取相同身份的新账号令牌。原设备会话被替换。 |
| `POST /auth/recovery` | 用有效账号令牌生成新的 `recoveryCode`，替换旧码。已登录设备不受影响。 |
| `POST /auth/recover` | 请求体仅提交 `recoveryCode`。返回原账号和新的独立会话。恢复码在重新生成之前有效，禁止当作小队邀请码分发。 |

### 5.4 持久服务器与临时语音

以下操作均需账号令牌。服务器对象包含 `id`、`name`、`role`、`memberCount`。角色为房主 `owner`、管理员 `admin` 或普通成员 `member`。只有房主会收到兼容字段 `inviteCode`。有邀请权限的成员收到 `joinId`，即可复制分享的 TS 码。`memberCount` 包含当前未通话的成员，排除被拉黑的账号。

| 接口 | 输入和结果 |
| :--- | :--- |
| `GET /spaces` | `200` 返回 `{ user, spaces }`，只列出本人已加入的服务器。 |
| `POST /spaces/:id/settings` | 房主可单独提交 `name` 修改服务器名称，限制同创建时。省略密码、邀请门槛或身份列表会保留原值。返回最新详情。 |
| `POST /spaces` | 提交 `name`，去除首尾空白后为 1～40 个字符且不含控制字符。要求创建口令时附加 `X-Create-Secret` 请求头。`201` 返回服务器对象，创建者自动成为服主。 |
| `POST /spaces/join` | 提交 `inviteCode`，接受首尾空白和小写字母。`200` 返回服务器对象。重复加入不增加成员数。 |
| `POST /spaces/:id/rotate` | 仅服主可用。`200` 返回含新邀请码的服务器对象。旧码立即失效，已加入成员不受影响。 |
| `POST /spaces/:id/voice` | 仅当前成员可用。`200` 返回 3.2 节的语音入房结果，省略临时邀请码和邀请链接。昵称和成员身份取自当前账号。 |
| `POST /spaces/:id/leave` | 普通成员退出服务器并退出其中的语音，返回 `200` 和 `{"ok":true}`。服主暂不能退出自己创建的服务器。 |

房主始终为小队创建者，离开语音不转移身份。语音请求体可指定 `channelId`，省略时进入 `default` 大厅。一个账号在同一小队仅保留一个当前语音频道。语音续期和离开语音使用 `sessionToken`，连接 LiveKit 使用 `livekitToken`。这两种短期凭据和账号令牌不可互换。服务器内的语音不支持通过临时房间接口生成 `TM-` 邀请码。

从 0.2.7 起，下表路径相对于 `/api/v1/spaces/:id`。每次访问都校验小队成员资格。后加入的成员通过对应频道的权限和密码校验后可查看此前的历史。离开或拉黑后无法再读取消息和文件，本地已经保存的副本不会被追回。

| 接口 | 输入和结果 |
| --- | --- |
| `GET /api/v1/spaces/:id`（完整路径） | 小队详情，含当前身份、子频道和成员权限。 |
| `POST /channels` | 房主、管理员可用 `create`、`rename`、`delete` 管理频道。默认大厅不可删。有人通话或待转入时不可删。已有历史时仅房主可传 `confirmHistory: true` 连同历史与附件删除。 |
| `POST /members` | 以 `userId` 和 `action` 控制成员。`admin` 仅房主可操作。管理员仅能对普通成员执行 `voiceMute`、`textMute`、`block` 或 `move`。移动时传 `channelId`，其余传布尔值 `enabled`。 |
| `GET /channels/:channelId/messages` | 每页默认 50 条，上限 100 条，按时间从早到晚返回。用 `before` 读旧消息或 `after` 拉增量，不可并用。返回 `messages`、`hasMore`、`textMuted`。 |
| `POST /channels/:channelId/messages` | 提交非空白 `text`，原样保留前后空格和换行。JSON 请求体最多 512 KiB，超长消息走分块传输。文字禁言同时禁止发消息和上传附件。 |
| `POST /channels/:channelId/files` | 文件名经百分号编码写入 `X-File-Name`，请求体为原始字节。兼容旧版的非空文件，成功返回含附件的消息。 |
| `POST /channels/:channelId/transfers` | 0.3.8 起传输长文和文件，每块都要登录并有发言权限。全部传完才创建一条消息。 |
| `GET /channels/:channelId/files/:fileId` | 登录后按频道权限获取原文件。没有公开下载地址。 |

分块使用二进制请求体，`X-Upload-Size` 是总字节数，`X-Upload-Offset` 是本块的起始字节位置。首块从 0 开始，携带文件名 `X-File-Name` 或长消息标志 `X-Chat-Text: 1`。每块 512 KiB，UTF-8 消息遇到跨块字符可提前 1～3 字节断开，末块按实际余量发送。202 返回 `uploadId` 和 `received`，后续请求带上 `X-Upload-Id` 并从服务端确认的位置继续。201 返回唯一一条消息。分块长消息的 `text` 提供开头，`attachment.mimeType` 为 `text/plain; charset=utf-8`，用附件接口取回完整正文。旧版可按附件读取。历史页还按正文总字节数分页，跟随 `hasMore` 继续获取。

未完成的传输仅归原账号、原小队和原频道，空闲 30 分钟后定期清理。上传时保留磁盘余量，服务繁忙时可按 429 返回的 `Retry-After` 重试。下载与发言权限独立检查。附件和长消息分块随原消息删除。

0.3.0 增加以下约定。已有服务器保留原邀请范围、频道和历史，另建一个独立文字频道。按账号去重的累计成员数只从已有成员、权限和聊天记录补录。已离开的名单仅对管理层返回。

| 请求或对象 | 约定 |
| --- | --- |
| 创建或加入服务器 | 可带 `password`。加入密码与部署端配置的创建口令无关。已在服务器的成员无须再次提供加入密码。 |
| 服务器和详情 | `locked`、`inviteRole`、`totalMembers`。详情含自定义身份 `roles`、`members[].roles` 和已退出名单 `formerMembers`。 |
| `POST /settings` | 仅房主。可选 `inviteRole`、`roles` 和 `password`。收紧邀请范围会更换 TS 码。密码省略表示不改，空字符串表示移除，频道同理。 |
| `POST /channels` | 创建时指定 `kind` 为 `text` 或 `voice`，默认语音。创建和 `settings` 操作支持 `password`、`access`、`roles`、`writeAccess` 和 `writeRoles`。访问和发言权限可选 member、admin、owner、roles。roles 按名单任一匹配。用 `action: unlock`、`channelId` 和 `password` 解锁。 |
| 频道状态 | `locked` 表示设有密码，`unlocked` 表示通过密码条件。`allowed`、`canWrite` 分别为身份访问、发言资格，实际使用还受禁言、拉黑等限制。文字频道不能进语音。 |
| `POST /members` | 房主用 `action: roles`、`userId`、`roles` 变更成员身份。 |
| `POST /voice` | 同服最新获准的语音请求接替前一端。旧通话访问状态、续期或离开时收到 HTTP 409 和 `VOICE_REPLACED`，停止旧通话并保留账号。处理服务器安排的调动时附加 `moved: true` 与 `expectedParticipantId`，旧通话先断开本地媒体，服务端核对原通话及待转入的频道后执行转移。 |
| `POST /delete` | 仅房主在无人通话时提交完全匹配服务器名称的 `confirmName`，删除此服务器及其所有从属数据。 |

常驻小队的历史和附件与账号共用 SQLite 数据库。部署前用 SQLite 备份接口制作副本并试迁移，运行期间需监控磁盘和备份容量。语音不录音，旧临时聊天无法补录。

仅离开通话时使用 `POST /rooms/:roomId/leave`。房间清空后，下次进入会开始一场新通话。邀请码无效或已更换返回 `INVITE_INVALID_OR_REVOKED`，无成员关系或服务器不存在返回 `ROOM_NOT_FOUND`，非服主换码返回 `FORBIDDEN_HOST_ONLY`。

### 5.5 部署配置与验证边界

从 0.2.1 起，服主可以在服务端单独注入 `TUOMENG_BETA_PASSCODE` 开启好友内测，请使用至少 12 个无空白字符的随机值，不使用时完全省略。未启用平台登录时，`GET /auth/options` 增加 `beta: true` 并标明 `local: true`。此时 `POST /auth/local` 的请求体必须同时包含 `nickname` 和 `betaCode`，错误的内测码返回 401，频繁尝试返回 429。服务器保持生产配置，禁止旧版匿名创建和加入临时房间。内测码只控制注册准入，不是恢复账号的密码。请将其与安装包分开发放，勿写入打包参数、客户端配置或公开仓库。已开通的第三方登录优先。

正式内测构建通过仓库变量 `TUOMENG_DEFAULT_SERVER` 注入获准公开的 HTTPS 服务入口。公开仓库不保存真实私有配置，安装包不含内测码、恢复码或服务端密钥。

| 配置 | 约定 |
| :--- | :--- |
| `PUBLIC_BASE_URL` | 启用任一平台时，必须显式配置外部可访问的 HTTPS 域名入口，不带用户信息、查询参数或片段。平台登记地址与实际回调地址须匹配。若入口含路径前缀，反向代理须将其正确转发至后端的 `/api/v1` 路由。 |
| `QQ_APP_ID`、`QQ_APP_SECRET` | 使用获批的 QQ 互联网站应用，回调为 `<PUBLIC_BASE_URL>/api/v1/auth/callback/qq`。 |
| `WECHAT_APP_ID`、`WECHAT_APP_SECRET` | 使用获批的微信开放平台网站应用，回调为 `<PUBLIC_BASE_URL>/api/v1/auth/callback/wechat`。 |
| `TUOMENG_IDENTITY_DB` | SQLite 数据库文件。直接启动时默认位于工作目录下的 `data/identity.sqlite`。Docker 开发版和部署版分别使用 `local-accounts` 与 `accounts` 数据卷，升级时保留并备份对应卷。 |
| `ROOM_CREATE_SECRET` | 可选。启用后，创建服务器和临时房间都需提供创建口令。加入已有服务器需要有效邀请码、账号登录状态，以及该服务器配置的加入密码（若有）。 |

每个平台的两个配置项都留空即可关闭该平台，只填一项会阻止启动。配置由服务端注入，客户端不接触平台密钥。数据库保存账号、昵称、平台身份摘要、登录令牌摘要及有效期、服务器、邀请码和成员关系。数据库和备份需要限制访问。服务与反向代理日志须排除授权回调参数、令牌、邀请信息和第三方请求地址。

QQ 网站登录使用系统浏览器，换取授权结果时请求 JSON 并通过 `need_openid` 同步获取 OpenID。QQ 互联明确不支持在应用内嵌网页中使用该登录方式。[QQ 互联授权码文档](https://wiki.connect.qq.com/使用authorization_code获取access_token/)。

微信采用 `snsapi_login` 网站扫码流程。此次未能读取[微信开放平台网站登录原文](https://developers.weixin.qq.com/doc/oplatform/Website_App/WeChat_Login/Wechat_Login.html)，授权端点、换取凭据的端点、应用参数名和授权范围已按[腾讯云 CloudBase 官方示例 4](https://cloud.tencent.com/document/api/876/129350)核对。网站扫码流程不保证能在同一台手机上直接唤起微信并完成登录。

协议测试使用离线模拟响应。真实登录仍需用各自获批的应用，在登记域名上验证授权、取消、返回客户端、再次登录及跨设备成员关系。验证阶段不得将真实回调链接或第三方响应贴入公开记录。
