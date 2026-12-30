# 《托梦》（TuoMeng）iOS 构建条件、CI 对齐与 Apple / TestFlight 缺口清单

> 本文档按四档交付状态**如实记录** iOS 端的当前进度、免费 CI 验证边界，以及真机签名与 TestFlight 分发所需的全部 Apple 侧前置条件。
> 严禁将“无签名编译通过”或“模拟器可运行”混同为“可装入好友 iPhone 真机”。

---

## 1. iOS 工程身份与依赖基线（已固化）

| 配置项 | 当前固定值 | 验证依据 / 文件位置 |
| :--- | :--- | :--- |
| 应用显示名 (`CFBundleDisplayName`) | `托梦` | `apps/client/ios/Runner/Info.plist` |
| Bundle 名称 (`CFBundleName`) | `TuoMeng` | `apps/client/ios/Runner/Info.plist` |
| Bundle Identifier (`PRODUCT_BUNDLE_IDENTIFIER`) | `io.github.minecraftzb.tuomeng` | `apps/client/ios/Runner.xcodeproj/project.pbxproj`（Debug/Release/Profile 统一） |
| 最低部署版本 (`IPHONEOS_DEPLOYMENT_TARGET`) | **`13.0`** | 核查 `pubspec.lock` 全量 iOS 插件实际要求（见下表） |
| 原生依赖管理模式 | **Swift Package Manager（SwiftPM 优先）** | Flutter 3.44.0 stable 默认开启 SwiftPM；全部 7 个 iOS 原生插件均提供 `Package.swift`，无需额外手写 `ios/Podfile` |
| 后台语音模式 (`UIBackgroundModes`) | `audio` | `apps/client/ios/Runner/Info.plist`（切后台打手游/锁屏持续通话） |
| 隐私权限说明 | `NSMicrophoneUsageDescription`、`NSLocalNetworkUsageDescription` | `apps/client/ios/Runner/Info.plist`（清晰中文说明） |
| 深链接 Scheme (`CFBundleURLTypes`) | `tuomeng://` | 支持 `tuomeng://join?server=...&code=...` 拉起《托梦》 |
| 传输安全 (`NSAppTransportSecurity`) | `NSAllowsArbitraryLoads = false`，仅开启 `NSAllowsLocalNetworking = true` | 公网严格 HTTPS，仅允许局域网/本机自托管联调，绝不开全局明文 HTTP |
| 原生音频会话插件 | `TuoMengAudioPlugin.swift`（已登记于 `project.pbxproj` Compile Sources，并由 `AppDelegate.swift` 的 `didInitializeImplicitFlutterEngine` 注册） | `AVAudioSession` `.playAndRecord` + `.voiceChat` + `[.allowBluetooth, .allowBluetoothA2DP, .mixWithOthers]`、iOS 17+ `AVAudioApplication` 兼容权限、来电中断自动重激活（绝不绕过手动静音锁）、离房 `.notifyOthersOnDeactivation` |
| 更新分发规则 | **仅走 TestFlight 引导** | `apps/client/lib/platform/ios_platform.dart` 严格拦截非 TestFlight 链接，绝不下载或替换本地二进制 |

### 全量 iOS 插件最低部署版本核查结果（基于 `apps/client/pubspec.lock`）

| 插件（锁定版本） | SwiftPM `Package.swift` 最低版本 | CocoaPods `.podspec` 最低版本 | 说明 |
| :--- | :--- | :--- | :--- |
| `livekit_client` (`2.16.0`) | iOS `13.0` | iOS `13.0` | 依赖 `flutter_webrtc` 与 `WebRTC` |
| `flutter_webrtc` (`1.8.0`) | iOS `13.0` | iOS `13.0` | 官方 podspec 已注明 CocoaPods trunk 只读，新版 `WebRTC.xcframework`（`150.7871.10`）通过 SwiftPM 分发 |
| `permission_handler_apple` (`9.7.0`) | iOS `12.0` | iOS `12.0` | SwiftPM 自动检测 `Info.plist` 中 `NSMicrophoneUsageDescription` |
| `shared_preferences_foundation` (`2.5.7`) | iOS `13.0` | iOS `13.0` | 支持 SwiftPM |
| `package_info_plus` (`10.2.2`) | iOS `13.0` | iOS `12.0` | 支持 SwiftPM |
| `device_info_plus` (`13.3.0`) | iOS `13.0` | iOS `12.0` | 支持 SwiftPM |
| `connectivity_plus` (`7.3.2`) | iOS `13.0` | iOS `12.0` | 支持 SwiftPM |
| `path_provider_foundation` (`2.6.0`) | 纯 Dart FFI（`objective_c`） | — | 无原生 Pod/SwiftPM 插件依赖 |

> **为什么不人工强加 `ios/Podfile`**：
> 1. Flutter 3.44.0 stable 默认启用 SwiftPM，上述全部 7 个 iOS 插件已原生支持 SwiftPM；
> 2. `flutter_webrtc 1.8.0` 的 `Package.swift` 直接拉取最新 `WebRTC.xcframework`，绕开已只读的 CocoaPods trunk；
> 3. 在纯 SwiftPM 模板工程中人为强加未经 `pod install` 的 `Podfile`，反而容易在 `macos-latest` CI 触发多余的 `pod install` 或 CocoaPods/SwiftPM 双重链接冲突。
> 4. 若未来确需在本地关闭 SwiftPM 回退 CocoaPods，Flutter 工具会自动生成默认 `platform :ios, '13.0'` 的 `Podfile`，与 `IPHONEOS_DEPLOYMENT_TARGET = 13.0` 保持一致。

---

## 2. 四档构建与交付状态总表（如实填报）

| 档位 | 构建目标 / 命令 | 当前状态 | 说明与边界 |
| :--- | :--- | :--- | :--- |
| **第 1 档：模拟器构建** | `flutter build ios --simulator --debug`（免费 GitHub Actions `macos-latest`） | **已就绪，待首次推送至 GitHub Actions `macos-latest` 实跑出绿灯** | 本机为 Windows，无法本地运行 Xcode；已在 `.github/workflows/ci.yml` 的 `build-ios-unsigned` 任务中接入。仅用于 macOS Xcode Simulator 界面与非硬件逻辑检查，**不等同**真机麦克风、蓝牙耳机、锁屏保活或来电恢复验证。 |
| **第 2 档：无签名真机构建** | `flutter build ios --release --no-codesign`（免费 GitHub Actions `macos-latest`） | **已就绪，待首次推送至 GitHub Actions `macos-latest` 实跑出绿灯** | 验证完整 Release AOT 编译、Swift 代码（`AppDelegate.swift` + `TuoMengAudioPlugin.swift`）、LiveKit/WebRTC SwiftPM 链接与 `Runner.app` 打包；但无 Apple 签名，**不可**直接装入未越狱 iPhone。 |
| **第 3 档：已签名真机包 (`.ipa`)** | `flutter build ipa --release --export-options-plist=...` | **缺口阻断（未配置 Apple 付费签名材料）** | 无法在无 Apple Developer 付费账号与签名证书的情况下产出可装入好友真机的 `.ipa`（详见第 3 节缺口清单）。 |
| **第 4 档：TestFlight 可安装与内测分发** | 上传已签名 `.ipa` 至 App Store Connect 并开启 TestFlight 内测 | **缺口阻断（未配置 App Store Connect 账号与审核流程）** | iOS 好友分发与后续版本更新**必须**走 TestFlight（或正式 App Store），本项目绝不使用自下载替换二进制方案（详见第 4 节缺口清单）。 |

### 本轮已完成本地自动化验证项

- [x] `apps/client/ios/` 工程身份、`Info.plist` 权限/后台音频/`tuomeng://` URL Scheme/严格 ATS 与 `project.pbxproj` 编译源文件登记核查。
- [x] `apps/client/test/ios_platform_test.dart`（通过本机 Docker `ghcr.io/cirruslabs/flutter:stable` 实跑通过：覆盖麦克风权限拒绝→跳设置→恢复、后台 `AVAudioSession` 启停、扬声器/听筒/蓝牙路由切换、来电中断恢复与手动静音锁不绕过、TestFlight 链接校验与非法安装路径拦截）。
- [x] `node scripts/hygiene-check.mjs --all` 开源卫生扫描通过（零个人 Team ID / 证书 / 私钥 / 个人邮箱 / 绝对路径）。
- [ ] `macos-latest` CI `build-ios-unsigned`（第 1 档 + 第 2 档）：待 `@coordinator` 推送公开仓库后在 GitHub Actions 实际运行拿绿灯日志。
- [ ] iPhone 真机双端互听、切手游后台保活、锁屏持续通话、真实蜂窝来电/蓝牙拔插恢复、TestFlight 递增版本更新实测：需完成第 3、4 档前提条件后由真机人工验收。

---

## 3. 第 3 档缺口清单：已签名真机包（Signed `.ipa`）

当前公开开源仓库**故意不包含**以下任何私有 Apple 材料；后续若项目维护者决定产出可装入 iPhone 真机的 `.ipa`，需由维护者本人自行准备并仅通过 GitHub Actions Secrets（绝不入库）注入：

1. **Apple Developer Program 付费账号**：费用 $99/年（个人或组织账号均可；免费 Apple ID 仅能本地 Xcode 7 天临时自签，无法用于 TestFlight 或 CI 稳定分发）。
2. **Apple Team ID**：10 位开发者团队标识（在 Apple Developer 后台 Membership 查看；严禁写死在公开 `project.pbxproj` 中，应由 CI 构建参数或 `ExportOptions.plist` 运行时注入）。
3. **代码签名证书（`.p12` + 导出密码）**：
   - 分发 TestFlight 需 **Apple Distribution** 证书（`.p12` 转 Base64 存入 GitHub Secret `APPLE_CERTIFICATE_P12_BASE64` 及密码 Secret）；
   - 如需本地联调，维护者在自己 macOS 钥匙串管理 **Apple Development** 证书。
4. **Provisioning Profile（`.mobileprovision`）**：
   - 绑定 Bundle ID `io.github.minecraftzb.tuomeng` 的 **App Store Connect** 分发描述文件（用于 TestFlight），或通过 App Store Connect API Key 在 CI 自动签发。
5. **运行时 `ExportOptions.plist`**：由 CI 临时生成于 `$RUNNER_TEMP`（构建完即销毁），指定 `method = app-store-connect`、`teamID` 与 `signingStyle`。

---

## 4. 第 4 档缺口清单：TestFlight 可安装与内测分发

> **边界声明**：工具与自动化流水线**不会、也不能**代用户购买 Apple Developer 账号、代提交审核或代发好友邀请；以下操作必须由拥有 Apple Developer 账号的维护者本人在 App Store Connect 控制台完成：

1. **App Store Connect 应用记录**：
   - 在 App Store Connect 创建对应 Bundle ID `io.github.minecraftzb.tuomeng` 的 App 记录（名称《托梦》/ TuoMeng），完善隐私政策链接与基础合规信息。
2. **App Store Connect API Key（`.p8` + Key ID + Issuer ID）**：
   - 用于 CI 通过 `xcrun altool` 或 `xcrun notarytool` / App Store Connect API 无密码自动上传 `.ipa` 至 TestFlight（仅存 GitHub Secret，严禁入库）。
3. **加密出口合规声明（Export Compliance）**：
   - 《托梦》使用标准 HTTPS/TLS、DTLS/SRTP 与 Ed25519 验签，上传首版 TestFlight 构建时需按 Apple 指引如实完成 App Store Connect 的出口合规问卷（或按合规结论配置 `ITSAppUsesNonExemptEncryption`）。
4. **内测分组与 Beta App Review 审核周期**：
   - **内部测试（Internal Testing）**：最多 100 名 App Store Connect 团队成员，免 Beta 审核，构建处理完成后几分钟即可安装；
   - **外部测试（External Testing / 公开或私密邀请链接）**：面向普通开黑好友推荐此方式；**首个大版本的新构建需通过 Apple Beta App Review（通常 24~48 小时）**，同一版本号后续小 build 递增通常无需重审。
5. **90 天构建有效期规则**：
   - 每个上传到 TestFlight 的构建有效期固定为 **90 天**，到期后需递增 `buildNumber`（如 `0.1.0+1` → `0.1.1+2`）重新上传新构建。
6. **邀请链接与更新清单联动**：
   - 维护者在 TestFlight 后台开启外部测试群组并生成邀请链接（格式 `https://testflight.apple.com/join/<token>`），填入 GitHub Repository Variable `TUOMENG_TESTFLIGHT_URL`（或自托管更新清单 `platforms.ios.testflightUrl`）。
   - 客户端 `IosPlatformBridge.triggerPlatformUpdate` 检测到新版本后，会安全校验该链接并唤起系统 TestFlight App 引导更新；未配置链接时提示用户手动打开 TestFlight，绝不执行应用内下载覆盖。

---

## 5. 与 `.github/workflows/ci.yml` / `release.yml` 的 `macos-latest` 对齐核查

已逐行核查 `.github/workflows/ci.yml`（`build-ios-unsigned`）与 `.github/workflows/release.yml`（`release-ios`）：

- **Runner 与 Flutter 版本**：`macos-latest` + `subosito/flutter-action@v2`（`channel: stable`，默认启用 SwiftPM，与本工程纯 SwiftPM 结构完全匹配）。
- **构建命令**：
  - `flutter pub get`
  - `flutter build ios --release --no-codesign "${EXTRA_DEFINES[@]}"`
  - `flutter build ios --simulator --debug "${EXTRA_DEFINES[@]}"`
- **最低 iOS 版本**：`IPHONEOS_DEPLOYMENT_TARGET = 13.0`（Debug/Release/Profile 一致），满足全部 7 个 iOS 插件（最高要求 `13.0`）。
- **Xcode 编译源文件**：`TuoMengAudioPlugin.swift` 已正确登记到 `Runner.xcodeproj/project.pbxproj` 的 `PBXFileReference`、`PBXBuildFile`、`Runner` Group 与 `Runner` target `PBXSourcesBuildPhase`，不会出现未加入 Compile Sources 的编译错误。
- **产物与单端隔离**：`ci.yml` 分别打包 `Runner.app`（`iphoneos` 无签名 Release 与 `iphonesimulator` Debug）并输出明确区分档位的摘要；`release.yml` 在缺少 Apple Secret 时仅做无签名验证并报告缺口，绝不阻塞 Windows / Android 产出。
