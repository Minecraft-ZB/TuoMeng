import { resolve4 } from 'node:dns/promises';
import { isIPv4 } from 'node:net';

function routable(address: string): boolean {
  if (!isIPv4(address)) return false;
  const a = Number(address.split('.')[0]);
  const b = Number(address.split('.')[1]);
  return a > 0 && a < 224 && a !== 10 && a !== 127 &&
    !(a === 100 && b >= 64 && b <= 127) &&
    !(a === 169 && b === 254) &&
    !(a === 172 && b >= 16 && b <= 31) &&
    !(a === 192 && b === 168) &&
    !(a === 198 && (b === 18 || b === 19));
}

/** Clients with synthetic DNS can ask for this node's own public A record.
 * The lookup is fixed at startup. No Host, query, or request body is used. */
export class VoiceGateway {
  private readonly host?: string;
  private cached?: Promise<string | undefined>;
  private expires = 0;
  constructor(base: string, private readonly resolve: (host: string) => Promise<string[]> = resolve4) {
    if (!base) return;
    try {
      const url = new URL(base);
      if (url.protocol === 'https:' && !url.port && !url.username && !url.password &&
          !url.search && !url.hash && url.hostname.includes('.') && !url.hostname.endsWith('.local')) {
        this.host = url.hostname;
      }
    } catch { /* No route hint for invalid self-host configuration. */ }
  }

  get(): Promise<string | undefined> {
    if (!this.host) return Promise.resolve(undefined);
    if (this.cached && this.expires > Date.now()) return this.cached;
    this.expires = Date.now() + 15_000;
    const host = this.host;
    this.cached = new Promise<string | undefined>(done => {
      const timeout = setTimeout(() => done(undefined), 800);
      const addresses = isIPv4(host) ? Promise.resolve([host]) : this.resolve(host);
      addresses.then(records => done(records.find(routable)), () => done(undefined))
        .finally(() => clearTimeout(timeout));
    }).then(address => {
      if (address) this.expires = Date.now() + 300_000;
      return address;
    });
    return this.cached;
  }
}
