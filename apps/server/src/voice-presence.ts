import { DisplayAudioPresence } from './display-audio-presence.js';
import type { LiveKitGateway } from './livekit.js';
import type { RoomRecord,RoomMember } from './room-service.js';

// Absence and lease expiry are distinct. A suspended phone can reclaim its
// own seat during the renewal grace period without taking another device's.
export class VoicePresence {
  private readonly signals = new WeakMap<RoomMember,{at:number; misses:number}>();
  private readonly retries=new Set<NodeJS.Timeout>();
  private checking=false;
  private closed=false;
  readonly playback: DisplayAudioPresence;
  constructor(private livekit:LiveKitGateway,private now:()=>number){
    this.playback = new DisplayAudioPresence(livekit, now);
  }
  touch(member:RoomMember) {this.signals.set(member,{at:this.now(),misses:0});}
  visible(member:RoomMember) {return (this.signals.get(member)?.misses??0)<2;}
  async sweep(rooms: Iterable<RoomRecord>,skip:(id:string)=>boolean) {
    if(this.closed || this.checking)return;
    this.checking=true;
    try{
      const jobs: (()=>Promise<void>)[]=[];
      for(const room of rooms) for(const member of room.members.values()){
        if(!this.livekit.participantConnected)continue;
        const id=member.participantId;
        const state=this.signals.get(member)??{at:Date.parse(member.joinedAt),misses:0};
        if(this.now()-state.at<20000 || skip(id))continue;
        this.signals.set(member,state);
        jobs.push(async()=>{
          const present=await this.livekit.participantConnected!(room.roomId,id).catch(()=>undefined);
          if(this.closed || state!==this.signals.get(member) || room.members.get(id)!==member || skip(id))return;
          if(present===false)state.misses++;
          else if(present)this.touch(member);
          // No answer from the media service is neither a leave nor a return.
        });
      }
      this.playback.collect(jobs);
      // Never burst hundreds of admin requests into a busy media node.
      await Promise.all(Array.from({length:4},async()=>{while(!this.closed && jobs.length)await jobs.shift()!();}));
    }finally{this.checking=false;}
  }
  retryRemoval(roomId:string,id:string,ms:number){
    if(this.closed)return;
    const timer=setTimeout(()=>{
      this.retries.delete(timer);
      void this.livekit.removeParticipant(roomId,id).catch(()=>console.warn('voice.cleanup.retry_failed'));
    },ms).unref();
    this.retries.add(timer);
  }
  close(){
    this.closed=true;
    this.playback.close();
    for(const timer of this.retries)clearTimeout(timer);
    this.retries.clear();
  }
}
