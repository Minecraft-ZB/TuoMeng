import { Errors } from './errors.js';

export type ProviderName = 'qq' | 'wechat';

export interface SocialProvider {
  name: ProviderName;
  authorizationUrl(state: string): string;
  exchange(code: string): Promise<{ subject: string; nickname?: string }>;
}

function callbackUrl(base: string, provider: ProviderName): string {
  const url = URL.parse(base);
  if (!url || url.protocol !== 'https:' || url.username || url.password ||
      /[?#\\\s]/.test(base) || !/^https:\/\//i.test(base) ||
      !/^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*$/i.test(url.hostname) ||
      /\.(?:localhost|local|internal|lan|home\.arpa)$/i.test(url.hostname)) {
    throw new Error('启用第三方登录需要配置不含登录信息、查询参数或片段的公网 HTTPS 域名 PUBLIC_BASE_URL');
  }
  url.pathname = url.pathname.replace(/\/+$/, '') + '/api/v1/auth/callback/' + provider;
  return url.href;
}

// Both providers can return a JSON error with HTTP 200. Never include the
// original response, request URL, or fetch error in an application error.
async function readSubject(response: Response, appId: string): Promise<string> {
  if (!response.ok || response.redirected || !response.body) {
    await response.body?.cancel();
    throw new Error();
  }
  const chunks: Uint8Array[] = [];
  let bytes = 0;
  for await (const chunk of response.body) {
    bytes += chunk.byteLength;
    if (bytes > 16 * 1024) throw new Error();
    chunks.push(chunk);
  }
  const data: unknown = JSON.parse(Buffer.concat(chunks).toString('utf8'));
  if (!data || typeof data !== 'object' || 'error' in data ||
      ('errcode' in data && data.errcode !== 0) ||
      ('client_id' in data && data.client_id !== appId) ||
      ('appid' in data && data.appid !== appId) ||
      !('access_token' in data) || typeof data.access_token !== 'string' || !data.access_token.trim() ||
      !('openid' in data) || typeof data.openid !== 'string' || !/^[a-zA-Z0-9_-]{1,256}$/.test(data.openid)) {
    throw new Error();
  }
  return data.openid;
}

export function configuredProviders(
  env: NodeJS.ProcessEnv,
  publicBaseUrl: string,
  fetcher: typeof fetch = fetch,
): SocialProvider[] {
  const providers: SocialProvider[] = [];
  for (const name of ['qq', 'wechat'] as const) {
    const prefix = name.toUpperCase();
    const appId = env[prefix + '_APP_ID']?.trim();
    const secret = env[prefix + '_APP_SECRET']?.trim();
    if (!appId && !secret) continue;
    if (!appId || !/^[A-Za-z0-9_-]{1,128}$/.test(appId) || !secret || /\s/.test(secret)) {
      throw new Error(prefix + '_APP_ID 和 ' + prefix + '_APP_SECRET 需要成对配置且不能含空白字符');
    }
    const redirect = callbackUrl(publicBaseUrl, name);
    const qq = name === 'qq';
    providers.push({
      name,
      authorizationUrl(state) {
        if (!state.trim() || state.length > 128) throw Errors.invalidInput('登录状态无效');
        const url = new URL(qq
          ? 'https://graph.qq.com/oauth2.0/authorize'
          : 'https://open.weixin.qq.com/connect/qrconnect');
        url.searchParams.set(qq ? 'client_id' : 'appid', appId);
        url.searchParams.set('redirect_uri', redirect);
        url.searchParams.set('response_type', 'code');
        url.searchParams.set('scope', qq ? 'get_user_info' : 'snsapi_login');
        url.searchParams.set('state', state);
        if (!qq) url.hash = 'wechat_redirect';
        return url.href;
      },
      async exchange(code) {
        if (!code.trim() || code.length > 1024) throw Errors.invalidInput('授权码无效');
        try {
          const url = new URL(qq
            ? 'https://graph.qq.com/oauth2.0/token'
            : 'https://api.weixin.qq.com/sns/oauth2/access_token');
          url.searchParams.set('grant_type', 'authorization_code');
          url.searchParams.set(qq ? 'client_id' : 'appid', appId);
          url.searchParams.set(qq ? 'client_secret' : 'secret', secret);
          url.searchParams.set('code', code);
          if (qq) {
            // QQ Connect supports returning OpenID in the code exchange.
            // Do not query profile data or forward the token to another API.
            url.searchParams.set('redirect_uri', redirect);
            url.searchParams.set('fmt', 'json');
            url.searchParams.set('need_openid', '1');
          }
          const response = await fetcher(url, {
            method: 'GET',
            headers: { Accept: 'application/json' },
            redirect: 'error',
            cache: 'no-store',
            credentials: 'omit',
            signal: AbortSignal.timeout(8000),
          });
          return { subject: await readSubject(response, appId) };
        } catch {
          throw Errors.unauthorized('第三方授权失败或已过期，请重新登录');
        }
      },
    });
  }
  return providers;
}
