import test from 'node:test';
import assert from 'node:assert/strict';
import {createServer} from 'node:http';
import {once} from 'node:events';
import {gateway} from './gateway.mjs';
test('voice and downloads have separate handlers, preserve Range and reject unknown paths',async t=>{
  const file=createServer((req,res)=>{
    assert.equal(req.headers.range,'bytes=2-3');
    res.writeHead(206,{'Content-Range':'bytes 2-3/4'}).end('cd');
  });
  file.listen(0,'127.0.0.1');await once(file,'listening');
  const {server,voice}=gateway({host:'127.0.0.1',port:file.address().port});
  server.listen(0,'127.0.0.1');await once(server,'listening');
  t.after(()=>{voice.close();server.close();file.close();});
  const url='http://127.0.0.1:'+server.address().port+'/dreamlink-download';
  const res=await fetch(url,{headers:{range:'bytes=2-3'}});
  assert.equal(res.status,206);
  assert.equal(await res.text(),'cd');
  assert.equal((await fetch(url+'/missing')).status,404);
  assert.equal((await fetch(url,{headers:{authorization:'Bearer unused'}})).status,400);
});
