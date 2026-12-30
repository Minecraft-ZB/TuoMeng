import crypto from 'node:crypto';

export interface AnonymousMetricsSnapshot {
  totalKnownUsers: number;
  concurrentOnlineMembers: number;
  activeRooms: number;
  currentMaxMembersInRoom: number;
  peakMembersInRoom: number;
  peakConcurrentOnlineMembers: number;
  peakActiveRooms: number;
  maxMembersPerRoomLimit: number;
}

/**
 * In-memory anonymous capacity tracker.
 * Separates total unique users (salted irreversible hash), concurrent online connections,
 * active rooms, and max single-room occupancy without storing any PII or room names.
 */
export class AnonymousMetricsTracker {
  private readonly processSalt = crypto.randomBytes(16);
  private readonly seenUserHashes = new Set<string>();
  private readonly maxMembersPerRoomLimit: number;

  private concurrentOnlineMembers = 0;
  private activeRooms = 0;
  private currentMaxMembersInRoom = 0;
  private peakMembersInRoom = 0;
  private peakConcurrentOnlineMembers = 0;
  private peakActiveRooms = 0;

  constructor(maxMembersPerRoomLimit: number) {
    this.maxMembersPerRoomLimit = maxMembersPerRoomLimit;
  }

  public recordUserSeen(clientId: string): void {
    const hash = crypto
      .createHmac('sha256', this.processSalt)
      .update(clientId)
      .digest('hex')
      .slice(0, 24);
    this.seenUserHashes.add(hash);
  }

  public syncRoomStats(roomMemberCounts: Iterable<number>): void {
    let rooms = 0;
    let totalOnline = 0;
    let maxInRoom = 0;
    for (const count of roomMemberCounts) {
      if (count > 0) {
        rooms += 1;
        totalOnline += count;
        if (count > maxInRoom) {
          maxInRoom = count;
        }
      }
    }
    this.activeRooms = rooms;
    this.concurrentOnlineMembers = totalOnline;
    this.currentMaxMembersInRoom = maxInRoom;

    if (maxInRoom > this.peakMembersInRoom) {
      this.peakMembersInRoom = maxInRoom;
    }
    if (totalOnline > this.peakConcurrentOnlineMembers) {
      this.peakConcurrentOnlineMembers = totalOnline;
    }
    if (rooms > this.peakActiveRooms) {
      this.peakActiveRooms = rooms;
    }
  }

  public snapshot(): AnonymousMetricsSnapshot {
    return {
      totalKnownUsers: this.seenUserHashes.size,
      concurrentOnlineMembers: this.concurrentOnlineMembers,
      activeRooms: this.activeRooms,
      currentMaxMembersInRoom: this.currentMaxMembersInRoom,
      peakMembersInRoom: this.peakMembersInRoom,
      peakConcurrentOnlineMembers: this.peakConcurrentOnlineMembers,
      peakActiveRooms: this.peakActiveRooms,
      maxMembersPerRoomLimit: this.maxMembersPerRoomLimit,
    };
  }
}
