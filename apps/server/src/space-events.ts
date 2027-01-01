import type { ServerResponse } from 'node:http';
import { Errors } from './errors.js';
type Client = { res:ServerResponse; account:string; space:string; check:(channel?:string)=>boolean };
export class SpaceEvents {
  private clients=new Set<Client>();
  private pending=new Map<string,NodeJS.Timeout>();
  private ping=setInterval(()=>{
    for(const c of this.clients)this.emit(c,'ping');
  },15000).unref();
  private emit(c:Client, event:string, channel?:string){
    try{
      if(!c.check() || c.res.writableLength>16384){ c.res.end(); return; }
      if(channel && !c.check(channel))return;
      c.res.write('data: '+event+'\n\n');
    }catch{ c.res.end(); }
  }
  open(client:Client){
    const {res,account}=client;
    if(!client.check())throw Errors.unauthorized();
    const old=[...this.clients].filter(c=>c.account===account);
    if(old.length>=8)old[0]!.res.end();
    res.writeHead(200,{'Content-Type':'text/event-stream; charset=utf-8',
      'Cache-Control':'private, no-store, no-transform','X-Accel-Buffering':'no'});
    this.clients.add(client);
    res.once('close',()=>this.clients.delete(client));
    this.emit(client,'ready');
  }
  // Coalesce bursts. No account names, message bodies, invite codes or
  // access decisions travel on this stream. Readers fetch authorized state.
  notify(space?:string,channel?:string){
    if(!this.clients.size)return;
    const key=(space??'*')+'/'+(channel??'');
    if(this.pending.has(key))return;
    this.pending.set(key,setTimeout(()=>{
      this.pending.delete(key);
      for(const c of this.clients)if(!space||space===c.space){
        this.emit(c,channel?'chat/'+channel:'space',channel);
      }
    },120).unref());
  }
  close(){
    clearInterval(this.ping);
    for(const timer of this.pending.values())clearTimeout(timer);
    this.pending.clear();
    for(const c of this.clients)c.res.end();
    this.clients.clear();
  }
}
