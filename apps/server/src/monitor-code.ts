import { DatabaseSync } from 'node:sqlite';
import { loadConfig } from './config.js';
import { MonitorAccess, monitorFile } from './monitor-access.js';

// Local operator tool. Never register this module as an HTTP handler.
const { identityDb } = loadConfig();
const db = new DatabaseSync(monitorFile(identityDb), { timeout: 2000 });
try {
  const admin = new MonitorAccess(db);
  const [action, suffix] = process.argv.slice(2);
  if (action === 'code') {
    process.stdout.write(admin.issue() + '\n');
  } else if (action === 'assign' && suffix && /^[a-f0-9]{8}$/i.test(suffix)) {
    const identity = new DatabaseSync(identityDb, { readOnly: true });
    const users = identity.prepare('SELECT id FROM identity_users WHERE substr(id,-8)=?').all(suffix);
    identity.close();
    if (users.length !== 1) throw new Error('必须唯一匹配一个已确认的账号');
    admin.configure(String(users[0]!.id));
    console.log('Operator configured');
  } else {
    throw new Error('Choose code or assign <confirmed account suffix>');
  }
} finally {
  db.close();
}
