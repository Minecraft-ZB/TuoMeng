// Run from a built apps/server folder. All traffic stays on loopback.
// A real SQLite file and HTTP server are used, media traffic is not simulated.
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { Worker } from 'node:worker_threads';
import { once } from 'node:events';
import { loadConfig } from './dist/config.js';
import { createTuoMengApp } from './dist/app.js';
const dir=await mkdtemp(join(tmpdir(),'tm-eval-'));
const path=join(dir,'qa.sqlite');
const cfg=loadConfig({TUOMENG_ALLOW_DEV_DEFAULTS:'true',TUOMENG_IDENTITY_DB:path,LOG_REQUESTS:'false',JOIN_RATE_LIMIT_MAX_ATTEMPTS:'800'});
const {server}=createTuoMengApp(cfg,{livekit:{isReady:async()=>true}});
const streams=[];
try{
  server.listen(0,'127.0.0.1'); await once(server,'listening');
  const url='http://127.0.0.1:'+server.address().port+'/api/v1/';
  const times=[];
  const headers=token=>({'Content-Type':'application/json',...(token?{authorization:'Bearer '+token}:{})});
  const http=async(route,token,body)=>{
    const start=performance.now();
    const res=await fetch(url+route,{method:body?'POST':'GET',headers:headers(token),body:JSON.stringify(body),signal:AbortSignal.timeout(10000)});
    const data=await res.json();
    assert.ok(res.ok,route.split('/')[0]+' '+res.status+' '+data.error?.message);
    times.push(performance.now()-start);
    return data;
  };
  const accounts=[];
  for(const count of [5,20,50,100]){
    const newLogins=await Promise.all(Array.from({length:count-accounts.length},(_,i)=>http('auth/local',null,{nickname:'模拟'+(i+accounts.length)})));
    accounts.push(...newLogins);
  }
  const groups=[];
  for(let i=0;i<10;i++){
    const group=accounts.slice(i*10,i*10+10);
    const {id,inviteCode}=await http('spaces',group[0].token,{name:'队伍'+i});
    await Promise.all(group.slice(1).map(u=>http('spaces/join',u.token,{inviteCode})));
    const space='spaces/'+id;
    const ch=(await http(space,group[0].token)).channels.find(c=>c.kind==='text');
    groups.push({space,group,channel:space+'/channels/'+ch.id});
  }
  await new Promise(r=>setTimeout(r,250));
  for (const {space,group} of groups)await Promise.all(group.map(async u=>{
    const ac=new AbortController();
    const res=await fetch(url+space+'/events',{headers:headers(u.token),signal:ac.signal});
    const reader=res.body.getReader();
    assert.match(new TextDecoder().decode((await reader.read()).value),/data: ready/);
    streams.push({ac,reader});
  }));
  const db=new DatabaseSync(path);
  assert.equal(db.prepare('PRAGMA journal_mode').get().journal_mode,'wal');
  db.exec('CREATE TABLE contended (v INTEGER)');
  const writers=Array.from({length:6},()=>new Worker(`
    const {workerData}=require('node:worker_threads');
    const db=new (require('node:sqlite').DatabaseSync)(workerData);
    db.exec('PRAGMA busy_timeout=5000; PRAGMA synchronous=NORMAL');
    for(let i=0;i<100;i++)db.exec('BEGIN IMMEDIATE;INSERT INTO contended VALUES(1);COMMIT');
    db.close();`,{eval:true,workerData:path}));
  const checks=writers.map(async worker=>assert.equal((await once(worker,'exit'))[0],0));
  times.length=0;
  for(let index=0;index<3;index++){
    await Promise.all(groups.flatMap(({channel,group})=>group.map(async u=>{
      const path=channel+'/messages';
      await http(path,u.token,{text:'模拟消息 '+index});
      await http(path,u.token);
    })));
  }
  await Promise.all(checks);
  const sample = await Promise.race([streams[0].reader.read(),new Promise((_,fail)=>setTimeout(()=>fail(new Error('No push')),3000).unref())]);
  assert.match(new TextDecoder().decode(sample.value),/data: chat\//);
  assert.equal(db.prepare('SELECT count(*) n FROM contended').get().n,600);
  assert.equal(db.prepare('SELECT count(*) n FROM space_messages').get().n,300);
  assert.equal(db.prepare('PRAGMA quick_check').get().quick_check,'ok');
  times.sort((a,b)=>a-b);
  console.log(JSON.stringify({people:accounts.length,groups:groups.length,push:streams.length,writerTransactions:600,messages:300,requests:times.length,p95ms:Math.round(times[Math.floor(times.length*.95)]),rssMiB:Math.round(process.memoryUsage().rss/1048576)}));
  db.close();
}finally{
  for(const {ac} of streams) ac.abort();
  server.closeAllConnections();
  await new Promise(r=>server.close(r));
  await rm(dir,{recursive:true,force:true});
}
