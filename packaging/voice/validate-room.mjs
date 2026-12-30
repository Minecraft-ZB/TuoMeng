// The room service issues a short-lived LiveKit grant. Let the existing
// internal LiveKit instance verify it; this service has no signing key.
export async function validateRoom(token, request = fetch, now = Date.now()) {
  try {
    const parts = token.split('.');
    if (parts.length !== 3 || token.length > 8192) return false;
    const claims = JSON.parse(Buffer.from(parts[1], 'base64url').toString('utf8'));
    if (!Number.isSafeInteger(claims.exp) || claims.exp*1000 <= now ||
        typeof claims.sub !== 'string' || !claims.sub ||
        claims.video?.roomJoin !== true ||
        typeof claims.video.room !== 'string' || !claims.video.room) return false;
    const response = await request('http://livekit:7880/rtc/validate', {
      headers: {authorization:'Bearer '+token},
      redirect:'error', signal:AbortSignal.timeout(1500),
    });
    if (response.status !== 200) {
      await response.body?.cancel();
      return false;
    }
    return (await response.text()) === 'success';
  } catch {
    return false;
  }
}
