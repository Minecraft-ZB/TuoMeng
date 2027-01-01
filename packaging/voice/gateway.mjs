import {createServer,request} from 'node:http';
import {pathToFileURL} from 'node:url';
import {pipeline} from 'node:stream';
import {attachVoicePath} from './voice-path.mjs';
import {validateRoom} from './validate-room.mjs';

// HTTP shares the public path for backwards compatibility only. Its file
// handling, rate limiting and authentication run in the download service.
export function gateway({path='/dreamlink-download', port=8781, host='download', verify=validateRoom}={}){
  const server=createServer((req,res)=>{
    if(req.url!==path || !['GET','POST','HEAD'].includes(req.method)){
      res.writeHead(404).end();
      return;
    }
    if (req.headers.authorization) {
      res.writeHead(400).end();
      return;
    }
    const headers={};
    for (const key of ['content-length','content-type','origin','x-real-ip','range','if-range']){
      if(req.headers[key]!==undefined)headers[key]=req.headers[key];
    }
    const upstream=request({hostname:host,port,path,method:req.method,headers},response=>{
      const forwarded={...response.headers};
      for(const key of ['connection','keep-alive','transfer-encoding','upgrade'])delete forwarded[key];
      res.writeHead(response.statusCode,forwarded);
      pipeline(response,res,()=>upstream.destroy());
    });
    const abort=()=>upstream.destroy();
    upstream.once('error',()=>{
      if(!res.headersSent)res.writeHead(503,{'Retry-After':'5'}).end();
      else res.destroy();
    });
    upstream.setTimeout(30000,abort);
    req.once('aborted',abort);
    res.once('close',abort);
    req.pipe(upstream);
  });
  server.requestTimeout=15000;
  const voice=attachVoicePath(server,{path,verify});
  return {server,voice};
}
if (process.argv[1] && import.meta.url===pathToFileURL(process.argv[1]).href) {
  const {server,voice}=gateway({path:process.env.TUOMENG_VOICE_PATH||'/dreamlink-download'});
  process.once('SIGTERM',()=>{voice.close();server.close();});
  server.listen(8781,'0.0.0.0');
}
