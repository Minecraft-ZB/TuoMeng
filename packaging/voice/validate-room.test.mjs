import test from 'node:test';
import assert from 'node:assert/strict';
import {validateRoom} from './validate-room.mjs';

test('the local shape check never replaces the room authority',async()=>{
 const fake=(p)=>['test',Buffer.from(JSON.stringify(p)).toString('base64url'),'test'].join('.');
 const claims={exp:100,sub:'participant',video:{roomJoin:true,room:'test'}};
 const token=fake(claims);
 let calls=0;
 const ok=async (url,config)=>{
   calls++;
   assert.equal(url,'http://livekit:7880/rtc/validate');
   assert.equal(config.headers.authorization,'Bearer '+token);
   assert.equal(config.redirect,'error');
   return new Response('success');
 };
 for(const item of [null,'',fake({}),fake({...claims,exp:99}),fake({...claims,video:{}})]){
   assert.equal(await validateRoom(item,ok,99000),false);
 }
 assert.equal(calls,0);
 assert.equal(await validateRoom(token,ok,99000),true);
 assert.equal(calls,1);
 assert.equal(await validateRoom(token,async()=>new Response('denied',{status:401}),99000),false);
 assert.equal(await validateRoom(token,async()=>new Response('wrong service'),99000),false);
 assert.equal(await validateRoom(token,async()=>{throw Error('offline')},99000),false);
});
