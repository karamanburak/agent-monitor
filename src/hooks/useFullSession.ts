import { useEffect } from 'react';
import { useStore } from 'react-redux';
import { getSessionEvents } from '../lib/api';
import { canHydrate, fullSession } from '../lib/ingest';
import type { RootState } from '../store';
import { useAppDispatch } from '../store/hooks';
import { sessionHydrated } from '../store/sessionsSlice';

const MAX_TRIES = 3;

// The live stream replays only the most recent events across all sessions, so a long
// session arrives without its beginning. Once per opened session, fetch its complete log,
// rebuild it outside the reducer and swap it in; live events then keep extending it.
export function useFullSession(id: string, isFull: boolean): void {
  const dispatch = useAppDispatch();
  const store = useStore<RootState>();
  useEffect(() => {
    if (isFull) return;
    let cancelled = false;
    (async () => {
      for (let i = 0; i < MAX_TRIES && !cancelled; i++) {
        let full = null;
        try {
          full = fullSession(id, (await getSessionEvents(id)).events || []);
        } catch {
          return; // server unreachable — the live tail stays on screen
        }
        if (cancelled || !full) return;
        // an event landed during the fetch → the rebuild is already stale, fetch again
        if (canHydrate(store.getState().sessions.sessions[id], full)) {
          dispatch(sessionHydrated(full));
          return;
        }
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [id, isFull, dispatch, store]);
}
