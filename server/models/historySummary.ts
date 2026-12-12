// Pure: one session's events → its History row (no database access, so it is unit-testable).
import type { Event } from '../types';

export interface HistorySummary {
  id: string;
  cwd: string;
  firstSeen: number;
  lastSeen: number;
  events: number;
  tools: number;
  fails: number;
  prompts: number;
  subs: number;
  firstPrompt: string;
  lastPrompt: string;
  ended: boolean;
  result: string;
}

// One session's events (oldest first) → its History row.
export function summarizeSession(id: string, events: Event[]): HistorySummary {
  const s: HistorySummary = {
    id,
    cwd: '',
    firstSeen: 0,
    lastSeen: 0,
    events: 0,
    tools: 0,
    fails: 0,
    prompts: 0,
    subs: 0,
    firstPrompt: '',
    lastPrompt: '',
    ended: false,
    result: '',
  };
  for (const e of events) {
    const nl = String(e.hook_event_name || '').toLowerCase();
    if (e.cwd) s.cwd = e.cwd;
    if (e.received_at) {
      if (!s.firstSeen || e.received_at < s.firstSeen) s.firstSeen = e.received_at;
      if (e.received_at > s.lastSeen) s.lastSeen = e.received_at;
    }
    s.events++;
    if (nl.includes('pretooluse')) s.tools++;
    if (nl.includes('posttooluse') && (nl.endsWith('failure') || e.tool_response?.is_error)) s.fails++;
    if (nl === 'userpromptsubmit' || nl === 'beforesubmitprompt') {
      s.prompts++;
      const p = String(e.prompt || '')
        .replace(/\s+/g, ' ')
        .trim()
        .slice(0, 200);
      if (!s.firstPrompt) s.firstPrompt = p;
      if (p) s.lastPrompt = p;
    }
    if (nl.includes('subagentstart')) s.subs++;
    if (nl.includes('sessionend')) s.ended = true;
    if ((nl === 'stop' || nl.includes('subagentstop')) && e.last_assistant_message)
      s.result = String(e.last_assistant_message).replace(/\s+/g, ' ').trim().slice(0, 300);
  }
  return s;
}
