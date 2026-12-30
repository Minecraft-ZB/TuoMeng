# 托梦（TuoMeng）

托梦是给朋友一起打游戏用的开源语音软件。Windows、Android 和 iOS 客户端共用一套可自托管的语音服务。

## 0.2.0 开发分支 · 首次使用

1. **打开应用。** 朋友专用包可预设连接地址，直接进入登录页。公开包不含私人地址，第一次连接好友的服务时点「使用好友邀请」，粘贴完整邀请链接并确认。下次会记住这个入口。
2. **登录。** 按页面提示使用 QQ 登录或微信扫码。回到托梦后可以修改昵称。已保存登录状态时，点头像旁的「以…的身份进入」继续。
3. **和朋友会合。** 点「创建服务器」给小队起名，再从菜单复制邀请链接发给朋友。朋友登录后点「加入服务器」，使用链接或 `TS-` 邀请码。双方点「加入语音」并允许访问麦克风。离开语音后，小队仍在列表里。旧 `TM-` 邀请码仍可加入临时房间。

开发分支可用本地试用身份测试上述流程。QQ 和微信需要服主配置已获批的网站应用及公网 HTTPS 回调，详见[登录配置与接入说明](./docs/protocol-v1.md#55-部署配置与验证边界)。真实平台授权、两台设备互听和手机锁屏通话仍待验证。iPhone 真机安装还需要 Apple 签名。

## 首版核心能力

- **三端并行**：Windows / Android / iPhone 同房低延迟语音通话（基于 Flutter + LiveKit）。
- **私有邀请制**。服主可更换服务器邀请码，临时房主可撤销房间邀请。没有公开房间列表，服务端签发短期语音凭证，不录音、不留存聊天正文。
- **开黑体验**。支持按键说话（PTT）、自由麦（VAD）、单人音量调节、降噪、回声消除、自动增益、延迟与丢包显示、房间临时文字聊天、房主锁房、踢人和禁麦。
- **自托管更新服务**：内置轻量版本清单与下载入口，支持 Ed25519 签名与 SHA-256 校验，按平台和渠道独立发布，不依赖外部云服务即可为好友推送升级。

## 目录结构

- `apps/server/` — 房间、邀请、短期凭证、房主管控与自托管更新清单服务（Node.js 24 TypeScript）
- `apps/client/` — Windows / Android / iOS 三端共用客户端（Flutter + LiveKit Flutter SDK）
- `deploy/docker/` — 通用单节点自托管 Docker Compose 模板（含 LiveKit Server 与托梦服务）
- `packaging/` — Windows 安装包脚本、更新清单签名与两版本升级验证工具
- `docs/` — 协议契约（`protocol-v1.md`）、单机部署说明与各平台验证说明
- `scripts/` — 本地启停、开源卫生扫描与本地发布演练脚本

## 快速开始（本地联调）

1. 启动 Docker Desktop，准备 Node.js 24，在项目根目录打开 PowerShell。开发服务仅供本机或可信局域网测试，禁止公开到互联网。
2. 启动本地单节点服务（LiveKit + 托梦服务端）。如需同一局域网的手机参与，启动前将 `LIVEKIT_DEV_NODE_IP` 环境变量设为电脑的局域网地址。
   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts/dev-stack.ps1 start
   ```
3. 运行服务端自动化自测。
   ```powershell
   powershell -ExecutionPolicy Bypass -File scripts/dev-stack.ps1 selftest
   ```
4. 没有预设或保存地址时，Windows 客户端会连接本机开发服务。填昵称，点「进入托梦」即可试用。手机联调时，请让两端都使用手机能访问的电脑局域网入口。本机回环地址生成的邀请链接无法在另一台设备上使用。

## 开源协议

自有代码采用 [Apache-2.0](./LICENSE) 协议，第三方组件保留原始许可（见 [THIRD_PARTY_NOTICES.md](./THIRD_PARTY_NOTICES.md)）。
