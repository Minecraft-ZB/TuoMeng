import type { DatabaseSync } from 'node:sqlite';
import { Errors } from './errors.js';

const labels:Record<string,string>={voiceMute:'禁麦',textMute:'文字禁言',admin:'管理员',block:'拉黑',roles:'设置身份',move:'调整语音频道',kick:'移出服务器',disconnect:'移出语音',transferOwner:'转让服务器',deafen:'强制闭耳',delete:'删除频道',create:'创建频道',settings:'调整权限',rename:'改名',deleteMessage:'删除消息'};
export class Moderation {
  constructor(private db:DatabaseSync){
    db.exec(`CREATE TABLE IF NOT EXISTS moderation_events (
      id INTEGER PRIMARY KEY, space TEXT NOT NULL REFERENCES spaces(id) ON DELETE CASCADE,
      actor TEXT NOT NULL, target TEXT NOT NULL, description TEXT NOT NULL, created TEXT NOT NULL
    ) STRICT;
    CREATE INDEX IF NOT EXISTS moderation_recent ON moderation_events(space,id);
    CREATE TABLE IF NOT EXISTS moderation_limits (
      space TEXT NOT NULL REFERENCES spaces(id) ON DELETE CASCADE, actor TEXT NOT NULL,
      kind TEXT NOT NULL, until_ms INTEGER NOT NULL, PRIMARY KEY(space,actor,kind)
    ) STRICT, WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS limits_expire ON moderation_limits(until_ms);`);
  }
  record(space:string,actor:string,target:string,action:unknown,enabled?:unknown,minutes?:unknown){
    const label=labels[String(action)];
    if(typeof label!=='string')return;
    const description=(enabled===false?'解除':'')+label+(typeof minutes==='number'?' '+minutes+' 分钟':'');
    this.db.prepare('INSERT INTO moderation_events(space,actor,target,description,created) VALUES(?,?,?,?,?)')
      .run(space,actor,target,description,new Date().toISOString());
  }
  events(space:string) {
    return this.db.prepare(`SELECT e.created,e.description,a.nickname AS who,b.nickname AS target
      FROM moderation_events e LEFT JOIN identity_users a ON a.id=e.actor LEFT JOIN identity_users b ON b.id=e.target
      WHERE e.space=? ORDER BY e.id DESC LIMIT 100`).all(space).map(row=>
      new Date(String(row.created)).toLocaleString('zh-CN',{timeZone:'Asia/Shanghai',hour12:false})+' · '+row.who+' · '+row.description+(row.target?' · '+row.target:''));
  }
  limit(space:string,actor:string,kind:string,minutes:unknown) {
    if(minutes===undefined) {
      this.db.prepare('DELETE FROM moderation_limits WHERE space=? AND actor=? AND kind=?').run(space,actor,kind);
      return;
    }
    if(typeof minutes!=='number' || !Number.isSafeInteger(minutes) || minutes<1 || minutes>525600)throw Errors.invalidInput('请设置 1 分钟到 1 年的期限');
    this.db.prepare('INSERT OR REPLACE INTO moderation_limits VALUES(?,?,?,?)').run(space,actor,kind,Date.now()+minutes*60000);
  }
  due(){return this.db.prepare('SELECT * FROM moderation_limits WHERE until_ms<=? LIMIT 128').all(Date.now());}
  expire(space:string,actor:string,kind:string,expiry:number) {
    const col=kind==='voiceMute'?'voice_muted':'text_muted';
    const removed=this.db.prepare('DELETE FROM moderation_limits WHERE space=? AND actor=? AND kind=? AND until_ms=?').run(space,actor,kind,expiry);
    if(removed.changes)this.db.prepare(`UPDATE space_permissions SET ${col}=0 WHERE space_id=? AND actor_id=?`).run(space,actor);
    return !!removed.changes;
  }
}
