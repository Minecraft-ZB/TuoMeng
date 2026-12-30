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
- 支持两种配置方式（配置后本地持久化，支持多身份 `--profile=<id>` 隔离）：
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
