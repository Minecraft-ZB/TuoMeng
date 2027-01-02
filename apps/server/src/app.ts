import { alias } from './monitor-access.js';
import http from 'node:http';
import { Lobby } from './lobby.js';
import type { ServerConfig } from './config.js';
import { Errors, isAppError } from './errors.js';
import {
  extractBearerToken,
  readJsonBody,
  resolveRequestEndpoints,
  sendJson,
} from './http-utils.js';
import { LiveKitServiceGateway, type LiveKitGateway } from './livekit.js';
import { RoomService, voiceContext } from './room-service.js';
import { handleUpdatesDownload, handleUpdatesManifest } from './updates.js';

export interface TuoMengAppOptions {
  livekit?: LiveKitGateway;
  nowProvider?: () => number;
}

export interface TuoMengApp {
  server: http.Server;
  roomService: RoomService;
  livekit: LiveKitGateway;
  config: ServerConfig;
}

const ROOM_ID_RE = /^rm_[a-f0-9]{8,64}$/;

function parseRoomActionPath(pathname: string): { roomId: string; action: string } | null {
  const match = /^\/api\/v1\/rooms\/([^/]+)\/(.+)$/.exec(pathname);
  if (!match || !match[1] || !match[2]) {
    return null;
  }
  const roomId = match[1];
  const action = match[2];
  if (!ROOM_ID_RE.test(roomId)) {
    throw Errors.roomNotFound();
  }
  return { roomId, action };
}

function parseUpdateDownloadPath(rawPathname: string): { channel: string; filename: string } | null {
  const match = /^\/api\/v1\/updates\/downloads\/([^/]+)\/([^/]+)$/.exec(rawPathname);
  if (!match || !match[1] || !match[2]) {
    return null;
  }
  return { channel: match[1], filename: match[2] };
}

export function createTuoMengApp(
  config: ServerConfig,
  options: TuoMengAppOptions = {},
): TuoMengApp {
  const livekit =
    options.livekit ??
    new LiveKitServiceGateway(
      config.livekitInternalUrl,
      config.livekitApiKey,
      config.livekitApiSecret,
    );
  const roomService = new RoomService(config, livekit, {
    nowProvider: options.nowProvider,
  });
  const lobby = new Lobby(config, roomService, livekit, options.nowProvider);

  const server = http.createServer((req, res) => {
    const startedAt = Date.now();
    res.once('close', () => lobby.monitor.record(req, res, startedAt));

    void handleRequest(req, res, config, roomService, livekit, lobby)
      .catch((err: unknown) => {
        lobby.monitor.tag(req,{code:isAppError(err)?err.code:'INTERNAL_ERROR'});
        if (res.headersSent) {
          res.destroy();
          return;
        }
        if (isAppError(err)) {
          sendJson(res, err.statusCode, err.toEnvelope(), err.headers);
          return;
        }
        const internal = Errors.internalError();
        sendJson(res, internal.statusCode, internal.toEnvelope());
      });
  });

  server.once('close', () => lobby.close());
  return { server, roomService, livekit, config };
}

async function handleRequest(
  req: http.IncomingMessage,
  res: http.ServerResponse,
  config: ServerConfig,
  roomService: RoomService,
  livekit: LiveKitGateway,
  lobby: Lobby,
): Promise<void> {
  const method = (req.method ?? 'GET').toUpperCase();
  const rawUrl = req.url ?? '/';
  const rawPath = rawUrl.split('?')[0] ?? '/';

  let parsedUrl: URL;
  try {
    parsedUrl = new URL(rawUrl, 'http://localhost');
  } catch {
    throw Errors.invalidInput('请求地址格式无效');
  }
  const pathname = parsedUrl.pathname;

  // 1. Health check (includes anonymous in-memory capacity snapshot, never lists rooms)
  if (method === 'GET' && pathname === '/healthz') {
    const livekitReady = await livekit.isReady();
    sendJson(res, 200, {
      ok: true,
      service: 'tuomeng-server',
      version: config.serverVersion,
      livekitReady,
      devMode: config.devMode,
      metrics: roomService.getMetricsSnapshot(),
    });
    return;
  }

  // 2. Updates manifest & streaming downloads
  if (method === 'GET' && pathname === '/api/v1/updates/manifest') {
    await handleUpdatesManifest(config.updatesDir, parsedUrl.searchParams, res);
    return;
  }

  if (
    (method === 'GET' || method === 'HEAD') &&
    rawPath.startsWith('/api/v1/updates/downloads/')
  ) {
    // Pass raw path segments so URL-encoded traversal sequences like %2F are caught before decoding.
    const parsedDownload = parseUpdateDownloadPath(rawPath);
    if (!parsedDownload) {
      throw Errors.invalidInput('更新下载路径格式无效');
    }
    await handleUpdatesDownload(
      config.updatesDir,
      parsedDownload.channel,
      parsedDownload.filename,
      method,
      res,
    );
    return;
  }

  const ctx = resolveRequestEndpoints(req, config);
  // Capability only. Admission and channel moderation still apply.
  ctx.screenShare = req.headers['x-tm-share'] === '1';
  ctx.shareVersion = ctx.screenShare && req.headers['x-tm-share-version'] === '2' ? 2 : undefined;
  if (pathname === '/api/v1/diagnostics' || pathname === '/api/v1/monitor' ||
      pathname.startsWith('/api/v1/monitor/') || pathname.startsWith('/api/v1/auth/') || pathname === '/api/v1/spaces' ||
      pathname.startsWith('/api/v1/spaces/')) {
    return lobby.handle(req, res, parsedUrl, ctx);
  }

  // Beta participants enter voice through their persistent space. The two
  // legacy routes accept anonymous identities and are disabled together.
  if (config.betaPasscode && method === 'POST' &&
      (pathname === '/api/v1/rooms' || pathname === '/api/v1/rooms/join')) {
    throw Errors.unauthorized('请使用新版托梦登录后，从服务器列表进入语音');
  }

  // 3. Create room (private invite only; GET /api/v1/rooms is intentionally unsupported)
  if (method === 'POST' && pathname === '/api/v1/rooms') {
    const body = await readJsonBody(req);
    const rawSecret = req.headers['x-create-secret'];
    const createSecret = Array.isArray(rawSecret) ? rawSecret[0] : rawSecret;
    const result = await roomService.createRoom(
      {
        nickname: body.nickname,
        clientId: body.clientId,
        roomName: body.roomName,
        createSecret,
      },
      voiceContext(ctx, body.deviceKind),
    );
    sendJson(res, 201, result);
    return;
  }

  // 4. Join room by private invite code
  if (method === 'POST' && pathname === '/api/v1/rooms/join') {
    const body = await readJsonBody(req);
    const result = await roomService.joinRoom(
      {
        inviteCode: body.inviteCode,
        nickname: body.nickname,
        clientId: body.clientId,
      },
      voiceContext(ctx, body.deviceKind),
    );
    sendJson(res, 200, result);
    return;
  }

  if (method === 'POST' && pathname === '/api/v1/sessions/display-audio') {
    const result = await roomService.issueDisplayAudio(extractBearerToken(req));
    sendJson(res, 200, result);
    return;
  }

  // 5. Renew short-lived session + LiveKit token
  if (method === 'POST' && pathname === '/api/v1/sessions/renew') {
    const token = extractBearerToken(req);
    const result = await roomService.renewSession(token, ctx);
    lobby.monitor.tag(req, {room:alias(result.roomId),participant:alias(result.participantId),hostMuted:result.isHostMuted});
    sendJson(res, 200, result);
    return;
  }

  // 6. Room state, leave & host control routes
  const roomAction = parseRoomActionPath(pathname);
  if (roomAction) {
    const { roomId, action } = roomAction;
    lobby.monitor.tag(req,{room:alias(roomId)});

    if (method === 'GET' && action === 'state') {
      const token = extractBearerToken(req);
      const state = parsedUrl.searchParams.get('checkVoice') === '1'
        ? await roomService.getRoomStateWithVoice(token, roomId)
        : roomService.getRoomState(token, roomId);
      if (state.voiceConnected===false) lobby.monitor.tag(req,{missing:true});
      sendJson(res, 200, state);
      return;
    }

    if (method === 'POST' && action === 'leave') {
      const token = extractBearerToken(req);
      const result = await roomService.leaveRoom(token, roomId);
      sendJson(res, 200, result);
      return;
    }

    if (method === 'POST' && action === 'lock') {
      const token = extractBearerToken(req);
      const body = await readJsonBody(req);
      const result = roomService.setRoomLock(token, roomId, body.locked);
      sendJson(res, 200, result);
      return;
    }

    if (method === 'POST' && action === 'invite/rotate') {
      const token = extractBearerToken(req);
      const result = roomService.rotateInvite(token, roomId, ctx);
      sendJson(res, 200, result);
      return;
    }

    if (method === 'POST' && action === 'invite/revoke') {
      const token = extractBearerToken(req);
      const result = roomService.revokeInvite(token, roomId);
      sendJson(res, 200, result);
      return;
    }

    if (method === 'POST' && action === 'kick') {
      const token = extractBearerToken(req);
      const body = await readJsonBody(req);
      const result = await roomService.kickParticipant(token, roomId, body.targetParticipantId);
      sendJson(res, 200, result);
      return;
    }

    if (method === 'POST' && action === 'mute') {
      const token = extractBearerToken(req);
      const body = await readJsonBody(req);
      const result = await roomService.setParticipantHostMute(
        token,
        roomId,
        body.targetParticipantId,
        body.muted,
      );
      sendJson(res, 200, result);
      return;
    }
  }

  // Fallback: explicit 404 JSON envelope (never exposes room lists)
  sendJson(res, 404, {
    error: {
      code: 'ROOM_NOT_FOUND',
      message: '请求的接口不存在',
      retryable: false,
    },
  });
}
