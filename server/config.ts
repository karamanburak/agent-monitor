import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const dir = path.dirname(fileURLToPath(import.meta.url));

export const ROOT = path.join(dir, '..');

export const PORT = Number(process.env.PORT) || 3456;
export const HISTORY_LIMIT = 1000;

// AGENT_MONITOR_DB points the event log elsewhere (the e2e smoke test uses a throwaway file)
export const DB_FILE = process.env.AGENT_MONITOR_DB || path.join(ROOT, 'events.db');

// Sessions with no activity for this many days are deleted (on boot, then daily).
// RETENTION_DAYS=0 keeps everything; any other number overrides the default.
export const DEFAULT_RETENTION_DAYS = 90;
export function retentionDays(raw: string | undefined, fallback = DEFAULT_RETENTION_DAYS): number {
  if (raw === undefined || raw.trim() === '') return fallback;
  const n = Number(raw);
  return Number.isFinite(n) && n >= 0 ? n : fallback;
}
export const RETENTION_DAYS = retentionDays(process.env.RETENTION_DAYS);

export const MAX_FIELD_CHARS = Number(process.env.MAX_FIELD_CHARS) || 20000;

export const SCAN_EVERY_MS = 60000;

export const PROJECTS_DIR = path.join(os.homedir(), '.claude', 'projects');
