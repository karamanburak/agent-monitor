// Past-session browse & replay. Summaries are cached per session and keyed by a cheap
// row signature, so a new event re-reads only the session it belongs to — not all 300.
import { eventsForSession, recentSessionSigs } from './db';
import { type HistorySummary, summarizeSession } from './historySummary';
import type { Event } from '../types';

const HISTORY_SESSIONS = 300;

let cache = new Map<string, { sig: string; summary: HistorySummary }>();

export function buildHistory(): HistorySummary[] {
  const next = new Map<string, { sig: string; summary: HistorySummary }>();
  for (const { id, sig } of recentSessionSigs(HISTORY_SESSIONS)) {
    const hit = cache.get(id);
    next.set(id, hit && hit.sig === sig ? hit : { sig, summary: summarizeSession(id, eventsForSession(id)) });
  }
  cache = next; // sessions that fell out of the newest 300 are dropped with the old map
  return [...next.values()].map((c) => c.summary).sort((a, b) => b.lastSeen - a.lastSeen);
}

export function sessionEvents(id: string): Event[] {
  return eventsForSession(id).slice(-8000); // bound the payload for a very long session
}
