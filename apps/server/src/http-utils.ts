import type http from 'node:http';
import { isIP } from 'node:net';
import type { TLSSocket } from 'node:tls';
import type { ServerConfig } from './config.js';
import { Errors } from './errors.js';
import type { RequestEndpointContext } from './room-service.js';

const MAX_JSON_BODY_BYTES = 16 * 1024;

export async function readJsonBody(req: http.IncomingMessage, maxBytes = MAX_JSON_BODY_BYTES): Promise<Record<string, unknown>> {
  const chunks: Buffer[] = [];
  let totalBytes = 0;

  for await (const chunk of req) {
    const buf = typeof chunk === 'string' ? Buffer.from(chunk, 'utf8') : (chunk as Buffer);
    totalBytes += buf.length;
    if (totalBytes > maxBytes) {
      throw Errors.invalidInput('请求体过大');
    }
    chunks.push(buf);
  }

  if (totalBytes === 0) {
    return {};
  }

  const rawText = Buffer.concat(chunks).toString('utf8').trim();
  if (!rawText) {
    return {};
  }

  let parsed: unknown;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    throw Errors.invalidInput('请求体必须为合法 JSON');
  }

  if (typeof parsed !== 'object' || parsed === null || Array.isArray(parsed)) {
    throw Errors.invalidInput('请求体必须为 JSON 对象');
  }

  return parsed as Record<string, unknown>;
}

export function extractBearerToken(req: http.IncomingMessage): string {
  const header = req.headers.authorization;
  if (!header || typeof header !== 'string') {
    throw Errors.unauthorized('缺少 Authorization Bearer 凭证');
  }
  const match = /^Bearer\s+(.+)$/i.exec(header.trim());
  const token = match?.[1]?.trim();
  if (!token) {
    throw Errors.unauthorized('Authorization 头格式无效');
  }
  return token;
}

export function sendJson(
  res: http.ServerResponse,
  statusCode: number,
  payload: unknown,
  extraHeaders?: Record<string, string>,
): void {
  const body = Buffer.from(JSON.stringify(payload), 'utf8');
  res.writeHead(statusCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': String(body.length),
    'Cache-Control': 'no-store',
    'X-Content-Type-Options': 'nosniff',
    ...(extraHeaders ?? {}),
  });
  res.end(body);
}

function firstHeaderValue(value: string | string[] | undefined): string {
  if (!value) {
    return '';
  }
  const raw = Array.isArray(value) ? (value[0] ?? '') : value;
  return (raw.split(',')[0] ?? '').trim();
}

function parseHostnameAndAuthority(rawHost: string): { hostname: string; authority: string } {
  const trimmed = rawHost.trim();
  if (!trimmed || /[\s/@?#\\]/.test(trimmed)) {
    return { hostname: '127.0.0.1', authority: '127.0.0.1' };
  }
  if (trimmed.startsWith('[')) {
    const closeIdx = trimmed.indexOf(']');
    if (closeIdx === -1) {
      return { hostname: '127.0.0.1', authority: '127.0.0.1' };
    }
    const hostname = trimmed.slice(0, closeIdx + 1);
    return { hostname, authority: trimmed };
  }
  const colonIdx = trimmed.lastIndexOf(':');
  if (colonIdx > 0) {
    const portPart = trimmed.slice(colonIdx + 1);
    if (/^\d+$/.test(portPart)) {
      return { hostname: trimmed.slice(0, colonIdx), authority: trimmed };
    }
  }
  return { hostname: trimmed, authority: trimmed };
}

export function resolveClientIp(req: http.IncomingMessage, trustProxy: boolean, hops = 1): string {
  if (trustProxy) {
    const forwardedFor = [req.headers['x-forwarded-for']].flat().join(',').split(',').at(-hops)?.trim();
    if (forwardedFor && isIP(forwardedFor)) {
      return forwardedFor;
    }
  }
  return req.socket.remoteAddress ?? '127.0.0.1';
}

export function resolveRequestEndpoints(
  req: http.IncomingMessage,
  config: ServerConfig,
): RequestEndpointContext {
  const socketIsTls = Boolean((req.socket as TLSSocket).encrypted);
  const forwardedProto = config.trustProxy
    ? firstHeaderValue(req.headers['x-forwarded-proto']).toLowerCase()
    : '';
  const publicUrl = config.publicBaseUrl ? new URL(config.publicBaseUrl) : null;
  const isHttps = publicUrl ? publicUrl.protocol === 'https:' : forwardedProto === 'https' || socketIsTls;

  const rawHost =
    publicUrl?.host ||
    firstHeaderValue(req.headers.host) ||
    `127.0.0.1:${config.port}`;

  const { hostname, authority } = parseHostnameAndAuthority(rawHost);

  const baseUrl =
    config.publicBaseUrl || `${isHttps ? 'https' : 'http'}://${authority}`;

  let livekitUrl: string;
  if (config.livekitPublicUrl !== 'auto') {
    livekitUrl = config.livekitPublicUrl;
  } else {
    const wsScheme = isHttps ? 'wss' : 'ws';
    const omitPort =
      (wsScheme === 'wss' && config.livekitPublicPort === 443) ||
      (wsScheme === 'ws' && config.livekitPublicPort === 80);
    livekitUrl = omitPort
      ? `${wsScheme}://${hostname}`
      : `${wsScheme}://${hostname}:${config.livekitPublicPort}`;
  }

  return {
    baseUrl,
    livekitUrl,
    clientIp: resolveClientIp(req, config.trustProxy, config.trustProxyHops),
  };
}
