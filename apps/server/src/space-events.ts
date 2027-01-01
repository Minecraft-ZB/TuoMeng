import type { ServerResponse } from 'node:http';
import { Errors } from './errors.js';
type Client = { res:ServerResponse; account:string; space:string; check:(channel?:string)=>boolean };
export class SpaceEvents {
  private clients=new Set<Client>();
  private pending=new Map<string,NodeJS.Timeout>();
  private queue: Array<{receivers:Client[]; offset:number; event:string; channel?:string}> = [];
  private work?: NodeJS.Immediate;
  private ping=setInterval(()=>this.broadcast('ping'),15000).unref();
  // Bound synchronous SQLite and socket work per tick. Check access at
  // delivery, including for clients waiting behind an earlier broadcast.
  private broadcast(event:string, space?:string, channel?:string){
    const receivers = [...this.clients].filter(c => !space || space === c.space);
    if (!receivers.length) return;
    this.queue.push({receivers,offset:0,event,...(channel ? {channel} : {})});
    this.work ??= setImmediate(this.flush);
  }
  private flush = () => {
    const until = performance.now() + 2;
    for(let i=0; i<8 && this.queue.length; i++){
      const job = this.queue[0]!;
      const client = job.receivers[job.offset++]!;
      if(this.clients.has(client) && !client.res.writableEnded) {
        this.emit(client,job.event,job.channel);
      }
      if(job.offset === job.receivers.length) this.queue.shift();
      if(performance.now() >= until) break;
    }
    this.work = this.queue.length ? setImmediate(this.flush) : undefined;
  };
  private emit(c:Client, event:string, channel?:string){
    try{
      if(c.res.writableLength>16384){ c.res.end(); return; }
      if(!c.check(channel)){
        if(!channel)c.res.end();
        return;
      }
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
      this.broadcast(channel?'chat/'+channel:'space',space,channel);
    },120).unref());
  }
  close(){
    clearInterval(this.ping);
    if(this.work)clearImmediate(this.work);
    this.queue.length=0;
    for(const timer of this.pending.values())clearTimeout(timer);
    this.pending.clear();
    for(const c of this.clients)c.res.end();
    this.clients.clear();
  }
}
