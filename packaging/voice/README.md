# 托梦语音备用线路

Windows 设备上同时存在实体网卡和其他网络接口时，客户端会为官方语音服务增加一个连接选项。它会先尝试从实体网卡直接收发 UDP。如果没有收到广州回复，再通过同一台服务器的 HTTPS 入口建立加密 WebSocket。正常语音通道始终可以作为后备。系统不允许直连时，连接仍可能走 VPN。

本模块只负责备用线路。它不签发登录或语音凭证，不能选择任意目标。客户端和 LiveKit 之间的实时连接校验和语音加密继续由 WebRTC 处理。一个 WebSocket 对应一个独立的 UDP 连接，消息内容和数据报一一对应。服务只在内存里短暂转发，禁止记录票据、音频或原始请求头。

## 使用条件

- Node.js 24。进入本目录执行 `npm ci --omit=dev --ignore-scripts` 和 `npm test`。
- 入口需要支持 HTTPS、WebSocket 和 Authorization 请求头。仅允许受信的入口转发。生产客户端复用服务前缀后加 `-download` 的精确路径，普通 GET 和 POST 仍由原下载服务处理。不要把客户端的语音连接重定向到其他主机。
- 模块与 LiveKit 共用私有容器网络。它向固定的内部地址 `livekit:7880/rtc/validate` 验证托梦签发的语音票据，并且只向 `livekit:7882/udp` 转发。入房校验需要非空身份、房间、有效期和加入权限。禁麦、踢出等房间权限仍由 LiveKit 执行。
- 当前默认上限为 256 条连接。发言和收听可能各占一条，请结合在线人数核算内存和带宽。不要在通话中重启承载此模块的进程。仅更新下载清单时应热加载。

在已有 HTTP 服务启动监听前挂载，路径必须与客户端一致。

```js
import {attachVoicePath} from './voice-path.mjs';
import {validateRoom} from './validate-room.mjs';

const voice = attachVoicePath(server, {
  path: '/dreamlink-download',
  verify: validateRoom,
});
```

关闭服务时调用 `voice.close()` 回收所有连接。此条线路只在普通语音直连失败时使用。网络丢包时，基于 TCP 的顺序传输可能带来额外等待。验收时请同时核对真正选中的连接、数据收发与网络往返时间。
