import { createSlice, type PayloadAction } from '@reduxjs/toolkit';

export type ViewMode = 'list' | 'trace';
export type RailStatus = 'all' | 'needs' | 'working' | 'failed';

export interface UiState {
  selectedId: string | null;
  userPinned: boolean;
  viewMode: ViewMode;
  failOnly: boolean;
  railQuery: string;
  railStatus: RailStatus;
  connected: boolean;
  // progressive disclosure: extras stay out of the default view (Settings toggles them)
  showTokens: boolean;
  // app for new terminals ("Open terminal here" / "Resume"): 'auto' = the one the session ran in
  termApp: string;
}

const savedView = ((): ViewMode => {
  try {
    return localStorage.getItem('tlview') === 'trace' ? 'trace' : 'list';
  } catch {
    return 'list';
  }
})();

const savedFlag = (key: string, dflt: boolean): boolean => {
  try {
    const v = localStorage.getItem(key);
    return v === null ? dflt : v === '1';
  } catch {
    return dflt;
  }
};

const initialState: UiState = {
  selectedId: null,
  userPinned: false,
  viewMode: savedView,
  failOnly: false,
  railQuery: '',
  railStatus: 'all',
  connected: false,
  showTokens: savedFlag('showtokens', true),
  termApp: (() => {
    try {
      return localStorage.getItem('termapp') || 'auto';
    } catch {
      return 'auto';
    }
  })(),
};

const persistFlag = (key: string, on: boolean) => {
  try {
    localStorage.setItem(key, on ? '1' : '0');
  } catch {
    /* ignore */
  }
};

const uiSlice = createSlice({
  name: 'ui',
  initialState,
  reducers: {
    selectSession(state, action: PayloadAction<string>) {
      state.selectedId = action.payload;
      state.userPinned = true;
    },
    // auto-follow: does not pin
    autoSelect(state, action: PayloadAction<string | null>) {
      state.selectedId = action.payload;
    },
    setUserPinned(state, action: PayloadAction<boolean>) {
      state.userPinned = action.payload;
    },
    setViewMode(state, action: PayloadAction<ViewMode>) {
      state.viewMode = action.payload;
      try {
        localStorage.setItem('tlview', action.payload);
      } catch {
        /* ignore */
      }
    },
    setFailOnly(state, action: PayloadAction<boolean>) {
      state.failOnly = action.payload;
    },
    setRailQuery(state, action: PayloadAction<string>) {
      state.railQuery = action.payload.trim().toLowerCase();
    },
    setRailStatus(state, action: PayloadAction<RailStatus>) {
      state.railStatus = action.payload;
    },
    setConnected(state, action: PayloadAction<boolean>) {
      state.connected = action.payload;
    },
    toggleTokens(state) {
      state.showTokens = !state.showTokens;
      persistFlag('showtokens', state.showTokens);
    },
    setTermApp(state, action: PayloadAction<string>) {
      state.termApp = action.payload;
      try {
        localStorage.setItem('termapp', action.payload);
      } catch {
        /* ignore */
      }
    },
  },
});

export const {
  selectSession,
  autoSelect,
  setUserPinned,
  setViewMode,
  setFailOnly,
  setRailQuery,
  setRailStatus,
  setConnected,
  toggleTokens,
  setTermApp,
} = uiSlice.actions;
export default uiSlice.reducer;
