import { Errors } from './errors.js';
import { displayId, type LiveKitGateway } from './livekit.js';

interface Playback {
  roomId: string;
  owner: string;
  next: number;
  until: number;
  misses: number;
  retiring: boolean;
  restored: boolean;
  removal?: Promise<void>;
}

const interval = 10_000;
const handshake = 3_000;

// The audio peer has a different transport from the picture. Track only
// authorized playback, outside the room roster, until the last possible join.
export class DisplayAudioPresence {
  private readonly watches = new Map<string, Playback>();
  private closed = false;

  constructor(private livekit: LiveKitGateway, private now: () => number) {}

  // On room service restart the seat survives but no tickets are persisted.
  // Check whether an eligible restored phone actually has an audio connection.
  restore(roomId: string, owner: string, muted: boolean, ttlSeconds: number) {
    if (this.closed) return;
    this.watches.set(owner, {
      roomId, owner, next: this.now(), until: this.now() + ttlSeconds * 1000 + handshake,
      misses: 0, retiring: muted, restored: !muted,
    });
  }

  async issued(roomId: string, owner: string, ttlSeconds: number, allowed: () => void) {
    // Successive shares on the same voice connection reuse the auxiliary ID.
    // A removal already sent to LiveKit must finish before returning the next ticket.
    while (true) {
      const pending = this.watches.get(owner)?.removal;
      if (!pending) break;
      await pending;
    }
    if (this.closed) throw Errors.livekitUnavailable();
    allowed();
    this.watches.set(owner, {
      roomId, owner, next: this.now() + interval, until: this.now() + ttlSeconds * 1000 + handshake,
      misses: 0, retiring: false, restored: false,
    });
  }

  async stop(owner: string) {
    const state = this.watches.get(owner);
    if (!state || this.closed) return;
    state.retiring = true;
    state.next = this.now() + handshake;
    state.until = Math.max(state.until, state.next);
    await this.remove(state);
  }

  private remove(state: Playback): Promise<void> {
    if (!state.removal) {
      state.removal = this.livekit.removeParticipant(state.roomId, displayId(state.owner))
        .finally(() => { state.removal = undefined; });
    }
    return state.removal;
  }

  // Use the same bounded workers as ordinary voice presence. No per-phone
  // interval, no persistent credentials and no extra polling for voice-only seats.
  collect(jobs: (() => Promise<void>)[]) {
    for (const state of this.watches.values()) {
      if (state.next <= this.now() && !state.removal) jobs.push(() => this.check(state));
    }
  }

  private async check(state: Playback) {
    const { owner, roomId } = state;
    const current = () => !this.closed && this.watches.get(owner) === state;
    if (!current() || state.removal || state.next > this.now()) return;
    state.next = this.now() + interval;
    try {
      if (state.retiring) {
        // Remove once after the in-flight handshake and once at the end
        // of the short ticket's lifetime. A new ticket replaces this state.
        const final = this.now() >= state.until;
        await this.remove(state);
        if (!current()) return;
        if (final) this.watches.delete(owner);
        else state.next = state.until;
        return;
      }
      if (state.restored && this.livekit.participantConnected) {
        const joined = await this.livekit.participantConnected(roomId, displayId(owner));
        if (!current() || state.retiring) return;
        if (joined === undefined) return;
        if (!joined) {
          if (this.now() >= state.until) this.watches.delete(owner);
          else state.next = state.until;
          return;
        }
        state.restored = false;
      }
      const sharing = await this.livekit.sharingScreen?.(roomId, owner);
      if (!current() || state.retiring) return;
      // Require two separate definite absences. A failed probe, a resuming
      // transport or a new grant cannot count towards an old shutdown.
      state.misses = sharing === false ? state.misses + 1 : 0;
      if (state.misses >= 2) await this.stop(owner);
    } catch {
      if (!current()) return;
      state.misses = 0;
      if (state.retiring) {
        console.warn('voice.cleanup.display_retry_failed');
        // Bound failed cleanup even if the media node stays unavailable.
        // Every ticket has expired and several follow-ups have been attempted.
        if (this.now() >= state.until + 3 * interval) this.watches.delete(owner);
        else state.next = this.now() + interval;
      }
    }
  }

  close() {
    this.closed = true;
    this.watches.clear();
  }
}
