// Offline LiveKit TLS integration test. No host ports, production env file,
// live endpoints, stored credentials, or persistent certificate files.
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {randomBytes,randomUUID} from 'node:crypto';
import {mkdtempDisposableSync,writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import {join,resolve} from 'node:path';

const id = 'tm-turn-' + randomUUID();
const root = resolve(import.meta.dirname,'..');
const tools = process.argv[2] || 'ghcr.io/cirruslabs/flutter:stable';
const temp = mkdtempDisposableSync(join(tmpdir(),'tm-turn-'));
const empty = join(temp.path,'empty.env');
writeFileSync(empty,'');
const env = {...process.env,
  LIVEKIT_API_KEY: randomBytes(12).toString('hex'),
  LIVEKIT_API_SECRET: randomBytes(24).toString('hex'),
  SESSION_SIGNING_SECRET: randomBytes(24).toString('hex'),
  LIVEKIT_TURN_BIND_IP:'127.0.0.1',
  LIVEKIT_TURN_DOMAIN:'turn.example.com',
  LIVEKIT_TURN_CERT_DIR:temp.path,
  LIVEKIT_USE_EXTERNAL_IP:'false',
  MAX_MEMBERS_PER_ROOM:'20',
};
const docker = (...args) => execFileSync('docker',args,{
  cwd:root, env, encoding:'utf8', timeout:60000, windowsHide:true, stdio:'pipe',
});
const compose = (...extra) => JSON.parse(docker('compose','--env-file',empty,
  '-f','deploy/docker/docker-compose.yml', ...extra, 'config','--format','json')).services.livekit;
let created = false, started = false;
try {
  const base = compose();
  const lk = compose('-f','deploy/docker/docker-compose.turn.yml');
  assert.ok(!base.ports.some(port=>port.target === 443));
  assert.ok(lk.environment.LIVEKIT_CONFIG.startsWith(base.environment.LIVEKIT_CONFIG));
  assert.deepEqual(lk.ports.filter(p=>p.target !== 443),base.ports);
  const tls = lk.ports.find(p=>p.target === 443);
  assert.equal(tls.host_ip,'127.0.0.1');
  assert.equal(tls.protocol,'tcp');
  assert.ok(lk.volumes.some(v=>v.read_only && v.target === '/etc/turn-tls'));
  const directory = '/etc/turn-tls';
  const mount = id + ':' + directory;
  docker('volume','create',id);
  created = true;
  docker('run','--rm','--pull=never','--network=none','-v',mount,tools,
    'openssl','req','-x509','-newkey','rsa:2048','-nodes','-days','1',
    '-keyout',directory+'/privkey.pem','-out',directory+'/fullchain.pem',
    '-subj','/CN=turn.example.com','-addext','subjectAltName=DNS:turn.example.com');
  env.LIVEKIT_CONFIG = lk.environment.LIVEKIT_CONFIG;
  env.LIVEKIT_KEYS = lk.environment.LIVEKIT_KEYS;
  docker('run','--detach','--pull=never','--network=none','--name',id,
    '-v',mount+':ro','-e','LIVEKIT_CONFIG','-e','LIVEKIT_KEYS',lk.image,...lk.command);
  started = true;
  docker('run','--rm','--pull=never','--network=container:'+id,'-v',mount+':ro',tools,
    'sh','-ec',`openssl s_client -brief -verify_return_error -verify_hostname turn.example.com \
      -connect 127.0.0.1:443 -servername turn.example.com -CAfile /etc/turn-tls/fullchain.pem </dev/null`);
  console.log('Isolated LiveKit TURN listener accepted TLS on 443 with the expected hostname and certificate.');
} finally {
  if (started) docker('rm','-f',id);
  if (created) docker('volume','rm',id);
  temp.remove();
}
