import { SpaceEvents } from './space-events.js';
import { VoiceGateway } from './voice-gateway.js';
import { bindVoicePersistence } from './voice-persistence.js';
import { Monitor } from './monitor.js';
import type { LiveKitGateway } from './livekit.js';
import { alias } from './monitor-access.js';
import { mkdirSync } from 'node:fs';
import type http from 'node:http';
import { dirname } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { Avatars, type AvatarTarget } from './avatars.js';
import type { ServerConfig } from './config.js';
import { Errors } from './errors.js';
import { extractBearerToken, readJsonBody, sendJson } from './http-utils.js';
import { IdentityService } from './identity-service.js';
import { voiceContext, type RequestEndpointContext, type RoomService } from './room-service.js';
import { SlidingWindowRateLimiter, timingSafeStringEqual } from './security.js';
import { SpaceService } from './space-service.js';

// The browser receives a fixed result page. Only the initiating application
// can collect a device session, with its independent single-use poll token.
function loginPage(res: http.ServerResponse, success: boolean): void {
  res.writeHead(success ? 200 : 400, {
    'Content-Type': 'text/html; charset=utf-8',
    'Cache-Control': 'no-store',
    'Content-Security-Policy': "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'",
    'Referrer-Policy': 'no-referrer',
  });
  res.end(`<!doctype html><html lang="zh-CN"><meta name="viewport" content="width=device-width, initial-scale=1">
    <title>托梦 · 登录</title><body style="margin:12vh 8%;background:#0b1120;color:#edf6ff;font:18px system-ui">
    <b style="color:#6ee7b7">托梦 · DreamLink</b>
    <h2>${success ? '授权成功' : '这次授权没有完成'}</h2>
    <p>${success ? '请回到托梦，继续加入或创建服务器。' : '请回到托梦重新发起登录。'}</p></body></html>`);
}

export class Lobby {
  private readonly gateway: VoiceGateway;
  private readonly db: DatabaseSync;
  private readonly events = new SpaceEvents();
  private readonly uploadCleanup: NodeJS.Timeout;
  private readonly presence: NodeJS.Timeout;
  private readonly identities: IdentityService;
  private readonly spaces: SpaceService;
  private readonly avatars: Avatars;
  private readonly attempts: SlidingWindowRateLimiter;
  private readonly deviceRequests = new SlidingWindowRateLimiter(60000, 180);

  readonly monitor: Monitor;

  constructor(private readonly config: ServerConfig, private readonly rooms: RoomService, livekit: LiveKitGateway, now?: () => number) {
    this.gateway = new VoiceGateway(config.publicBaseUrl);
    if (config.identityDb !== ':memory:') mkdirSync(dirname(config.identityDb), { recursive: true });
    this.db = new DatabaseSync(config.identityDb);
    this.db.exec('PRAGMA busy_timeout=5000; PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;');
    this.identities = new IdentityService(this.db, config.providers, now);
    this.spaces = new SpaceService(this.db, rooms, config);
    bindVoicePersistence(this.db,rooms,this.spaces);
    const save=rooms.onVoiceChange;
    rooms.onVoiceChange=(current)=>{save?.(current);this.events.notify();};
    this.monitor = new Monitor(config, rooms, livekit);
    this.avatars = new Avatars(this.db);
    this.presence = setInterval(()=>void Promise.all([rooms.checkPresence(),this.spaces.expireLimits()]).catch(()=>console.warn('voice.presence.failed')),10_000).unref();
    this.uploadCleanup = setInterval(() => {
      void this.spaces.chat.expireUploads().catch(() => console.warn('chat.upload_cleanup.failed'));
    }, 5 * 60_000).unref();
    this.attempts = new SlidingWindowRateLimiter(config.joinRateLimitWindowMs, config.joinRateLimitMaxAttempts);
  }

  close(): void { this.events.close(); clearInterval(this.uploadCleanup); clearInterval(this.presence); this.rooms.close(); this.monitor.close(); this.db.close(); }

  // Allow friends on one Wi-Fi to share a coarse request budget while
  // preserving the configured threshold for failed sign-in attempts.
  private countFailedLogin<T>(path: string, ip: string, login: () => T): T {
    const key = path + ':' + ip;
    const limit = this.attempts.checkAndConsume(key, Date.now(), false);
    if (!limit.allowed) throw Errors.rateLimited(limit.retryAfterSeconds);
    try { return login(); }
    catch (error) {
      this.attempts.checkAndConsume(key);
      throw error;
    }
  }

  async handle(req: http.IncomingMessage, res: http.ServerResponse, url: URL, ctx: RequestEndpointContext): Promise<void> {
    const path = url.pathname.slice('/api/v1'.length);
    const post = req.method === 'POST';
    if (post && ['/auth/logout', '/auth/poll', '/auth/device', '/auth/local', '/auth/renew'].includes(path)) {
      const r = this.deviceRequests.checkAndConsume(path + ':' + ctx.clientIp);
      if (!r.allowed) throw Errors.rateLimited(r.retryAfterSeconds);
    }
    if (path === '/monitor' || (path.startsWith('/monitor/') && path !== '/monitor/code')) {
      return this.monitor.handle(req, res, url, path, ctx.clientIp);
    }
    const callback = /^\/auth\/callback\/(qq|wechat)$/.exec(path);
    if (req.method === 'GET' && callback) {
      const provider = callback[1]!;
      const state = url.searchParams.get('state') ?? '';
      const code = url.searchParams.get('code');
      try {
        if (!code || url.searchParams.has('error')) {
          this.identities.cancel(provider, state);
          return loginPage(res, false);
        }
        await this.identities.complete(provider, state, code);
        return loginPage(res, true);
      } catch {
        return loginPage(res, false);
      }
    }
    // Official sign-in always supersedes guest or invitation-only sign-in.
    const local = this.config.providers.length === 0 &&
      (this.config.devMode || Boolean(this.config.betaPasscode));
    if (req.method === 'GET' && path === '/auth/options') {
      if (req.headers['x-tuomeng-route'] === '1') {
        const address = await this.gateway.get();
        if (address) res.setHeader('X-TuoMeng-Gateway', address);
      }
      return sendJson(res, 200, {
        service: 'tuomeng-server', providers: this.config.providers.map(p => p.name),
        ...(this.config.publicBaseUrl ? { inviteBaseUrl: this.config.publicBaseUrl } : {}),
        local, ...(local && this.config.betaPasscode ? { beta: true } : {}),
        ...(local ? { deviceLogin: true } : {}),
        createSecretRequired: Boolean(this.config.roomCreateSecret),
      });
    }
    if (post && ['/auth/start', '/auth/recover'].includes(path)) {
      const limit = this.attempts.checkAndConsume(path + ':' + ctx.clientIp);
      if (!limit.allowed) throw Errors.rateLimited(limit.retryAfterSeconds);
    }
    if (post && path === '/auth/start') {
      return sendJson(res, 200, this.identities.start((await readJsonBody(req)).provider));
    }
    if (post && path === '/auth/poll') {
      const result = this.identities.poll((await readJsonBody(req)).pollToken);
      return sendJson(res, result ? 200 : 202, result ?? { pending: true });
    }
    if (post && path === '/auth/local') {
      if (!local) throw Errors.unauthorized('当前服务不支持本地试用');
      const { nickname, betaCode } = await readJsonBody(req);
      const login = this.countFailedLogin(path, ctx.clientIp, () => {
        if (this.config.betaPasscode && (typeof betaCode !== 'string' ||
            !timingSafeStringEqual(betaCode.trim(), this.config.betaPasscode))) {
          throw Errors.unauthorized('请填写正确的内测邀请码');
        }
        return this.identities.local(nickname);
      });
      return sendJson(res, 201, login);
    }

    if (post && local && path === '/auth/recover') {
      return sendJson(res, 200, this.identities.recover((await readJsonBody(req)).recoveryCode));
    }
    const token = extractBearerToken(req);
    if (post && path === '/auth/logout') {
      this.identities.logout(token);
      return sendJson(res, 200, { ok: true });
    }
    if (post && local && path === '/auth/device') {
      return sendJson(res, 200, this.identities.remember(token));
    }
    if (post && local && path === '/auth/renew') {
      return sendJson(res, 200, this.countFailedLogin(path, ctx.clientIp, () => this.identities.renew(token)));
    }
    const actor = this.identities.authenticate(token);
    if (post && ['/auth/recovery', '/spaces', '/spaces/join'].includes(path)) {
      const limit = this.attempts.checkAndConsume(path + ':' + actor.id);
      if (!limit.allowed) throw Errors.rateLimited(limit.retryAfterSeconds);
    }
    if (post && local && path === '/auth/recovery') {
      return sendJson(res, 200, this.identities.rotateRecovery(token));
    }
    if(post && (path.startsWith('/spaces/') || path==='/auth/profile' || path.startsWith('/auth/avatar'))) {
      res.once('finish',()=>{
        if(res.statusCode!==200 && res.statusCode!==201)return;
        const [, , id, what, channel, route]=path.split('/');
        if(what==='channels' && channel && route){
          if(res.statusCode===201 || (route==='messages' && path.split('/')[6]))this.events.notify(id,channel);
        }
        else this.events.notify(id==='join'||path.startsWith('/auth/')?undefined:id);
      });
    }
    this.monitor.tag(req,{user:alias(actor.id)});
    if (post && (path === '/diagnostics' || path === '/monitor/code')) {
      return this.monitor.ingest(req,res,path,actor.id,()=>this.identities.authenticate(token).id);
    }
    if(path==='/auth/sessions' && (req.method==='GET'||post)){
      const remove=post?(await readJsonBody(req)).remove:undefined;
      const sessions=this.identities.sessions(token,remove);
      if(remove!==undefined) await this.rooms.revokeAccountVoice(actor.id);
      return sendJson(res,200,sessions);
    }
    if (post && path === '/auth/profile') {
      const { nickname } = await readJsonBody(req);
      const user = this.identities.rename(this.identities.authenticate(token).id, nickname);
      this.rooms.renameSpaceMember(user.id, user.nickname);
      return sendJson(res, 200, { user });
    }
    const avatar = /^\/(?:auth|spaces\/([a-f0-9-]+)(?:\/members\/([a-zA-Z0-9._-]{1,128}))?)\/avatar(\/clear)?$/.exec(path);
    if (avatar && (post || (req.method === 'GET' && !avatar[3]))) {
      const [, spaceId, memberId, clear] = avatar;
      const target: AvatarTarget = spaceId && !memberId
        ? { kind: 'space', id: spaceId } : { kind: 'user', id: memberId ?? actor.id };
      const authorize = () => {
        const current = this.identities.authenticate(token);
        if (current.id !== actor.id) throw Errors.unauthorized();
        if (spaceId) this.spaces.authorizeAvatar(current, spaceId, memberId, post);
      };
      if (post) {
        const result = await this.avatars.change(actor.id, target, req, !!clear, authorize);
        return sendJson(res, 200, result);
      }
      authorize();
      const data = this.avatars.read(target, url.searchParams.get('v'));
      res.writeHead(200, {
        'Content-Type': 'image/webp',
        'Content-Length': String(data.byteLength),
        'Cache-Control': 'private, no-store',
        'X-Content-Type-Options': 'nosniff',
      });
      res.end(data);
      return;
    }
    if (req.method === 'GET' && path === '/spaces') {
      return sendJson(res, 200, { user: actor, spaces: this.spaces.list(actor), ...(this.monitor.allowed(actor.id) ? { monitor:true } : {}) });
    }
    if (post && path === '/spaces') {
      const secret = req.headers['x-create-secret'];
      const { name, password } = await readJsonBody(req);
      return sendJson(res, 201, await this.spaces.createWithPassword(this.identities.authenticate(token), name,
        typeof secret === 'string' ? secret : undefined, password));
    }
    if (post && path === '/spaces/join') {
      const { inviteCode, password } = await readJsonBody(req);
      return sendJson(res, 200, await this.spaces.joinWithPassword(this.identities.authenticate(token), inviteCode, password));
    }
    const subscription=/^\/spaces\/([a-f0-9-]+)\/events$/.exec(path);
    if(subscription && req.method==='GET') {
      const id=subscription[1]!;
      return this.events.open({res,account:actor.id,space:id,
        check:channel=> this.spaces.canObserve(this.identities.authenticate(token),id,channel)});
    }
    const details = /^\/spaces\/([a-f0-9-]+)$/.exec(path);
    if (req.method === 'GET' && details) {
      return sendJson(res, 200, this.spaces.details(actor, details[1]!));
    }
    const audit = /^\/spaces\/([a-f0-9-]+)\/audit$/.exec(path);
    if (req.method==='GET' && audit) return sendJson(res,200,this.spaces.audit(actor,audit[1]!));
    const chat = /^\/spaces\/([a-f0-9-]+)\/channels\/(default|[a-f0-9-]+)\/(messages|files|transfers|seen)(?:\/([a-f0-9-]+))?$/.exec(path);
    if (chat) {
      const id = chat[1]!;
      const channelId = chat[2]!;
      const fileId = chat[4];
      const service = this.spaces.chat;
      if (post && chat[3]==='seen' && !fileId) {
        const {cursor}=await readJsonBody(req);
        return sendJson(res,200,service.seen(this.identities.authenticate(token),id,channelId,cursor));
      }
      if (chat[3] === 'messages' && !fileId) {
        if(req.method==='GET' && this.spaces.voiceOnly(actor,id,channelId)){
          // Older clients stop polling on a missing history endpoint.
          throw Errors.roomNotFound('语音频道没有消息记录，请更新客户端');
        }
        if (req.method === 'GET') return sendJson(res, 200, service.history(actor, id, channelId, url.searchParams));
        if (post) {
          const { text,replyTo,search } = await readJsonBody(req, 512 * 1024);
          const writer=this.identities.authenticate(token);
          if(search!==undefined)return sendJson(res,200,await service.search(()=>this.identities.authenticate(token),id,channelId,search));
          return sendJson(res, 201, service.post(writer, id, channelId, text, replyTo));
        }
      }
      if (chat[3]==='messages' && fileId && post) {
        const body=await readJsonBody(req,512*1024);
        return sendJson(res,200,service.change(this.identities.authenticate(token),id,channelId,Number(fileId),body));
      }
      if (chat[3]==='transfers' && fileId && req.method==='GET')return sendJson(res,200,service.status(actor,id,channelId,fileId));
      if (chat[3] === 'transfers' && req.method === 'DELETE' && fileId) {
        service.cancel(actor,id,channelId,fileId);
        return sendJson(res,200,{cancelled:true});
      }
      if (chat[3] === 'transfers' && post && !fileId) {
        const result = await service.receive(() => this.identities.authenticate(token), id, channelId, req);
        return sendJson(res, 'uploadId' in result ? 202 : 201, result);
      }
      if (chat[3] === 'files') {
        if (post && !fileId) {
          const message = await service.upload(() => this.identities.authenticate(token), id, channelId, req);
          return sendJson(res, 201, message);
        }
        if (req.method === 'GET' && fileId) {
          if(url.searchParams.get('preview')==='1')return service.preview(res,()=>this.identities.authenticate(token),id,channelId,fileId);
          return service.sendFile(res, () => this.identities.authenticate(token), id, channelId, fileId);
        }
      }
    }
    const action = /^\/spaces\/([a-f0-9-]+)\/(voice|rotate|leave|channels|members|settings|delete)$/.exec(path);
    if (post && action) {
      const id = action[1]!;
      const body = await readJsonBody(req);
      const current = this.identities.authenticate(token);
      if (action[2] === 'settings') return sendJson(res, 200, await this.spaces.settings(current, id, body));
      if (action[2] === 'delete') return sendJson(res, 200, await this.spaces.deleteSpace(current, id, body.confirmName));
      if (action[2] === 'voice') {
        const joined = await this.spaces.voice(current, id, voiceContext(ctx, body.deviceKind), body.channelId,
          { expectedParticipantId: body.expectedParticipantId, moved: body.moved });
        this.monitor.tag(req,{room:alias(joined.roomId),participant:alias(joined.participantId),hostMuted:joined.isHostMuted});
        return sendJson(res,200,joined);
      }
      if (action[2] === 'channels') return sendJson(res, 200, await this.spaces.changeChannel(current, id, body));
      if (action[2] === 'members') return sendJson(res, 200, await this.spaces.changeMember(current, id, body));
      if (action[2] === 'rotate') return sendJson(res, 200, this.spaces.rotate(current, id));
      this.spaces.leave(current, id);
      return sendJson(res, 200, { ok: true });
    }
    throw Errors.roomNotFound('未找到对应的操作');
  }
}
