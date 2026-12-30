# NEXT.md — 《托梦》（TuoMeng）进度账本

> 最后更新：2026-12-30
> 由 Codex 从 `c498cd2` 接手，在 `codex/dreamlink-lobby` 开发。广州节点已开放凭内测码登录。Windows 只维护一个安装程序，保留原图标和原安装位置。下方早期版本的交付记录仅用于追溯。

## 0.2.4+7 Windows 与 0.2.3+6 Android

- [当前公开版](https://github.com/Minecraft-ZB/TuoMeng/releases/tag/0.2.4) 提供通用安装包和文件摘要。[Windows 构建](https://github.com/Minecraft-ZB/TuoMeng/actions/runs/52735749087) 对应 `9274eff`，六项任务通过。安卓继续使用 [0.2.3 构建](https://github.com/Minecraft-ZB/TuoMeng/actions/runs/52733762763) 的 `8fc6018`。广州内测另有预设服务入口的首次安装包。公开包不包含私人地址和内测码。
- 0.2.3 更新了登录、小队、语音、桌面窗口与移动端布局。进入和离开频道有不同短音，设置里可以关闭。启动默认检查更新，Windows 空闲自动安装由用户开启，通话中延缓安装。安卓仍需系统确认。
- 0.2.4 只向 Windows 推送。由原生窗口按目标屏幕计算一次缩放和居中，避免把主屏缩放比例套到另一块屏幕的坐标上。增加负坐标、混合缩放、小屏和缺省缩放测试，纳入持续集成。
- 广州已启用签名更新。客户端静态分析通过，66 项客户端测试、22 项更新测试通过。用 0.2.3 客户端代码访问真实更新服务，手动及自动路径均下载并验签成功，拦截到安装器调用为止。Windows 0.2.4 与安卓 0.2.3 不重复提醒，安卓更新记录未改变。发布前后均核对签名及安装文件。
- Windows 实机 0.2.2 升至 0.2.3 后自动打开，随后已观察到 0.2.4 在原目录运行。一个安装登记、一个运行实例，原快捷方式有效。隔离环境分别安装通用包和内测包，两者与实机的 27 个程序文件都与构建清单一致。未观察第二次更新的点击过程和最终多屏位置，未完成双端真人互听或安卓真机安装。iOS 通过无签名构建，未分发。

## 0.2.1+4 与 0.2.2+5

- 0.2.1 的广州节点使用生产配置，内测码仅用于首次准入，旧版匿名建房和加入已停用。账号与小队保存在持久数据卷中。真实公网两端双向合成音、Windows 便携包和安卓包的受限下载及摘要校验通过。本次没有面向所有用户发布自动更新。真人互听、设备后台续航和第三方账户仍待测试。
- Windows 进入语音或手动加载设备后才开始枚举设备。设置页可打开 Windows 通信音量选项，不自动改动系统偏好。
- Windows 0.2.2 沿用原 AppId 和当前用户安装目录。首装、手动覆盖和应用内升级使用同一个 EXE。旧版需要先从托盘退出，通话中不覆盖。以后不再生成或分发 Windows 便携包，也不在用户目录为每个版本创建启动入口。编译失败时停止，打包和更新清单均拦截旧压缩包。
- 已在 Windows 实机从 0.2.0 覆盖到 0.2.2，核对安装文件、原图标、同一用户仅一个运行实例和预填昵称。广州下载页已切换到这份预设入口的 EXE，保留安卓 0.2.1。两端均已验证空码拒绝和有效内测码下载后文件一致。应用内自动推送仍未开放。
- 回归运行 `packaging/windows/test-single-instance.ps1 -Executable <已安装的程序路径>`。验证同一配置复用、不同测试配置隔离。更新前检查正在运行的程序及通话状态，更新后核对安装登记、启动入口和登录页。

## 0.2.0+3 接手与验收记录

**可试用版本为 `0.2.0+3`。** [代码 `0665fb4` 的构建记录](https://github.com/Minecraft-ZB/TuoMeng/actions/runs/52720644279) 六项全部通过。已下载并核对 Windows 安装包和便携包、Android 通用 APK、iOS 未签名版和模拟器版的文件摘要。Windows 双实例启动及本机登录入口检查已通过。安卓签名检查已在 GitHub 实跑通过，通用包与本地局域网包都和 0.1.1 测试签名一致。两份 iOS 压缩包内均有应用程序和配置清单，不能直接装到 iPhone。

- 继续使用原仓库和应用标识。中文名《托梦》，DreamLink 暂作英文副标题。正式上线仍只计划广州单节点，本轮没有部署到公网或推送好友更新。
- 打包时可指定默认服务。Windows 在本机直接试，局域网专用包仅在本地保留。公开通用包也可由可信好友的完整邀请引导连接。普通使用先登录，再创建或加入服务器，点进语音才申请麦克风。
- 每个服务器暂有一间语音房。退出通话后仍保留服务器。支持 TS 邀请、换码、改昵称、下次点头像继续，保留 TM 临时邀请码。创建者暂不能转让或退出自己的服务器。
- QQ、微信各自使用官网授权，先接任意一家即可，配置和回调见 [协议](docs/protocol-v1.md)。没有配置平台的本地开发环境可用试用昵称，退出账号或过期后同名无法找回。正式环境不会退回昵称试用。
- 本地服务端 25 项、Flutter 共用客户端 50 项、更新与打包 17 项通过，静态检查通过。另用两个临时账号连本机真实 LiveKit 完成 8 项检查，包括同房、离开、重启恢复和再次同房。平台授权使用模拟响应。用户已确认尚未开通第三方应用，本地仅开放昵称试用。
- 本机运行两个隔离的 Windows 便携版进程，均正常响应并自动获取登录选项。另用两个独立的 Node 测试端经本项目登录和入房，经过真实 LiveKit 互传不同频率的 3 秒合成音，分别识别出 3.00 秒和 2.98 秒。该项没有使用手机或麦克风，不代表延迟、音质或真人听感。
- 本地 Android 局域网 APK 已验证应用标识、版本号和与 0.1.1 一致的签名证书。390 × 844 界面使用模拟数据渲染，未在手机安装。GitHub 上一版及本轮首次构建均在 Android 测试签名导入时失败，第二次通过文件导入但报密码不匹配。现对每个配置项统一处理 Windows 文件头标记与换行，并在编译前核对证书。用临时测试签名复现传输格式后通过。iOS 已增加本应用的钥匙串配置，不共享其他应用信息。
- 下一步用 Windows 与安卓在同一局域网真人互听。正式登录还需已获批的网站应用、服务端保管的凭据及可访问的 HTTPS 回调。微信为浏览器扫码，手机上直接唤起微信和真实账号登录均未验证。试用账号不会自动转成平台账号。iPhone 仍需签名及真机。

## 1. 产品与工程冻结基线

- **产品名**：《托梦》（TuoMeng）
- **公开仓库**：`https://github.com/Minecraft-ZB/TuoMeng`（Apache-2.0）
- **固定应用标识**（首版即锁定，保障长期持续覆盖升级）：
  - Android `applicationId`：`io.github.minecraftzb.tuomeng`
  - iOS Bundle ID：`io.github.minecraftzb.tuomeng`
  - Windows 安装器 AppId：`{B7A3F91C-4E6D-4A28-9C51-7F2E8D1B6A04}`（默认 `{localappdata}\TuoMeng` 当前用户目录普通权限安装）
- **技术栈**：Flutter `3.44.0`（Windows / Android / iOS 三端共用）+ `livekit_client 2.16.0` + 单节点自托管 `livekit-server v1.8.4` + Node.js 24 TypeScript 房间/邀请/短期凭证/更新清单服务。
- **版本与容量口径**：SemVer + 单调构建号（已验证 `0.1.0+1` → `0.1.1+2`）；面向朋友私下开黑（预计总用户 ≤100 人，重点优化 5～10 人小队并支持多房间；总用户数、同时在线人数、单房说话人数分开统计，单房默认可配置上限 `20`）。

## 2. 已完成里程碑

- [x] **仓库初始化与契约冻结**：完成 `AGENTS.md`、`.gitignore`、`LICENSE`（Apache-2.0）、`THIRD_PARTY_NOTICES.md`、`README.md` 与 `docs/protocol-v1.md`；建立 `Minecraft-ZB/TuoMeng` 公开仓库并接入 Shift Left 开源卫生扫描（`scripts/hygiene-check.mjs`，零外部依赖，全仓及产物扫描 0 泄漏）。
- [x] **轨道 A（语音、房间与自托管更新服务）**：交付 `apps/server/`、`deploy/docker/`、`.env.example` 与 `scripts/dev-stack.ps1`。实测 `npm test` 6/6 全通过；本机真实 Docker `livekit-server:v1.8.4`（~45 MiB）+ `tuomeng-server`（~25 MiB）跑通 9/9 真实 LiveKit 端到端联调（双身份入房、硬禁麦、锁房、换码、踢人、清理），总内存约 70 MiB。
- [x] **轨道 B（三端共用 Flutter 客户端 + Windows）**：交付 `apps/client/` 核心业务、LiveKit 音频（AEC/NS/AGC 独立开关、说话绿圈、单人 0%~100% 音量、网络 RTT/丢包标注、100 条内存临时聊天、房主管控）、`VoiceAudioPolicy` 手动静音最高优先级保护、RFC 1918 + loopback 传输安全门禁（公网强制 HTTPS/WSS）、Windows 后台全局按键说话（支持键盘与鼠标侧键、不吞键、普通权限）、系统托盘、设备热插拔、`--profile=<name>` 双开隔离及 Ed25519 自托管更新客户端。`flutter analyze` 零问题，`flutter test` 47/47 全通过。
- [x] **轨道 C（Android 原生端）**：交付 `TuoMengVoiceService`（`microphone` 前台服务 + 锁屏/切游戏保活通知 + WakeLock/WifiLock）、`TuoMengAudioController`（通信模式、音频焦点/来电中断恢复、蓝牙/听筒/扬声器切换）、`TuoMengApkInstaller`（`FileProvider` 拉起系统确认覆盖安装）、`tuomeng://join` Deep Link、环境变量隔离的测试/正式签名配置，以及 AGP 9 `compileSdkMinor = 0` 修复。11/11 Android 原生桥接单测全通过；本地隔离测试密钥成功编出同签名递增 APK（`0.1.0+1` 与 `0.1.1+2`，`apksigner` 与 `aapt2` 全验通过）。
- [x] **轨道 D（iOS 原生端）**：交付 `TuoMengAudioPlugin.swift`（`AVAudioSession` `.playAndRecord` + `.voiceChat` + 蓝牙/混音后台保活、来电与路由中断恢复）、`Info.plist`（`UIBackgroundModes: audio`、本地网络与麦克风说明、`tuomeng://` Scheme）、`project.pbxproj`（iOS 13.0 / SwiftPM）、`ios_platform.dart`（TestFlight 合规引导，禁止自下载替换二进制）与 `docs/ios-build-status.md` 四档缺口文档。12/12 iOS 桥接单测全通过；免费 GitHub Actions `macos-latest` 已通过 `--release --no-codesign` 与 `--simulator --debug` 实编验证。
- [x] **轨道 E（更新、打包与三端 CI/CD）**：交付 `packaging/updates/`（Ed25519 密钥隔离、原子清单发布与单端失败保留旧端、独立验签器、15/15 自动化升级与防篡改测试）、`packaging/windows/`（Inno Setup + 便携包打包脚本）、`scripts/release-local-drill.mjs`、`.github/workflows/ci.yml`、`.github/workflows/release.yml`（仅 Draft 预发布）与 `docs/self-host-guangzhou.md` 单节点部署及回退文档。
- [x] **三端 CI 全绿与真实两版本覆盖升级实测**：
  - GitHub Actions CI（`52713665268`）6/6 全部通过：卫生/服务端测试、Flutter 47/47 单测、Windows x64 安装包与便携包、Android APK、iOS macOS 无签名与模拟器包。
  - 先前只处理了换行。后续 `52716034098`、`52716035779` 仍在导入 Android 签名时失败，不能凭草稿存在断定每端都已出包。
  - 本机完成真实 `0.1.0+1 -> 0.1.1+2` Windows 覆盖升级实测：发布真实 `0.1.1+2` 到本地运行中的 Docker 更新服务 → 远程 HTTP Ed25519 + SHA-256 验签下载（错公钥拒收验证通过）→ 普通权限安装 `0.1.0+1` 并保存测试昵称/服务器/PTT 设置 → 静默覆盖升级至 `0.1.1+2` → 核验版本号递增为 `0.1.1+2`、用户配置完整保留、新版正常启动响应。

## 3. 0.1.x 分平台验证矩阵（严格区分已测与缺口）

| 平台 / 模块 | 编译构建 | 自动化测试 | 模拟/接口级联调 | 真机双端互听 | 后台/锁屏/设备切换 | 弱网/断网重连 | 两版本覆盖升级 | 人工验收 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| 语音与房间服务 | 已通过（Docker/TS） | 已通过（6/6） | 已通过（9/9 真实 LiveKit） | 待人工双端实测 | — | 自动化已测续期，真机弱网待测 | — | 待验收 |
| Windows | 已通过（CI 便携+安装器） | 已通过（47/47 共用+Win） | 已通过（本机双实例 `--profile` 启动） | **待人工实麦互听** | 待游戏后台 PTT/托盘真机实测 | 待真实断网重连实测 | **已通过（实机 `0.1.0+1 -> 0.1.1+2` 保留配置）** | 待验收 |
| Android | 已通过（CI + 本地同签名双版 APK） | 已通过（11/11 桥接单测） | 仅 `aapt2`/`apksigner` 验包通过 | **待真机安装互听**（当前无 USB 真机） | **待真机切游戏/锁屏/蓝牙/来电实测** | 待真机断网重连实测 | 本地双版同签名 APK 已备齐，**待真机实装覆盖验证** | 待验收 |
| iOS | **模拟器 & 无签名 Release 已通过**（`macos-latest` CI） | 已通过（12/12 桥接单测） | 无本地 Mac/真机 | **缺 Apple 签名与真机** | **缺真机实测** | **缺真机实测** | 走 TestFlight，**缺 Apple Developer 账号/证书/ASC Key** | 待验收 |
| 更新与发布体系 | 已通过（Draft 预发布实跑） | 已通过（15/15） | 已通过（`release-local-drill` + 实时 Docker HTTP） | — | — | 已通过（断网/503/篡改/错公钥自动化验证） | 已通过（Windows 实机 + 本地双版演练） | 待验收 |

## 4. 下一步建议（待你确认或真机试听后推进）

1. **双端真机互听验收**。在广州节点上用已安装的 Windows 客户端和安卓手机实际互听，检查按键说话、降噪、静音、切游戏与锁屏时的听感、回声和断流问题。
2. **Android 真机覆盖升级实测**。用同一测试签名的 `0.2.1+4` 升至 `0.2.3+6`，检查旧有昵称、音频偏好及首次登录后重开应用的行为。
3. **Windows 真机回访**。确认不同缩放比例的显示器上窗口完整可见，观察下一次空闲自动安装，另测通话中延后安装与进出频道听感。
4. **iOS 真机签名与 TestFlight（待条件具备后补齐）**：如需 iPhone 朋友安装，补充 Apple Developer 账号、签名证书、Provisioning Profile 与 App Store Connect API Key 后接入已有 `release.yml` 流水线。
