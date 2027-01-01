import { DatabaseSync } from 'node:sqlite';
import { statfsSync,statSync } from 'node:fs';
import { AttachmentStorage } from './attachment-storage.js';

// Stop all writers first. Keep the database AND the sibling .blocks directory
// together in every backup. The service account must be the file owner.
const path = process.env.TUOMENG_IDENTITY_DB;
const cmd = process.argv[2];
if (!path || !statSync(path).isFile() || !['verify','external','inline','vacuum','collect'].includes(cmd ?? '')) {
  throw new Error('需指定现有 TUOMENG_IDENTITY_DB 和 verify/external/inline/vacuum/collect');
}
if (cmd !== 'verify' && process.argv[3] !== '--offline-backup-checked') {
  throw new Error('请先停止写入，完成库文件与分块目录备份并确认可还原');
}
const db = new DatabaseSync(path);
try {
  db.exec('PRAGMA busy_timeout=5000; PRAGMA foreign_keys=ON; PRAGMA locking_mode=EXCLUSIVE; BEGIN EXCLUSIVE; COMMIT');
  const storage = new AttachmentStorage(db);
  if (db.prepare("PRAGMA quick_check").get()?.quick_check !== 'ok' ||
      db.prepare('PRAGMA foreign_key_check').get()) throw new Error('数据库校验未通过');
  if (cmd === 'vacuum') {
    const disk = statfsSync(path);
    if (disk.bavail*disk.bsize < statSync(path).size*2+1024**3) throw new Error('暂不回收，临时空间不足');
    db.exec('PRAGMA auto_vacuum=INCREMENTAL; VACUUM');
  } else if (cmd === 'collect') {
    console.log({removedOrphans:await storage.collect()});
  } else {
    console.log({processed:await storage.convert(cmd as 'verify'|'external'|'inline')});
    const gap = db.prepare(`WITH all_parts AS (
      SELECT transfer,pos,size FROM space_file_blocks UNION ALL
      SELECT transfer,pos,length(content) AS size FROM space_file_parts
    ), checked AS (SELECT transfer,pos,size,lag(pos+size,1,0) OVER(PARTITION BY transfer ORDER BY pos) last_end FROM all_parts)
    SELECT 1 FROM checked WHERE pos<>last_end
    UNION ALL SELECT 1 FROM space_files WHERE length(content)=0 AND size_bytes<>COALESCE(
      (SELECT max(pos+size) FROM all_parts WHERE transfer=space_files.id),0) LIMIT 1`).get();
    if(gap) throw new Error('分块顺序或长度未通过校验');
  }
} finally { db.close(); }
