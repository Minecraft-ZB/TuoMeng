import type { Actor } from './space-service.js';

// A nickname is not a unique identity. A deliberate @name#suffix
// disambiguates duplicates without changing existing plain-text messages.
export function mentionTargets(text: string, members: Actor[]): Set<Actor> {
  const names = new Map<string, Actor | null>();
  let longest = 0;
  for (const actor of members) {
    for (const label of [actor.nickname, actor.nickname + '#' + actor.id.slice(-8)]) {
      if (!label) continue;
      names.set(label, names.has(label) ? null : actor);
      longest = Math.max(longest, label.length);
    }
  }
  const recipients = new Set<Actor>();
  let offset = 0;
  while (offset < text.length) {
    const at = text.indexOf('@', offset);
    if (at < 0) break;
    offset = at + 1;
    if (at > 0 && /[\w.+@-]/u.test(text[at - 1]!)) continue;
    // Prefer the longest known name, including a display name with spaces.
    for (let end = Math.min(text.length, offset + longest); end > offset; end--) {
      if (end < text.length && !/[\s,.;:!?，。；：！？、（）()\[\]{}“”「」]/u.test(text[end]!)) continue;
      const member = names.get(text.slice(offset, end));
      if (member === undefined) continue;
      if (member) recipients.add(member);
      offset = end;
      break;
    }
  }
  return recipients;
}
