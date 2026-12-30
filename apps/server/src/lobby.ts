import { mkdirSync } from 'node:fs';
import type http from 'node:http';
import { dirname } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import type { ServerConfig } from './config.js';
import { Errors } from './errors.js';
import { extractBearerToken, readJsonBody, sendJson } from './http-utils.js';
import { IdentityService } from './identity-service.js';
import type { RequestEndpointContext, RoomService } from './room-service.js';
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
  private readonly db: DatabaseSync;
  private readonly identities: IdentityService;
  private readonly spaces: SpaceService;
  private readonly attempts: SlidingWindowRateLimiter;

  constructor(private readonly config: ServerConfig, rooms: RoomService, now?: () => number) {
    if (config.identityDb !== ':memory:') mkdirSync(dirname(config.identityDb), { recursive: true });
    this.db = new DatabaseSync(config.identityDb);
    this.identities = new IdentityService(this.db, config.providers, now);
    this.spaces = new SpaceService(this.db, rooms, config);
    this.attempts = new SlidingWindowRateLimiter(config.joinRateLimitWindowMs, config.joinRateLimitMaxAttempts);
  }

  close(): void { this.db.close(); }

  async handle(req: http.IncomingMessage, res: http.ServerResponse, url: URL, ctx: RequestEndpointContext): Promise<void> {
    const path = url.pathname.slice('/api/v1'.length);
    const post = req.method === 'POST';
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
      return sendJson(res, 200, {
        service: 'tuomeng-server', providers: this.config.providers.map(p => p.name),
        ...(this.config.publicBaseUrl ? { inviteBaseUrl: this.config.publicBaseUrl } : {}),
        local, ...(local && this.config.betaPasscode ? { beta: true } : {}),
        createSecretRequired: Boolean(this.config.roomCreateSecret),
      });
    }
    if (post && ['/auth/local', '/auth/start', '/spaces', '/spaces/join'].includes(path)) {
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
      if (this.config.betaPasscode && (typeof betaCode !== 'string' ||
          !timingSafeStringEqual(betaCode.trim(), this.config.betaPasscode))) {
        throw Errors.unauthorized('请填写正确的内测邀请码');
      }
      return sendJson(res, 201, this.identities.local(nickname));
    }

    const token = extractBearerToken(req);
    const actor = this.identities.authenticate(token);
    if (post && path === '/auth/logout') {
      this.identities.logout(token);
      return sendJson(res, 200, { ok: true });
    }
    if (post && path === '/auth/profile') {
      const user = this.identities.rename(actor.id, (await readJsonBody(req)).nickname);
      return sendJson(res, 200, { user });
    }
    if (req.method === 'GET' && path === '/spaces') {
      return sendJson(res, 200, { user: actor, spaces: this.spaces.list(actor) });
    }
    if (post && path === '/spaces') {
      const secret = req.headers['x-create-secret'];
      const name = (await readJsonBody(req)).name;
      return sendJson(res, 201, this.spaces.create(actor, name, typeof secret === 'string' ? secret : undefined));
    }
    if (post && path === '/spaces/join') {
      return sendJson(res, 200, this.spaces.join(actor, (await readJsonBody(req)).inviteCode));
    }
    const action = /^\/spaces\/([a-f0-9-]+)\/(voice|rotate|leave)$/.exec(path);
    if (post && action) {
      const id = action[1]!;
      if (action[2] === 'voice') return sendJson(res, 200, await this.spaces.voice(actor, id, ctx));
      if (action[2] === 'rotate') return sendJson(res, 200, this.spaces.rotate(actor, id));
      this.spaces.leave(actor, id);
      return sendJson(res, 200, { ok: true });
    }
    throw Errors.roomNotFound('未找到对应的操作');
  }
}
