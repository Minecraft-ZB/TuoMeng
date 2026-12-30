import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { RoomServiceClient, TokenVerifier } from 'livekit-server-sdk';

interface ApiResponse {
  status: number;
  body: Record<string, any>;
}

async function apiRequest(
  baseUrl: string,
  method: string,
  route: string,
  options: { token?: string; body?: unknown } = {},
): Promise<ApiResponse> {
  const headers: Record<string, string> = {};
  if (options.token) {
    headers.Authorization = `Bearer ${options.token}`;
  }
  let body: string | undefined;
  if (options.body !== undefined) {
    headers['Content-Type'] = 'application/json';
    body = JSON.stringify(options.body);
  }
  const res = await fetch(`${baseUrl}${route}`, { method, headers, body });
  const text = await res.text();
  return {
    status: res.status,
    body: text ? (JSON.parse(text) as Record<string, any>) : {},
  };
}

async function openLiveKitSignal(livekitWsUrl: string, accessToken: string): Promise<{
  ws: WebSocket;
  closedPromise: Promise<number>;
}> {
  const base = livekitWsUrl.replace(/\/+$/, '');
  const url =
    `${base}/rtc?access_token=${encodeURIComponent(accessToken)}` +
    '&auto_subscribe=1&sdk=js&version=2.0.0&protocol=12';

  return new Promise((resolve, reject) => {
    const ws = new WebSocket(url);
    let settled = false;
    let resolveClosed: (code: number) => void = () => {};
    const closedPromise = new Promise<number>((resClose) => {
      resolveClosed = resClose;
    });

    const timeout = setTimeout(() => {
      if (!settled) {
        settled = true;
        try {
          ws.close();
        } catch {
          // ignore
        }
        reject(new Error(`Timed out opening LiveKit signaling socket to ${base}`));
      }
    }, 8000);

    ws.addEventListener('message', () => {
      if (!settled) {
        settled = true;
        clearTimeout(timeout);
        resolve({ ws, closedPromise });
      }
    });

    ws.addEventListener('error', () => {
      if (!settled) {
        settled = true;
        clearTimeout(timeout);
        reject(new Error(`LiveKit signaling WebSocket error connecting to ${base}`));
      }
    });

    ws.addEventListener('close', (ev) => {
      resolveClosed(ev.code);
      if (!settled) {
        settled = true;
        clearTimeout(timeout);
        reject(new Error(`LiveKit signaling socket closed before JoinResponse (code=${ev.code})`));
      }
    });
  });
}

async function waitForCondition(
  description: string,
  fn: () => Promise<boolean>,
  timeoutMs = 8000,
  intervalMs = 200,
): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await fn()) {
      return;
    }
    await new Promise((r) => setTimeout(r, intervalMs));
  }
  throw new Error(`Timed out waiting for: ${description}`);
}

async function main(): Promise<void> {
  const serverUrl = (process.env.SERVER_URL ?? 'http://127.0.0.1:8780').replace(/\/+$/, '');
  const livekitHttpUrl = (process.env.LIVEKIT_URL ?? 'http://127.0.0.1:7880').replace(/\/+$/, '');
  const livekitApiKey = process.env.LIVEKIT_API_KEY ?? 'devkey';
  const livekitApiSecret = process.env.LIVEKIT_API_SECRET ?? 'secret';

  const lkClient = new RoomServiceClient(livekitHttpUrl, livekitApiKey, livekitApiSecret);
  const tokenVerifier = new TokenVerifier(livekitApiKey, livekitApiSecret);
  const openSockets: WebSocket[] = [];
  const runId = crypto.randomBytes(4).toString('hex');

  try {
    console.log(`[selftest] 1/9 Checking server health at ${serverUrl}/healthz ...`);
    const health = await apiRequest(serverUrl, 'GET', '/healthz');
    assert.equal(health.status, 200);
    assert.equal(health.body.ok, true);
    assert.equal(health.body.service, 'tuomeng-server');
    assert.equal(health.body.livekitReady, true, 'LiveKit must be reachable from tuomeng-server');
    console.log(
      `[selftest]     OK (version=${health.body.version}, livekitReady=${health.body.livekitReady}, devMode=${health.body.devMode})`,
    );

    console.log('[selftest] 2/9 Creating room as Host ...');
    const hostCreated = await apiRequest(serverUrl, 'POST', '/api/v1/rooms', {
      body: {
        nickname: '房主自测',
        clientId: `selftest-host-${runId}`,
        roomName: '本地LiveKit实测房',
      },
    });
    assert.equal(hostCreated.status, 201);
    const roomId = hostCreated.body.roomId as string;
    const inviteCode = hostCreated.body.inviteCode as string;
    const hostParticipantId = hostCreated.body.participantId as string;
    const hostSessionToken = hostCreated.body.sessionToken as string;
    const hostLivekitToken = hostCreated.body.livekitToken as string;
    const livekitUrl = hostCreated.body.livekitUrl as string;
    assert.match(roomId, /^rm_/);
    assert.match(inviteCode, /^TM-[A-Z2-9]{4}-[A-Z2-9]{4}$/);
    assert.match(livekitUrl, /^ws:\/\/127\.0\.0\.1:\d+$/);

    const hostClaims = await tokenVerifier.verify(hostLivekitToken);
    assert.equal(hostClaims.video?.room, roomId);
    assert.equal(hostClaims.video?.roomJoin, true);
    assert.equal(hostClaims.video?.canPublish, true);
    assert.equal(hostClaims.video?.roomRecord, false);
    console.log(`[selftest]     OK (roomId=${roomId}, inviteCode=${inviteCode}, livekitUrl=${livekitUrl})`);

    console.log('[selftest] 3/9 Verifying room exists on real LiveKit Server container ...');
    const lkRooms = await lkClient.listRooms([roomId]);
    assert.equal(lkRooms.length, 1, 'Expected room to exist in real LiveKit Server');
    assert.equal(lkRooms[0]?.name, roomId);
    console.log(`[selftest]     OK (LiveKit sid=${lkRooms[0]?.sid}, maxParticipants=${lkRooms[0]?.maxParticipants})`);

    console.log('[selftest] 4/9 Joining room as second participant (Member) ...');
    const memberJoined = await apiRequest(serverUrl, 'POST', '/api/v1/rooms/join', {
      body: {
        inviteCode,
        nickname: '队友自测',
        clientId: `selftest-member-${runId}`,
      },
    });
    assert.equal(memberJoined.status, 200);
    assert.equal(memberJoined.body.role, 'member');
    assert.equal(memberJoined.body.inviteCode, undefined);
    const memberParticipantId = memberJoined.body.participantId as string;
    const memberSessionToken = memberJoined.body.sessionToken as string;
    const memberLivekitToken = memberJoined.body.livekitToken as string;
    console.log(`[selftest]     OK (memberId=${memberParticipantId})`);

    console.log('[selftest] 5/9 Connecting BOTH participants to real LiveKit /rtc signaling ...');
    const hostSignal = await openLiveKitSignal(livekitUrl, hostLivekitToken);
    openSockets.push(hostSignal.ws);
    const memberSignal = await openLiveKitSignal(livekitUrl, memberLivekitToken);
    openSockets.push(memberSignal.ws);

    await waitForCondition('both participants registered in real LiveKit room', async () => {
      const participants = await lkClient.listParticipants(roomId);
      const ids = new Set(participants.map((p) => p.identity));
      return ids.has(hostParticipantId) && ids.has(memberParticipantId);
    });
    const lkParticipants = await lkClient.listParticipants(roomId);
    console.log(
      `[selftest]     OK (LiveKit live participants=${lkParticipants.map((p) => p.identity).join(', ')})`,
    );

    console.log('[selftest] 6/9 Verifying host hard-mute & unmute on real LiveKit Server + renew ...');
    const muteRes = await apiRequest(serverUrl, 'POST', `/api/v1/rooms/${roomId}/mute`, {
      token: hostSessionToken,
      body: { targetParticipantId: memberParticipantId, muted: true },
    });
    assert.equal(muteRes.status, 200);
    assert.equal(muteRes.body.isHostMuted, true);

    await waitForCondition('LiveKit participant permission canPublish=false', async () => {
      const p = await lkClient.getParticipant(roomId, memberParticipantId);
      return p.permission?.canPublish === false;
    });

    const renewedMuted = await apiRequest(serverUrl, 'POST', '/api/v1/sessions/renew', {
      token: memberSessionToken,
    });
    assert.equal(renewedMuted.status, 200);
    assert.equal(renewedMuted.body.isHostMuted, true);
    const mutedClaims = await tokenVerifier.verify(renewedMuted.body.livekitToken as string);
    assert.equal(mutedClaims.video?.canPublish, false);

    const unmuteRes = await apiRequest(serverUrl, 'POST', `/api/v1/rooms/${roomId}/mute`, {
      token: hostSessionToken,
      body: { targetParticipantId: memberParticipantId, muted: false },
    });
    assert.equal(unmuteRes.status, 200);
    assert.equal(unmuteRes.body.isHostMuted, false);

    await waitForCondition('LiveKit participant permission canPublish=true', async () => {
      const p = await lkClient.getParticipant(roomId, memberParticipantId);
      return p.permission?.canPublish === true;
    });
    console.log('[selftest]     OK (LiveKit permission canPublish toggled false -> true, renew JWT matched)');

    console.log('[selftest] 7/9 Verifying room lock & invite rotation ...');
    const lockRes = await apiRequest(serverUrl, 'POST', `/api/v1/rooms/${roomId}/lock`, {
      token: hostSessionToken,
      body: { locked: true },
    });
    assert.equal(lockRes.status, 200);
    const blockedJoin = await apiRequest(serverUrl, 'POST', '/api/v1/rooms/join', {
      body: { inviteCode, nickname: '路人', clientId: `selftest-outsider-${runId}` },
    });
    assert.equal(blockedJoin.status, 403);
    assert.equal(blockedJoin.body.error.code, 'ROOM_LOCKED');

    await apiRequest(serverUrl, 'POST', `/api/v1/rooms/${roomId}/lock`, {
      token: hostSessionToken,
      body: { locked: false },
    });
    const rotateRes = await apiRequest(serverUrl, 'POST', `/api/v1/rooms/${roomId}/invite/rotate`, {
      token: hostSessionToken,
    });
    assert.equal(rotateRes.status, 200);
    const rotatedCode = rotateRes.body.inviteCode as string;
    const oldJoin = await apiRequest(serverUrl, 'POST', '/api/v1/rooms/join', {
      body: { inviteCode, nickname: '旧码测试', clientId: `selftest-old-${runId}` },
    });
    assert.equal(oldJoin.status, 404);
    assert.equal(oldJoin.body.error.code, 'INVITE_INVALID_OR_REVOKED');
    console.log(`[selftest]     OK (lock blocked outsider, invite rotated -> ${rotatedCode})`);

    console.log('[selftest] 8/9 Verifying host kick disconnects participant on real LiveKit Server ...');
    const kickRes = await apiRequest(serverUrl, 'POST', `/api/v1/rooms/${roomId}/kick`, {
      token: hostSessionToken,
      body: { targetParticipantId: memberParticipantId },
    });
    assert.equal(kickRes.status, 200);

    await waitForCondition('kicked participant removed from real LiveKit room', async () => {
      const participants = await lkClient.listParticipants(roomId);
      return !participants.some((p) => p.identity === memberParticipantId);
    });

    const kickedRenew = await apiRequest(serverUrl, 'POST', '/api/v1/sessions/renew', {
      token: memberSessionToken,
    });
    assert.equal(kickedRenew.status, 403);
    assert.equal(kickedRenew.body.error.code, 'PARTICIPANT_KICKED');

    const kickedRejoin = await apiRequest(serverUrl, 'POST', '/api/v1/rooms/join', {
      body: { inviteCode: rotatedCode, nickname: '被踢重进', clientId: `selftest-member-${runId}` },
    });
    assert.equal(kickedRejoin.status, 403);
    assert.equal(kickedRejoin.body.error.code, 'PARTICIPANT_KICKED');
    console.log('[selftest]     OK (participant removed from LiveKit & blocked from renew/rejoin)');

    console.log('[selftest] 9/9 Verifying host leave & empty room cleanup on real LiveKit Server ...');
    hostSignal.ws.close();
    const leaveRes = await apiRequest(serverUrl, 'POST', `/api/v1/rooms/${roomId}/leave`, {
      token: hostSessionToken,
    });
    assert.equal(leaveRes.status, 200);

    await waitForCondition('empty room deleted from real LiveKit Server', async () => {
      const rooms = await lkClient.listRooms([roomId]);
      return rooms.length === 0;
    });

    const stateAfterLeave = await apiRequest(serverUrl, 'GET', `/api/v1/rooms/${roomId}/state`, {
      token: hostSessionToken,
    });
    assert.equal(stateAfterLeave.status, 404);
    assert.equal(stateAfterLeave.body.error.code, 'ROOM_NOT_FOUND');
    console.log('[selftest]     OK (empty room deleted from both tuomeng-server and LiveKit)');

    console.log('[selftest] ALL 9 REAL-LIVEKIT END-TO-END CHECKS PASSED!');
  } finally {
    for (const ws of openSockets) {
      try {
        if (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING) {
          ws.close();
        }
      } catch {
        // ignore
      }
    }
  }
}

main().catch((err) => {
  console.error('[selftest] FAILED:', err);
  process.exit(1);
});
