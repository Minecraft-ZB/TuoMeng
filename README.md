# 托梦（TuoMeng）

面向朋友私下游戏开黑的开源、轻量、可一键自托管多端语音聊天软件，支持 **Windows、Android、iOS** 三端共用同一套房间与实时语音服务。

## 首版核心能力

- **三端并行**：Windows / Android / iPhone 同房低延迟语音通话（基于 Flutter + LiveKit）。
- **私有邀请制**：建房生成一次性可撤销邀请码，不公开房间列表；服务端签发短期凭证，不录音、不留存聊天正文。
- **开黑体验**：按键说话（PTT）/ 自由麦（VAD）、单人音量调节、降噪/回声消除/自动增益、延迟与丢包显示、房间临时文字聊天、房主锁房/踢人/服务端禁麦、手机锁屏与切游戏后台持续通话。
- **自托管更新服务**：内置轻量版本清单与下载入口，支持 Ed25519 签名与 SHA-256 校验，按平台和渠道独立发布，不依赖外部云服务即可为好友推送升级。

## 目录结构

- `apps/server/` — 房间、邀请、短期凭证、房主管控与自托管更新清单服务（Node.js 24 TypeScript）
- `apps/client/` — Windows / Android / iOS 三端共用客户端（Flutter + LiveKit Flutter SDK）
- `deploy/docker/` — 通用单节点自托管 Docker Compose 模板（含 LiveKit Server 与托梦服务）
- `packaging/` — Windows 安装包脚本、更新清单签名与两版本升级验证工具
- `docs/` — 协议契约（`protocol-v1.md`）、单机部署说明与各平台验证说明
- `scripts/` — 本地启停、开源卫生扫描与本地发布演练脚本

## 快速开始（本地联调）

1. 复制 `.env.example` 为 `.env`（仅用于本机/局域网开发，严禁把开发默认密钥用于公网）。
2. 启动本地单节点服务（LiveKit + 托梦服务端）：
   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts/dev-stack.ps1 start
   ```
3. 运行服务端自动化自测：
   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts/dev-stack.ps1 selftest
   ```
4. 安装或运行《托梦》客户端（Windows / Android / iOS），填写服务器地址（本机或局域网 IP）与昵称，一方建房复制邀请码，另一方粘贴邀请码即可同房通话。

## 开源协议

自有代码采用 [Apache-2.0](./LICENSE) 协议，第三方组件保留原始许可（见 [THIRD_PARTY_NOTICES.md](./THIRD_PARTY_NOTICES.md)）。
