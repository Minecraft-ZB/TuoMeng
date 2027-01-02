/** Static, same-origin monitoring UI. The serving route supplies a CSP nonce. */
export function monitorPage(): string {
  return String.raw`<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="referrer" content="no-referrer">
<title>托梦运行监控</title>
<style>
*{box-sizing:border-box}
:root{color-scheme:dark;--bg:#0b111f;--panel:#121d2f;--lift:#1c2a41;--rule:#29394f;--text:#f0f5ff;--muted:#a2b2cc;--teal:#76e4d0;--indigo:#b6beff;--red:#ff9aa8;--gold:#ffcf89}
body{margin:0;background:var(--bg);color:var(--text);font:14px/1.55 "Segoe UI","PingFang SC","Microsoft YaHei UI",sans-serif;font-variant-numeric:tabular-nums}
[hidden]{display:none!important}
h1,h2,h3,p,figure,dl,dd{margin:0}
h1{font-size:26px;letter-spacing:.05em}
h2{font-size:17px;letter-spacing:.035em}
h3{font-size:15px}
button,input,select{color:inherit;font:inherit;border:1px solid var(--rule);border-radius:9px;background:var(--lift);max-width:100%;min-width:0;min-height:38px;padding:7px 12px}
button,select,label{cursor:pointer;touch-action:manipulation}
button:hover:not(:disabled),select:hover{background-color:#283b55}
button:disabled{opacity:.5;cursor:default}
button:focus-visible,select:focus-visible,input:focus-visible,canvas:focus-visible{outline:2px solid var(--teal);outline-offset:2px}
a{color:var(--teal)}
small,.muted,dt{color:var(--muted);font-size:13px}
time{font-variant-numeric:tabular-nums;white-space:nowrap}
.primary,.primary:hover:not(:disabled){color:#0e3536;background:var(--teal);border-color:transparent;font-weight:700}
.primary:hover:not(:disabled){filter:brightness(1.07)}
.row,.bar,.brand,.tools,.tags,.toggle{display:flex;align-items:center;gap:10px}
.bar{justify-content:space-between}
.tools,.tags{flex-wrap:wrap}
.top{border-bottom:1px solid var(--rule);background:#0f1828}
.wrap{width:min(1280px,93%);margin:auto}
.top .bar{min-height:68px}
.brand{font-weight:750;font-size:20px;letter-spacing:.06em}
.brand svg{width:32px;height:32px;color:var(--teal)}
.brand span{padding-left:14px;margin-left:5px;border-left:1px solid #3a465a;color:var(--muted);font-size:15px;letter-spacing:.05em;font-weight:500}
button.bare{background:none;border-color:transparent;color:var(--muted);padding:5px 9px}
#logout{border-left:1px solid var(--rule);border-radius:0}
.good{color:var(--teal)}
.bad{color:var(--red)}
.warn{color:var(--gold)}
.dot:before{content:"";display:inline-block;width:7px;height:7px;vertical-align:2px;margin-right:7px;border-radius:100%;background:currentColor}
.tag{border-radius:6px;padding:2px 7px;background:#a2b2cc14;color:var(--muted);font-size:12px;white-space:nowrap;display:inline-block;font-weight:500}
.tag.warn{color:var(--gold);background:#ffbc4c18}
.tag.bad{color:var(--red);background:#ff687920}
.tag.good{color:var(--teal);background:#56e8c614}
.card{border-radius:15px;border:1px solid var(--rule);background:var(--panel);overflow:hidden;min-width:0}
#login{max-width:416px;margin:clamp(5vh,14vh,220px) auto 0;padding:32px;background:radial-gradient(ellipse at top left,#1d3e493d,transparent 68%),var(--panel)}
#login h1{margin-bottom:6px}
#login p{color:var(--muted);margin-bottom:24px}
#login input,#login button{display:block;width:100%;min-height:46px}
#login input{margin:7px 0 16px;background:var(--bg)}
#loginError:not(:empty){margin-top:15px}
#summary{margin:25px 0 18px;align-items:flex-end;flex-wrap:wrap}
#summary h1{margin:0 0 4px}
#clock{display:block;font-size:13px;color:var(--muted)}
.toggle{gap:7px;color:var(--muted);font-size:13px;min-height:38px}
.toggle input{appearance:none;min-height:0;margin:0;width:32px;height:19px;padding:2px;border:none;border-radius:12px;background:#48566f}
.toggle input:before{content:"";display:block;background:#edf5ff;width:15px;height:15px;border-radius:50%}
.toggle input:checked{background:var(--teal)}
.toggle input:checked:before{transform:translateX(13px);background:#113c42}
#notice{border:1px solid #734b43;color:var(--gold);background:#432f2d77;margin:0 0 16px;padding:10px 15px;border-radius:9px}
.metrics{display:grid;grid-template-columns:repeat(5,minmax(0,1fr));padding:20px 0;background:linear-gradient(112deg,#122b38,var(--panel) 37%)}
.metric{min-width:0;padding:0 22px;border-right:1px solid var(--rule)}
.metric:last-child{border:none}
.metric strong{display:block;font-size:26px;line-height:1.4;margin:5px 0 3px;font-weight:650;letter-spacing:.02em}
.metric strong small{font-size:14px;margin-left:6px;font-weight:500}
.metric span{color:var(--muted);font-size:13px}
.metric .dot:before{height:10px;width:10px;vertical-align:4px;margin-right:9px}
.split{margin-top:16px;display:grid;grid-template-columns:minmax(0,1.8fr) minmax(335px,1fr);gap:16px}
.cap{padding:18px 20px;flex-wrap:wrap;gap:9px}
.cap p{margin-top:3px}
.cap select{font-size:13px}
.chart{padding:0 20px 17px}
.reading{display:flex;align-items:baseline;gap:9px;min-height:45px;flex-wrap:wrap}
.reading b.server{color:var(--indigo)}
#resources{display:flex;flex-wrap:wrap;gap:4px 20px;margin-top:10px;font-size:12px;color:var(--muted)}
.reading b{color:var(--teal);font-size:25px;font-weight:650}
canvas{width:100%;display:block;height:194px;touch-action:pan-y}
#chartEmpty{height:194px}
.foot{display:flex;align-items:center;justify-content:space-between;gap:8px;flex-wrap:wrap}
.foot small{font-size:12px}
#alerts{max-height:295px;overflow:auto;scrollbar-color:#394965 transparent}
.blank{display:grid;align-content:center;justify-items:center;gap:6px;padding:28px 16px;color:var(--muted);text-align:center}
#alerts .blank{min-height:195px}
.blank b{font-size:15px;color:#c9d6e8}
.blank span{font-size:13px}
.entry{display:grid;grid-template-columns:88px minmax(0,1fr) 12px;gap:15px;text-align:left;width:100%;background:none;border:0;border-top:1px solid var(--rule);border-radius:0;padding:12px 20px;align-items:center}
.entry .when{display:grid;gap:1px}
.entry .when time,.num{font-family:Consolas,"SFMono-Regular",monospace;font-size:13px}
.entry b{font-weight:600}
.entry small{display:block;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.entry:after{content:"›";font-size:22px;color:var(--muted);text-align:right}
#events .entry{grid-template-columns:105px 52px minmax(155px,1fr) minmax(185px,1.6fr) minmax(115px,.8fr) 12px}
#events .entry .tag{justify-self:start}
#events .entry span,.entry>div{min-width:0;overflow-wrap:anywhere}
#events .entry>span:last-child{color:var(--muted);font-size:13px}
.section{margin-top:16px}
.devices{max-height:360px;overflow:auto}
table{border-collapse:collapse;text-align:left;width:100%;font-size:13px}
th{background:#162336;color:#b5c3db;font-weight:500;position:sticky;top:0;z-index:1}
td,th{padding:10px 15px;border-top:1px solid var(--rule)}
td:first-child,th:first-child{padding-left:20px}
td:last-child,th:last-child{padding-right:20px}
td small{display:block;font-size:12px}
td.num{white-space:nowrap}
td button{color:var(--teal);font-family:Consolas,monospace}
tr.selected{background:#69e5ca0e}
#filter{display:flex;flex-wrap:wrap;gap:8px;padding:0 20px 16px}
#filter input{flex:1 1 205px;max-width:340px;background:#0d1728}
#filter select{max-width:100%}
.pager{padding:14px 18px;border-top:1px solid var(--rule)}
footer{padding:20px 0 30px;display:flex;justify-content:space-between;flex-wrap:wrap;gap:8px}
dialog{max-width:min(680px,95vw);max-height:92dvh;width:100%;border:1px solid #40536b;background:var(--panel);padding:0;border-radius:16px;color:var(--text);overflow:auto;overscroll-behavior:contain}
dialog::backdrop{background:#020916b8}
body:has(dialog[open]){overflow:hidden}
dialog>.cap{position:sticky;top:0;background:var(--panel);border-bottom:1px solid var(--rule);z-index:2;padding:12px 20px}
#facts{padding:18px 20px}
#facts h2{margin:6px 0}
dl{margin-top:10px;display:grid;grid-template-columns:1fr 1fr;gap:1px;border:1px solid var(--rule);border-radius:10px;overflow:hidden;background:var(--rule)}
dl div{padding:9px 12px;background:#0f192a;min-width:0}
dl div:last-child:nth-child(odd){grid-column:1/-1}
dd{overflow-wrap:anywhere}
#contextTitle{padding:4px 20px 12px}
#context{position:relative;max-height:42dvh;overflow:auto;overscroll-behavior:contain}
#context .current{background:#22394b;box-shadow:inset 3px 0 var(--teal)}
#context .current:after{content:"•";color:var(--teal)}
#context small{white-space:normal;overflow-wrap:anywhere}
@media(max-width:1000px){
 .metrics{grid-template-columns:repeat(3,minmax(0,1fr));row-gap:18px}
 .metric:nth-child(3){border:0}
 .split{grid-template-columns:1fr}
 #events .entry{grid-template-columns:93px 46px minmax(136px,1fr) minmax(160px,1fr) 12px}
 #events .entry>span:last-child{display:none}
 .cap{padding:15px 16px}
 .entry{padding:12px 16px}
}
@media(max-width:760px){
 button,select,input{min-height:42px}
 .top .bar{min-height:60px}
 .brand{font-size:18px;gap:7px}
 .brand span{font-size:13px;padding-left:10px;margin-left:2px}
 .brand svg{width:26px}
 .top .tools{gap:2px;font-size:13px}
 .wrap{width:94%}
 .top .wrap{width:96%}
 #summary{margin:17px 0 12px}
 #summary h1{font-size:22px}
 #summary .tools{width:100%;justify-content:space-between;gap:6px}
 .metric{padding:0 13px}
 .metric strong{font-size:22px}
 .metric span{font-size:12px}
 #filter{padding:0 12px 12px}
 #filter input{max-width:none}
 #events .entry{grid-template-columns:90px minmax(0,1fr) 12px;gap:6px 9px}
 #events .entry .tag{grid-column:1;grid-row:2}
 #events .entry>span:last-child{display:block;grid-column:2;grid-row:2;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
 #events .entry>div:nth-child(4){grid-column:2;grid-row:3}
 #events .entry:after{grid-column:3;grid-row:1/4}
 .entry{padding:12px;gap:9px}
 #events .entry small{white-space:normal}
 .devices{max-height:440px}
 table,tbody{display:block}
 thead{display:none}
 tr{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:6px 14px;padding:14px;border-top:1px solid var(--rule)}
 td,td:first-child,td:last-child{padding:0;border:0;overflow-wrap:anywhere}
 td:first-child{grid-column:1/-1;display:flex;align-items:center;gap:10px}
 td.num{display:flex;justify-content:space-between;white-space:normal;gap:4px;flex-wrap:wrap}
 td.num:before{content:attr(data-label);color:var(--muted);font-family:inherit;font-size:12px}
 .chart{padding:0 12px 14px}
 .cap{padding:14px 12px}
 .cap p{font-size:12px}
 .reading b{font-size:22px}
}
@media(max-width:560px){
 .metrics{grid-template-columns:1fr 1fr;row-gap:15px;padding:15px 0}
 .metric:nth-child(even){border:0}
 .metric:nth-child(3){border-right:1px solid var(--rule)}
 .metric:last-child{grid-column:1/-1;border-top:1px solid var(--rule);padding-top:10px;display:flex;gap:8px;align-items:baseline;flex-wrap:wrap}
 .metric:last-child strong{font-size:18px;margin:0}
 .metric:last-child span{margin-left:auto}
 #login{padding:22px}
 #filter select{flex:1 1 auto}
 .toggle{font-size:12px}
 dl{grid-template-columns:1fr}
 #facts{padding:12px}
}
@media(max-width:385px){
 .brand span{display:none}
 #summary .tools button,#summary .tools select{padding:6px 8px;font-size:13px}
 .metric{padding:0 9px}
 .metric strong{font-size:20px}
 .metric span{font-size:12px}
}
</style></head><body>
<header class="top">
 <div class="bar wrap">
  <div class="brand"><svg viewBox="0 0 32 32" aria-hidden="true"><path d="M3 14v5M9 9v14M15 3v26M21 8v16M27 13v6" stroke="currentColor" stroke-width="3.5" stroke-linecap="round"/></svg>托梦<span>运行监控</span></div>
  <div class="tools" id="session" hidden><span id="connection" class="muted dot" role="status">连接中</span><button id="logout" class="bare">退出</button></div>
 </div>
</header>
<main class="wrap">
 <form id="login" class="card" hidden>
  <h1>管理员登录</h1>
  <p>请在管理电脑打开「托梦运行监控」获取临时登录码，3 分钟内有效。</p>
  <label for="code">临时登录码</label>
  <input id="code" type="password" autocomplete="one-time-code" autocapitalize="off" spellcheck="false" required>
  <button class="primary" type="submit" id="enter">进入运行监控</button>
  <div id="loginError" class="bad" role="alert"></div>
 </form>
 <section id="dashboard" hidden>
  <div class="bar" id="summary">
   <div><h1>运行概览</h1><time id="clock">正在读取监控数据</time></div>
   <div class="tools">
    <label class="toggle"><input id="auto" type="checkbox" checked>自动刷新</label>
    <select id="period" aria-label="时间范围">
     <option value="15">近 15 分钟</option><option value="60" selected>近 1 小时</option>
     <option value="360">近 6 小时</option><option value="1440">近 24 小时</option>
     <option value="10080">近 7 天</option><option value="43200">近 30 天</option>
    </select>
    <button id="refresh" class="primary">刷新</button>
   </div>
  </div>
  <div id="notice" role="alert" hidden></div>
  <div id="metrics" class="metrics card"></div>
  <div id="resources"></div>
  <div class="split">
   <section class="card" aria-label="历史走势">
    <div class="bar cap">
     <div><h2>质量与负载</h2><p id="chartScope" class="muted"></p></div>
     <div class="tools">
      <select id="metric" aria-label="趋势指标">
       <optgroup label="客户端语音">
        <option value="rttMs">往返延迟</option><option value="p50Ms">常见延迟</option><option value="p95Ms">延迟高位值（95%）</option><option value="lossPct">丢包率</option><option value="jitterMs">抖动</option>
        <option value="sendKbps">发送码率</option><option value="recvKbps">接收码率</option>
        <option value="videoSendKbps">视频发送码率</option><option value="videoRecvKbps">视频接收码率</option>
        <option value="viewers">分享观看人数</option><option value="videoFps">画面帧率</option><option value="videoDrops">视频丢帧数</option>
       </optgroup>
       <optgroup label="房间服务">
        <option value="cpuPct">主机 CPU</option><option value="ramPct">主机内存</option><option value="inKbps">主机下行</option><option value="outKbps">主机上行</option><option value="memoryMB">房间进程内存</option><option value="lagMs">调度延迟</option>
        <option value="seats">房间席位</option><option value="mediaSeats">实际通话人数</option><option value="slowMs">请求耗时</option><option value="apiErrors">请求失败</option>
       </optgroup>
      </select>
     </div>
    </div>
    <figure class="chart">
     <div class="reading"><b id="reading">—</b><small id="readingAt"></small></div>
     <canvas id="plot" tabindex="0" role="img" aria-label="历史趋势，使用左右方向键查看相邻采样"></canvas>
     <div id="chartEmpty" class="blank" hidden></div>
     <figcaption class="foot"><small id="range"></small><small id="extreme"></small></figcaption>
    </figure>
   </section>
   <section class="card" aria-label="重点故障">
    <div class="bar cap"><div><h2>重点故障</h2><p class="muted">同一故障可能有多条记录。点开对照前后两分钟。</p></div><span id="incidentCount" class="tag"></span></div>
    <div id="alerts"></div>
   </section>
  </div>
  <section class="card section" aria-label="客户端">
   <div class="bar cap"><div><div class="row"><h2>诊断设备</h2><span id="liveCount" class="tag good"></span></div><p class="muted">最近 90 秒收到上报的设备标为在线。点设备编号筛选曲线和事件。</p></div><button id="resetDevice" hidden>查看全部设备</button></div>
   <div class="devices"><table id="clients">
    <thead><tr><th>设备 / 账号</th><th>系统与版本</th><th>状态 / 路线</th><th>延迟</th><th>抖动</th><th>丢包</th><th>发送 / 接收</th><th>最近上报</th></tr></thead>
    <tbody id="devices"></tbody>
   </table><div id="noDevices" class="blank" hidden></div></div>
  </section>
  <section class="card section" id="timeline">
   <div class="bar cap"><div><h2>事件时间线</h2><p class="muted">按发生时间倒序排列，点开可对照服务器收到的时间。</p></div><div id="counts" class="tags"></div></div>
   <div id="filter">
    <select id="device" aria-label="设备筛选"><option value="">全部设备</option></select>
    <select id="level" aria-label="事件级别"><option value="">全部级别</option><option value="error">错误</option><option value="warn">警告</option><option value="info">信息</option></select>
    <input type="search" id="query" aria-label="搜索本页事件" placeholder="搜索本页事件、设备或错误码">
    <button id="reset" class="bare">重置筛选</button>
   </div>
   <div id="events"></div>
   <div class="bar pager"><button id="newest">回到最新</button><small id="page"></small><button id="older">更早记录</button></div>
  </section>
  <footer><small>北京时间 · 每 10 秒自动刷新 · 查阅旧记录时暂停刷新</small><small>常规日志保存 7 天，重点故障保存 30 天</small></footer>
 </section>
</main>
<dialog id="detail" aria-labelledby="detailTitle">
 <div class="bar cap"><h2 id="detailTitle">事件详情</h2><button id="close">关闭</button></div>
 <div id="facts"></div>
 <h3 id="contextTitle">前后两分钟 · 全部来源</h3>
 <div id="context"></div>
</dialog>
<script>
'use strict';
const $ = id => document.getElementById(id);
const root = location.pathname.replace(/\/$/, '');
const storageKey = 'tuomeng.monitor.' + root;
const finite = Number.isFinite;
const stamp = (n, exact = false) => {
  if (!finite(n)) return '—';
  const d = new Date(n + 28800000);
  return finite(d.getTime()) ? d.toISOString().slice(5, exact ? 23 : 19).replace('T',' ') : '—';
};
const value = (n, suffix = '', precision = 1) => finite(n) ? Number(n.toFixed(precision)) + suffix : '—';
const el = (tag, text, className) => {
  const node = document.createElement(tag);
  if (text != null) node.textContent = text;
  if (className) node.className = className;
  return node;
};
function blank(box, title, note) {
  box.replaceChildren(el('b',title), el('span',note));
}
const kinds = {
 'app.start':'启动应用','app.lifecycle':'应用状态','app.error':'应用异常','account.session':'账号会话',
 'api.request':'接口请求','voice.join':'加入语音','voice.leave':'离开语音','voice.state':'通话状态',
 'voice.renew':'语音续期','voice.reconnect':'语音重连','voice.transport':'语音线路','voice.disconnect':'语音断开',
 'voice.quality':'通话采样','voice.gap':'语音中断','share.state':'屏幕分享','audio.state':'音频状态','audio.issue':'音频异常',
 'network.route':'网络路线','chat.transfer':'消息传输','app.update':'应用更新','server.start':'服务启动',
 'server.stop':'服务停止','server.health':'服务健康','media.gap':'语音包中断','media.disconnect':'转发连接断开',
 'media.warning':'语音转发警告'
};
const names = {
 phase:'阶段',attempt:'尝试次数',code:'诊断码',reason:'原因',durationMs:'耗时',delayMs:'等待',
 p50Ms:'常见延迟',p95Ms:'95% 采样延迟不超过',captureFrames:'麦克风帧数',referenceFrames:'播放参照帧数',
 point:'采样时机',captureSession:'收音序号',gainPercent:'麦克风音量',autoGain:'自动增益',
 echoCancellation:'回声消除',noiseSuppression:'背景降噪',enhancedNoise:'增强降噪',legacyEcho:'旧回声算法',
 suppressPlayback:'外放抑制',balance:'平衡队友音量',inputDbfs:'原始收音',referenceDbfs:'外放参照',
 apmDbfs:'基础处理后',filteredDbfs:'额外降噪后',outputDbfs:'最终发出',matchedFrames:'匹配帧数',
 voicedFrames:'人声帧数',mutedFrames:'静音帧数',discontinuities:'采集断层次数',reopens:'重开次数',
 recoveries:'恢复次数',recoveryReason:'上次恢复原因',sampleMs:'采样距今',
 echoDelayMs:'回声延迟',maxBitrate:'发送码率上限',red:'冗余发送',transport:'传输协议',candidate:'连接类型',
 sharing:'正在分享',watching:'正在观看',shareAudio:'共享声音',viewers:'观看人数',videoWidth:'画面宽',videoHeight:'画面高',
 videoFps:'画面帧率',videoDrops:'视频丢帧数',videoLimitKbps:'画面码率上限',videoSendKbps:'视频发送码率',videoRecvKbps:'视频接收码率',
 route:'线路',rttMs:'往返延迟',lossPct:'丢包率',jitterMs:'抖动',sendKbps:'发送码率',recvKbps:'接收码率',
 operation:'操作',status:'状态码',method:'请求方法',count:'次数',bytes:'字节数',muted:'闭麦',
 deafened:'闭耳',hostMuted:'管理员禁麦',interrupted:'音频中断',publishing:'正在发送',permission:'权限',
 input:'输入',output:'输出',outputRoute:'播放线路',quality:'音质',voiceMode:'发言方式',deviceCount:'设备数',
 direct:'直连',background:'后台',connected:'已连接',missing:'席位缺失',packetLoss:'丢包',sampleMs:'采样时长',
 call:'本次启动后通话序号',seq:'序号',elapsedMs:'已用时间',category:'类别',stalled:'停滞',
 endpoint:'服务入口',uptimeMs:'运行时长',skipped:'跳过',apiOk:'接口状态',mediaOk:'转发状态',
 cpuPct:'主机 CPU',memoryMB:'房间内存',diskFreeGB:'可用磁盘',lagMs:'调度延迟',slowMs:'最慢请求',
 rooms:'通话房间',seats:'通话席位',apiErrors:'请求失败',apiRequests:'请求数',
 room:'房间编号',participant:'成员编号',track:'语音轨道编号',gapSN:'序号间隔',trace:'请求编号',clockSkew:'设备时间偏差',
 mediaSeats:'实际通话人数',ramPct:'主机内存',inKbps:'主机下行',outKbps:'主机上行',rssPct:'占容器内存限额'
};
const labels = {
 start:'开始',attempt:'尝试',renewed:'已续期',retry:'重试',restored:'已恢复',expired:'已过期',
 cancelled:'已取消',missing:'席位缺失',failed:'失败',stalled:'停滞',verify:'核对连接',signal:'信令',
 media_absent:'语音连接缺失',sdk_timeout:'语音连接超时',sdk_recover:'语音组件恢复',sdk_disconnect:'语音组件断开',
 renew:'续期',connect:'连接',participant_removed:'成员被移除',room_deleted:'房间已关闭',
 duplicate_identity:'重复身份',server_restart:'服务重启',offline:'离线',probe:'检测',timeout:'超时',
 leave:'离开',unknown:'未知',direct:'直连',relay:'转发',fallback:'备用线路',system:'系统线路',
 connected:'已连接',disconnected:'已断开',reconnecting:'重连中',connecting:'连接中',online:'在线',
 ok:'成功',error:'错误',success:'成功',paused:'暂停',resumed:'已返回',idle:'空闲',
 signedIn:'已登录',signedOut:'已退出',inactive:'失去焦点',hidden:'转入后台',detached:'界面已分离',
 checking:'检查中',upToDate:'已是最新',available:'可更新',downloading:'下载中',verifying:'校验中',
 installing:'安装中',readyToInstall:'待安装',prefetched:'预下载完成',blockedInCall:'通话中暂缓',changed:'已切换',
 interrupted:'中断',permission:'权限',physical:'物理网卡',udp:'UDP',websocket:'WebSocket',
 closed:'已关闭',resuming:'恢复中',stopped:'已停止',complete:'完成',unavailable:'暂不可用',
 silence:'静音',capture:'收音',stats:'统计',route:'网络线路',notification:'通知',device:'音频设备',microphone:'麦克风',
 gain:'音量增益',quality:'音质',interruption:'音频中断',server_shutdown:'服务关闭',network:'网络',
 clientInitiated:'客户端主动离开',duplicateIdentity:'重复身份',serverShutdown:'服务关闭',
 participantRemoved:'成员被移除',roomDeleted:'房间已删除',stateMismatch:'状态不一致',joinFailure:'加入失败',
 signalClose:'信令已关闭',roomClosed:'房间已关闭',migration:'迁移',serverRestart:'服务重启',
 userUnavailable:'成员不可用',userRejected:'成员拒绝',sipTrunkFailure:'电话线路故障',
 connectionTimeout:'连接超时',mediaFailure:'语音传输失败',signalLoss:'信令丢失',connectionClosed:'连接关闭',
 user:'用户操作',replaced:'已被替换',reconnect:'重连',granted:'已允许',denied:'已拒绝',
 permanentlyDenied:'已永久拒绝',restricted:'受限',unsupported:'不支持',manual:'手动指定',
 earpiece:'听筒',speaker:'扬声器',bluetooth:'蓝牙',wiredHeadset:'有线耳机',desktopDefault:'电脑默认设备',
 vad:'自由麦',ptt:'按键说话',default:'默认',custom:'自定义',lobby:'大厅',voice:'语音',update:'更新',
 transport:'传输',application:'应用',platform:'系统',flutter:'Flutter',
 android:'安卓',windows:'Windows',ios:'iOS',macos:'macOS',linux:'Linux',server:'房间服务',media:'语音转发',client:'客户端'
};
const codes = {
  pressure:'服务负载或资源告警',media_down:'未能连上语音转发服务',media_ok:'语音转发可用',
  observer_stale:'主机采集异常或转发容器未就绪',observer_ok:'主机采集与转发容器正常',
  sequence_gap:'语音包序号跳变',data_channel_read:'数据通道读取失败',livekit_warn:'转发警告',livekit_error:'转发报错',
  TLS:'加密连接失败',TIMEOUT:'请求超时',DNS:'域名解析失败',OFFLINE:'设备离线',REFUSED:'连接被拒绝',
  RESET:'连接被重置',SOCKET:'网络通信失败',HTTP:'接口报错',FORMAT:'数据格式异常',PLATFORM:'系统调用异常',
  PERMISSION:'权限不足',STATE:'状态异常',UNSUPPORTED:'不支持',UNKNOWN:'原因未知',FILE:'文件读写异常',WEBSOCKET:'长连接异常'
};
const lookup = (map,key) => Object.hasOwn(map,key) ? map[key] : key || '—';
const label = text => lookup(labels,text);
const severity = level => ({info:['信息',''],warn:['警告','warn'],error:['错误','bad']})[level] || ['其他',''];
const badge = (text, css='') => el('span',text,'tag '+css);
const levelTag = item => badge(...severity(item.level));
const field = (key,v) => {
  if (v == null) return '—';
  if (typeof v === 'boolean') return v ? '是' : '否';
  if (key==='point') return lookup({before:'人数变化前',after:'人数变化后',start:'收音开始',periodic:'定期',recovery:'处理恢复'},v);
  if (typeof v === 'number') {
    if (key==='gainPercent') return value(v,'%');
    if (key.endsWith('Dbfs')) return v <= -120 ? '静音或无读数' : value(v,' dBFS');
    if (key==='recoveryReason') return lookup(['无','参照重建','采集时钟中断','回声匹配失效','处理失败','采集重开','长静音后恢复'],v);
    if (key.endsWith('Ms')) return value(v,' ms');
    if (key.endsWith('Pct')) return value(v,'%',2);
    if (key.endsWith('Kbps')) return value(v,' kbps');
    if (key.endsWith('MB')) return value(v,' MB');
    if (key.endsWith('GB')) return value(v,' GB');
  }
  if (key==='code' && Object.hasOwn(codes,v)) return codes[v]+' ('+v+')';
  if (key==='input' || key==='output') return v==='system' ? '跟随系统' : label(v);
  return ['phase','reason','route','outputRoute','status','permission','voiceMode','category','endpoint'].includes(key) ? String(label(String(v))) : String(v);
};
const details = item => Object.entries(item.data || {}).filter(([,v]) => v != null);
const describe = item => details(item).map(([k,v]) => lookup(names,k)+' '+field(k,v)).join(' · ');
const identity = item => [label(item.source),item.device,item.platform && label(item.platform)].filter(Boolean).join(' · ');
let token = '', snapshot = null, before = null, loading = false, requestNo = 0, focusNo = 0;
const remembered = () => { try { return sessionStorage.getItem(storageKey) || ''; } catch { return ''; } };
function saveSession(next) {
  token = next;
  try {
    if (token) sessionStorage.setItem(storageKey,token);
    else sessionStorage.removeItem(storageKey);
  } catch { /* An in-memory session is enough when storage is unavailable. */ }
}
function resetFilters() {
  before = null;
  $('device').replaceChildren(new Option('全部设备',''));
  $('query').value = $('level').value = '';
  $('period').value = '60';
}
function signedOut(reason='') {
  requestNo++; focusNo++; snapshot = null; loading = false;
  saveSession('');
  if ($('detail').open) $('detail').close();
  for (const id of ['facts','context','metrics','alerts','devices','counts','events','resources','liveCount',
      'chartScope','clock','reading','readingAt','range','extreme','incidentCount','page','notice']) $(id).replaceChildren();
  points=[]; cursor=-1; scale=null;
  plot.width=0;
  plot.removeAttribute('aria-label');
  plot.hidden=$('chartEmpty').hidden=$('clients').hidden=$('noDevices').hidden=$('resetDevice').hidden=true;
  $('newest').disabled=$('older').disabled=true;
  resetFilters();
  $('dashboard').hidden = $('session').hidden = true;
  $('login').hidden = false;
  $('code').value = '';
  $('loginError').textContent = reason;
  $('code').focus();
}
async function request(path, method = 'GET', body) {
  const abort = new AbortController();
  const timer = setTimeout(() => abort.abort(), 12000);
  try {
    const headers = {'Accept':'application/json'};
    if (path !== '/session' && token) headers.Authorization = 'Bearer '+token;
    if (body) headers['Content-Type'] = 'application/json';
    const response = await fetch(root+path,{
      method, headers, body: body ? JSON.stringify(body) : undefined, cache:'no-store',
      credentials:'omit', referrerPolicy:'no-referrer', redirect:'error', signal:abort.signal
    });
    if (!response.ok) throw response.status;
    return path === '/logout' ? null : await response.json();
  } finally { clearTimeout(timer); }
}
async function signIn(code) {
  $('enter').disabled = true;
  $('enter').textContent = '登录中…';
  $('loginError').textContent = $('code').value = '';
  try {
    const res = await request('/session','POST',{code});
    if (typeof res.token !== 'string' || !res.token) throw 401;
    saveSession(res.token);
    await load();
  } catch (err) {
    signedOut(err === 429 ? '尝试较多，请稍后再登录。' :
      [400,401,403].includes(err) ? '登录码无效或已使用，请在管理电脑重新获取。' : '暂时无法连接监控服务，请检查网络后重试。');
  } finally {
    $('enter').disabled = false;
    $('enter').textContent = '进入运行监控';
  }
}
function status(msg,style) {
  $('connection').textContent = msg;
  $('connection').className = 'dot '+style;
}
function metric(title,number,unit,note,css) {
  const box = el('div',null,'metric');
  const strong = el('strong',number,css);
  if (unit && number !== '—') strong.append(el('small',unit));
  box.append(el('span',title),strong,el('span',note));
  return box;
}
function overview(s) {
  const c = s.current || {};
  const fresh = finite(c.at) && Math.abs(s.now - c.at) < 45000;
  const state = c.mediaOk === false ? '转发异常' : c.apiOk === false ? '接口异常' :
    !fresh ? '等待采样' : c.mediaOk == null || c.apiOk == null ? '检测中' : '正常';
  const info = '接口 '+(c.apiOk == null ? '待测' : c.apiOk ? '正常' : '异常')+' · 语音 '+(c.mediaOk == null ? '待测' : c.mediaOk ? '正常':'异常');
  $('metrics').replaceChildren(
    metric('服务健康',state,'',info,'dot '+(state === '正常' ? 'good' : state.includes('异常') ? 'bad':'warn')),
    metric('实际通话',value(c.mediaSeats),'人',value(c.rooms)+' 个房间 · '+value(c.seats)+' 个席位'),
    metric('主机 CPU',value(c.cpuPct),'%','主机内存 '+value(c.ramPct,'%')),
    metric('数据盘可用',value(c.diskFreeGB),'GB','调度延迟 '+value(c.lagMs,' ms')),
    metric('近 10 秒请求失败',value(c.apiErrors),'/ '+value(c.apiRequests),'最慢请求 '+value(c.slowMs,' ms'),c.apiErrors>0?'bad':'')
  );
}
function supplemental(c){
  $('liveCount').textContent = value(c.online)+' 台在线';
  $('resources').replaceChildren(
    el('span','进程内存 '+value(c.memoryMB,' MB')+(finite(c.rssPct)?' · 容器限额的 '+value(c.rssPct,'%') :'')),
    el('span','主机上行 '+value(c.outKbps,' kbps')),
    el('span','下行 '+value(c.inKbps,' kbps'))
  );
}

const units = {
 p50Ms:['ms','中位数'],p95Ms:['ms','95% 高位值'],rttMs:['ms','峰值'], lossPct:['%','峰值'], jitterMs:['ms','峰值'],
 sendKbps:['kbps','平均'],recvKbps:['kbps','平均'],
 videoSendKbps:['kbps','平均'],videoRecvKbps:['kbps','平均'],viewers:['人','峰值'],videoFps:['帧/秒','平均'],videoDrops:['帧','峰值'],
 ramPct:['%','平均'],inKbps:['kbps','平均'],outKbps:['kbps','平均'],mediaSeats:['人','峰值'],cpuPct:['%','平均'],memoryMB:['MB','平均'], lagMs:['ms','峰值'],
 seats:['人','峰值'],slowMs:['ms','峰值'],apiErrors:['次','合计']
};
let points = [], cursor = -1, scale = null;
const plot = $('plot');
function renderChart() {
  if (!snapshot) return;
  const metric = $('metric').value;
  const [unit,stat] = units[metric];
  const client = ['rttMs','p50Ms','p95Ms','jitterMs','lossPct','sendKbps','recvKbps','viewers','videoSendKbps','videoRecvKbps','videoFps','videoDrops'].includes(metric);
  const scope = client ? ($('device').value || '全部设备') : '服务主机';
  const rows = snapshot.series.filter(row => finite(row.at)).slice().sort((a,b)=>a.at-b.at);
  points = rows.filter(row=>finite(row[metric]));
  $('chartScope').textContent = scope + ' · 各时间段'+stat;
  $('range').textContent = stamp(snapshot.from).slice(0,-3)+' 至 '+stamp(snapshot.to).slice(0,-3);
  $('chartEmpty').hidden = !!points.length;
  plot.hidden = !points.length;
  if (!points.length) {
    cursor = -1; scale = null;
    $('reading').textContent = '—';
    $('readingAt').textContent = $('extreme').textContent = '';
    blank($('chartEmpty'),'这段时间尚无采样',client ? '通话设备上报后显示曲线，可切换到主机指标。':'请稍后刷新或扩大时间范围。');
    return;
  }
  const max = Math.max(...points.map(p=>p[metric]));
  const first = Math.min(snapshot.from,rows[0].at);
  const last = Math.max(snapshot.to,rows[rows.length-1].at,first+1);
  const peak = Math.max(1,max*1.15);
  const step = Math.pow(10,Math.floor(Math.log10(peak)));
  let ceiling = Math.ceil(peak*2/step)*step/2;
  if (unit==='%' && max<=100) ceiling = Math.min(100,ceiling);
  const size = plot.getBoundingClientRect();
  if (size.width < 1) return;
  const dpr = Math.min(3,devicePixelRatio || 1);
  const width = size.width, height = size.height;
  plot.width = width*dpr; plot.height = height*dpr;
  const ctx = plot.getContext('2d');
  ctx.scale(dpr,dpr);
  ctx.font = '12px "Segoe UI",sans-serif';
  const left = Math.max(34,Math.ceil(ctx.measureText(String(ceiling)).width)+12);
  const right = width-12, top = 12, bottom = height-26;
  const x = t => left+(t-first)/(last-first)*(right-left);
  const y = v => bottom-v/ceiling*(bottom-top);
  scale = {left,right,first,last};
  const tone = client ? '#76e4d0' : '#b6beff';
  const line = (x0,y0,x1,y1,color) => {
    ctx.strokeStyle = color; ctx.beginPath(); ctx.moveTo(x0,y0); ctx.lineTo(x1,y1); ctx.stroke();
  };
  ctx.fillStyle='#99aec9'; ctx.textAlign='right';
  for (let i=0;i<=4;i++) {
    const v=i*ceiling/4;
    line(left,y(v),right,y(v),'#2b3a51');
    ctx.fillText(value(v,'',3),left-9,y(v)+4);
  }
  const ticks = width<400 ? 2 : width<600 ? 3 : 5;
  for (let i=0;i<=ticks;i++) {
    const t=first+(last-first)*i/ticks;
    const label=last-first>3*86400000 ? stamp(t).slice(0,5) : stamp(t).slice(6,11);
    ctx.textAlign = i===0?'left':i===ticks?'right':'center';
    ctx.fillText(label,x(t),height-3);
  }
  const gradient = ctx.createLinearGradient(0,top,0,bottom);
  gradient.addColorStop(0,tone+'49'); gradient.addColorStop(1,tone+'00');
  // Match the query's time buckets. Sparse data must not make a long outage look continuous.
  const maxGap = Math.max(10000,Math.ceil((snapshot.to-snapshot.from)/120/10000)*10000)*1.5;
  let path = [];
  const draw = () => {
    if (!path.length) return;
    if (path.length===1) {
      ctx.fillStyle=tone;ctx.beginPath();ctx.arc(x(path[0].at),y(path[0][metric]),2.8,0,Math.PI*2);ctx.fill();
    } else {
      ctx.beginPath();
      for (const p of path) ctx.lineTo(x(p.at),y(p[metric]));
      ctx.strokeStyle=tone;ctx.lineWidth=2;ctx.lineJoin='round';ctx.stroke();
      ctx.lineTo(x(path[path.length-1].at),bottom);ctx.lineTo(x(path[0].at),bottom);
      ctx.fillStyle=gradient;ctx.fill();
    }
    path=[];
  };
  for (const p of rows) {
    if (!finite(p[metric]) || (path.length && p.at-path[path.length-1].at>maxGap)) draw();
    if (finite(p[metric])) path.push(p);
  }
  draw();
  const point = points[cursor] || points[points.length-1];
  const px=x(point.at), py=y(point[metric]);
  if (points[cursor]) {
    ctx.setLineDash([3,4]);ctx.lineWidth=1;line(px,top,px,bottom,tone+'af');ctx.setLineDash([]);
  }
  ctx.beginPath();ctx.arc(px,py,4,0,Math.PI*2);ctx.fillStyle='#121d2f';ctx.fill();ctx.strokeStyle=tone;ctx.lineWidth=2;ctx.stroke();
  $('reading').textContent=value(point[metric],' '+unit,2);
  $('reading').className=client?'good':'server';
  $('readingAt').textContent=(points[cursor]?'选中 ':'最近采样 ')+stamp(point.at);
  $('extreme').textContent='最高 '+value(max,' '+unit,2);
  plot.setAttribute('aria-label',$('metric').selectedOptions[0].text+'，'+$('readingAt').textContent+'，'+$('reading').textContent+'。使用左右键浏览采样。');
}
function inspectPoint(evt) {
  if (!scale || !points.length) return;
  const px = evt.clientX-plot.getBoundingClientRect().left;
  const t = scale.first+(px-scale.left)/(scale.right-scale.left)*(scale.last-scale.first);
  const next = points.reduce((prev,p,i)=> Math.abs(p.at-t)<Math.abs(points[prev].at-t)?i:prev,0);
  if (cursor!==next) {cursor=next;renderChart();}
}
plot.addEventListener('pointermove',inspectPoint);
plot.addEventListener('pointerdown',inspectPoint);
plot.addEventListener('pointerleave',e=>{if(e.pointerType==='mouse'){cursor=-1;renderChart();}});
plot.addEventListener('keydown',e=>{
  if (!['ArrowLeft','ArrowRight'].includes(e.key)) return;
  e.preventDefault();
  const at=cursor<0?points.length-1:cursor;
  cursor=Math.min(points.length-1,Math.max(0,at+(e.key==='ArrowLeft'?-1:1)));
  renderChart();
});
window.addEventListener('resize',renderChart);
$('metric').addEventListener('change',()=>{ cursor=-1;renderChart(); });
function deviceList(s) {
  const chosen = $('device').value;
  const ids = new Set(s.devices.map(d=>d.device));
  if (chosen) ids.add(chosen);
  $('device').replaceChildren(new Option('全部设备',''),...Array.from(ids,id=>new Option('设备 '+id,id)));
  $('device').value = chosen;
  $('resetDevice').hidden = !chosen;
  $('clients').hidden = !s.devices.length;
  $('noDevices').hidden = !!s.devices.length;
  if (!s.devices.length) blank($('noDevices'),'没有设备上报','客户端更新到 0.3.9 并开启诊断同步后，这里会显示设备。');
  $('devices').replaceChildren(...s.devices.map(item=>{
    const tr = el('tr',null,chosen===item.device?'selected':'');
    const td = el('td'), link=el('button',item.device);
    link.type='button';
    link.setAttribute('aria-label','筛选设备 '+item.device);
    link.addEventListener('click',()=>setDevice(item.device));
    td.append(link,el('small',item.user ? '账号 '+item.user : '—'));
    const version=el('td',label(item.platform));
    version.append(el('small',item.version || '—'));
    const state = el('td');
    state.append(el('span',item.online?'在线':'离线',item.online?'dot good':'dot muted'),el('small',[item.phase,item.route].filter(Boolean).map(label).join(' · ')||'—'));
    tr.append(td,version,state);
    const columns=[
      ['延迟',value(item.rttMs,' ms')],['抖动',value(item.jitterMs,' ms')],['丢包',value(item.lossPct,'%',2)],
      ['收发',value(item.sendKbps)+' / '+value(item.recvKbps)+' kbps'],['上报',item.online ? stamp(item.at).slice(6) : stamp(item.at)]
    ];
    for(const [key,raw] of columns){
      const cell=el('td',raw||'—','num');
      cell.dataset.label=key;
      if (key==='上报') cell.title=stamp(item.at);
      tr.append(cell);
    }
    return tr;
  }));
}
function entry(item, compact=false, current=false) {
  const row=el('button',null,'entry'+(current?' current':''));
  row.type='button';
  const when=el('div',null,'when');
  const date=stamp(item.at,true);
  when.append(el('time',date.slice(6)),el('small',date.slice(0,5)));
  const summary=el('div');
  const title=lookup(kinds,item.kind);
  summary.append(el('b',title),el('small',compact ? identity(item) : item.kind));
  row.append(when);
  if (compact) {
    const d=item.data || {};
    const phase=d.phase || d.reason || (d.code && lookup(codes,d.code));
    const hint=d.point ? field('point',d.point)+' · '+d.count+' 人'+(d.point==='recovery' ? ' · '+field('recoveryReason',d.recoveryReason) : '') :
      item.kind==='media.gap' && finite(d.durationMs) ? value(d.durationMs/1000,' 秒',3) :
      item.kind==='voice.quality' ? [value(d.rttMs,' ms'),value(d.lossPct,'% 丢包',2)].filter(t=>t!=='—').join(' · ') : label(phase);
    if (hint && hint!=='—') summary.firstChild.textContent+=' · '+hint;
    when.append(levelTag(item));
    row.append(summary);
  } else {
    const body=el('div');
    body.append(el('small',describe(item)||'—'));
    row.append(levelTag(item),summary,body,el('span',identity(item)));
  }
  row.title=describe(item);
  row.addEventListener('click',()=>showEvent(item));
  if (current) row.setAttribute('aria-current','true');
  return row;
}
function renderRows() {
  if (!snapshot) return;
  const needle=$('query').value.trim().toLowerCase();
  const rows=snapshot.events.filter(item=> !needle || [item.kind,lookup(kinds,item.kind),identity(item),item.user,item.version,describe(item),...details(item).flat()].join(' ').toLowerCase().includes(needle));
  $('events').replaceChildren(...rows.map(item=>entry(item)));
  if (!rows.length) {
    const note=el('div',null,'blank');
    blank(note,needle?'本页没有匹配记录':'没有符合筛选的事件','可以切换时间范围或重置筛选。');
    $('events').append(note);
  }
  $('page').textContent='本页 '+rows.length+' 条';
  $('newest').disabled=!before;
  $('older').disabled=!snapshot.nextBefore;
}
function drawDashboard(s) {
  overview(s); supplemental(s.current || {}); deviceList(s); renderChart();
  $('clock').textContent='北京时间 '+stamp(s.now)+' 更新'+(before?' · 查阅历史中':'');
  $('alerts').replaceChildren(...s.incidents.map(item=>entry(item,true)));
  if (!s.incidents.length) {
    const note=el('div',null,'blank');
    blank(note,'暂无重点故障','当前范围内没有收到重点故障记录。');
    $('alerts').append(note);
  }
  $('incidentCount').textContent=(s.stats.incidents>s.incidents.length?'最近 '+s.incidents.length+' / ':'')+value(s.stats.incidents)+' 条';
  $('incidentCount').className='tag '+(s.stats.incidents?'bad':'');
  $('counts').replaceChildren(badge(value(s.stats.events)+' 条事件'),badge(value(s.stats.errors)+' 错误','bad'),badge(value(s.stats.warnings)+' 警告','warn'));
  renderRows();
}

function drawContext(item, rows) {
  const ordered=[...rows];
  if (!ordered.some(e=>e.id===item.id)) ordered.push(item);
  ordered.sort((a,b)=>a.at-b.at || a.id-b.id);
  const nodes=ordered.map(event=>{
    const row=entry(event,true,event.id===item.id);
    const delta=(event.at-item.at)/1000;
    const time=delta===0 ? (event.id===item.id?'当前事件':'同时') : value(Math.abs(delta),' 秒',3)+(delta<0?'前':'后');
    row.firstChild.append(el('small',time));
    row.children[1].append(el('small',describe(event)));
    return row;
  });
  const context=$('context');
  context.replaceChildren(...nodes);
  const current=context.querySelector('.current');
  if (current) context.scrollTop=current.offsetTop - (context.clientHeight-current.offsetHeight)/2;
}
async function showEvent(item) {
  const ticket=++focusNo;
  const modal=$('detail');
  const heading=el('div',null,'tags');
  heading.append(levelTag(item),el('small',item.kind));
  if (item.incident) heading.append(badge('重点故障','bad'));
  const dl=el('dl');
  const facts=[
    ['发生时间',stamp(item.at,true)],['收到时间',stamp(item.receivedAt,true)],
    ['来源',identity(item)],['账号 / 版本',[item.user,item.version].filter(Boolean).join(' · ')||'—'],
    ...details(item).map(([key,v])=>[lookup(names,key),field(key,v)])
  ];
  for(const [name,raw] of facts){
    const pair=el('div');
    pair.append(el('dt',name),el('dd',raw));
    dl.append(pair);
  }
  $('facts').replaceChildren(heading,el('h2',lookup(kinds,item.kind)));
  if (item.kind==='media.gap') {
    $('facts').append(el('p','同一段语音中断，发送和接收两边都可能记录。请对照发生时间、房间和时长，不要把两条记录的时长相加。','muted'));
  }
  $('facts').append(dl);
  $('contextTitle').textContent='前后两分钟 · 全部来源';
  $('context').replaceChildren(el('div','正在读取关联事件…','blank'));
  if (!modal.open) modal.showModal();
  modal.scrollTop=0;
  try{
    const data=await request('/data?focus='+encodeURIComponent(item.id));
    if (ticket!==focusNo || !modal.open) return;
    if (data.focus!==item.id) {
      const note=el('div',null,'blank');
      blank(note,'关联记录已不可用','请刷新查看最新数据。');
      $('context').replaceChildren(note);
      return;
    }
    $('contextTitle').textContent='前后两分钟 · 全部来源'+(data.stats?.events>data.events.length?' · 前后各取最近 100 条，共显示 '+data.events.length+' / '+data.stats.events+' 条':'');
    drawContext(item,data.events);
  } catch(err){
    if (ticket!==focusNo || !modal.open) return;
    if(err===401 || err===403) return signedOut('登录已过期，请重新获取临时登录码。');
    const note=el('div',null,'blank');
    blank(note,'无法读取关联事件','请检查网络后重试。');
    const retry=el('button','重试');
    retry.addEventListener('click',()=>showEvent(item));
    note.append(retry);
    $('context').replaceChildren(note);
  }
}
async function load() {
  if (!token) return;
  const ticket=++requestNo;
  const params = new URLSearchParams({minutes:$('period').value});
  for (const id of ['device','level']) if ($(id).value) params.set(id,$(id).value);
  if (before) {
    params.set('before',String(before.at));
    if (before.id) params.set('beforeId',String(before.id));
  }
  loading=true;
  $('refresh').disabled = true;
  try {
    const data=await request('/data?'+params);
    if (ticket!==requestNo) return;
    $('login').hidden=true;
    $('dashboard').hidden=$('session').hidden=false;
    $('notice').hidden=true;
    snapshot=data;
    cursor=-1;
    drawDashboard(data);
    status('监控已连接','good');
  } catch(err) {
    if (ticket!==requestNo) return;
    if (err===401 || err===403) return signedOut('登录已过期，请重新获取临时登录码。');
    $('login').hidden=true;
    $('dashboard').hidden=$('session').hidden=false;
    status('刷新失败','warn');
    $('notice').hidden=false;
    $('notice').textContent=(err===429 ? '请求过于频繁，请稍后再刷新。' : '暂时连接不上监控服务。')+
      (snapshot ? '下方保留上次成功读取的快照，筛选条件和实时状态可能已变化。' : '尚未获取到监控数据，请稍后重试。');
    if (!snapshot) $('clock').textContent='等待首次更新';
  } finally {
    if (ticket===requestNo) {
      $('refresh').disabled=false;
      loading=false;
    }
  }
}
function setDevice(id) {
  $('device').value=id;
  before=null;
  load();
  $('summary').scrollIntoView({block:'start'});
}
$('login').addEventListener('submit',e=>{ e.preventDefault(); signIn($('code').value.trim()); });
$('logout').addEventListener('click',()=>{
  request('/logout','POST',{}).catch(()=>{
    if(!token) $('loginError').textContent='已退出本机，服务器暂时未确认注销。';
  });
  signedOut();
});
$('detail').addEventListener('close',()=>{ focusNo++; $('context').replaceChildren(); $('facts').replaceChildren(); });
$('close').addEventListener('click',()=>$('detail').close());
$('resetDevice').addEventListener('click',()=>setDevice(''));
$('reset').addEventListener('click',()=>{resetFilters();load();});
$('refresh').addEventListener('click',load);
$('older').addEventListener('click',()=>{
  if(snapshot?.nextBefore){
    before={at:snapshot.nextBefore,id:snapshot.events.at(-1)?.id};
    load();
    $('timeline').scrollIntoView();
  }
});
$('newest').addEventListener('click',()=>{before=null;load();$('timeline').scrollIntoView();});
$('query').addEventListener('input',renderRows);
for(const id of ['device','period','level']) $(id).addEventListener('change',()=>{before=null;load();});
function refreshIfLive(){
  if (token && !loading && !before && !$('detail').open && !document.hidden && $('auto').checked) load();
}
$('auto').addEventListener('change',refreshIfLive);
document.addEventListener('visibilitychange',refreshIfLive);
setInterval(refreshIfLive,10000);
function start() {
  const code = new URLSearchParams(location.hash.slice(1)).get('code');
  if (location.hash) history.replaceState(null,'',location.pathname);
  if (code) {
    saveSession('');
    $('login').hidden=false;
    signIn(code);
  } else {
    token=remembered();
    if (token) load(); else signedOut();
  }
}
start();
</script></body></html>`;
}
