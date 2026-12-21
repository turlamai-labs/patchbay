// App state (zustand): active view, theme/language, hosts, snippets,
// tabs with panes, focused session, and the AI panel. Session output
// rings live here so the AI palette can use recent terminal context.

import { create } from 'zustand';
import { api, type HostProfile } from '@patchbay/core';
import { detectLang, translate, type Lang } from '../i18n';
import { serialFaultText } from '../utils';
import { toast } from './feedback';

export type ViewId =
  | 'hosts'
  | 'sftp'
  | 'forward'
  | 'snippets'
  | 'keys'
  | 'known'
  | 'tools'
  | 'settings';

export type Theme = 'light' | 'dark' | 'system';

// Per-serial-session monitor state (the embedded-workspace contract:
// each session owns its buffers, counters, encoding and history
// independently). Lives in the store so it survives pane re-keys when
// the terminal theme or font changes.
export interface SerialPrefs {
  sendMode: 'text' | 'hex';
  encoding: 'utf-8' | 'ascii';
  ending: 'none' | 'lf' | 'cr' | 'crlf';
  hexView: boolean;
  paused: boolean;
  regex: boolean;
  // Monitor-bar log affordances (DESIGN.md §日志): instant timestamps
  // on each received line and a persistent text/regex filter view.
  timestamps: boolean;
  filter: string;
  filterRegex: boolean;
  rx: number;
  tx: number;
  history: string[]; // cap 100; the picker shows the last 10
  intervalMs: number;
}

const defaultSerialPrefs = (): SerialPrefs => ({
  sendMode: 'text',
  encoding: 'utf-8',
  ending: 'crlf',
  hexView: false,
  paused: false,
  regex: false,
  timestamps: false,
  filter: '',
  filterRegex: false,
  rx: 0,
  tx: 0,
  history: [],
  intervalMs: 1000,
});

export interface Pane {
  sessionId: string;
  label: string;
  kind: string; // ssh | local | telnet | mosh | serial
  hostId?: string; // set when opened from a host (reconnect, overrides)
}

export interface Tab {
  id: string;
  panes: Pane[];
}

interface OutputRing {
  chunks: string[];
  size: number;
}

const RING_CHUNKS = 64;

let idSeq = 0;
const nextId = () => `t${Date.now().toString(36)}${(idSeq++).toString(36)}`;

function detectTheme(): Theme {
  const stored = localStorage.getItem('patchbay-theme');
  if (stored === 'light' || stored === 'dark' || stored === 'system') {
    return stored;
  }
  // A terminal tool defaults to its dark skin; system-follow stays
  // opt-in for people who want it.
  return 'dark';
}

export interface AppState {
  view: ViewId;
  lang: Lang;
  theme: Theme;

  hosts: HostProfile[];
  hostsLoaded: boolean;
  snippets: { id: string; name: string; command: string }[];
  presets: {
    id: string;
    label: string;
    model: string;
    'base-url': string;
    kind: string;
  }[];

  tabs: Tab[];
  activeTabId: string | null;
  focusedSessionId: string | null;

  aiPanelOpen: boolean;
  paletteOpen: boolean;
  shortcutsOpen: boolean;
  quickConnectOpen: boolean;
  outputRings: Record<string, OutputRing>;
  selections: Record<string, string>; // sessionId -> selected text
  broadcastTabs: Record<string, boolean>; // tabId -> broadcasting
  serial: Record<string, SerialPrefs>; // sessionId -> monitor state
  termThemeId: string;
  termFontSize: number;

  initSerial: (sessionId: string, prefs?: Partial<SerialPrefs>) => void;
  setSerial: (sessionId: string, patch: Partial<SerialPrefs>) => void;
  countSerialRx: (sessionId: string, bytes: number) => void;
  countSerialTx: (sessionId: string, bytes: number) => void;
  pushSerialHistory: (sessionId: string, text: string) => void;
  dropSerial: (sessionId: string) => void;

  setView: (v: ViewId) => void;
  setLang: (l: Lang) => void;
  setTheme: (t: Theme) => void;
  t: (key: string) => string;

  refreshHosts: () => Promise<void>;
  refreshSnippets: () => Promise<void>;
  refreshPresets: () => Promise<void>;

  openSession: (
    spec:
      | { 'host-id': string; label?: string }
      | { kind: 'local'; label?: string }
      | { host: string; port?: number; username?: string; label?: string }
      // quick raw-TCP / ADB-shell tabs (tools view console entries)
      | { kind: 'tcp'; host: string; port: number; label?: string }
      | { kind: 'adb-quick'; serial: string; label?: string },
    opts?: { split?: boolean },
  ) => Promise<void>;
  // Attach an already-open backend session (tools launch) as a new pane.
  attachSession: (session: { id: string; kind: string; label: string }) => void;
  closePane: (tabId: string, sessionId: string) => void;
  closeTab: (tabId: string) => void;
  reorderTabs: (from: number, to: number) => void;
  toggleBroadcast: (tabId: string) => void;
  focusSession: (sessionId: string) => void;

  setAiPanel: (open: boolean) => void;
  setPalette: (open: boolean) => void;
  setShortcutsOpen: (open: boolean) => void;
  setQuickConnect: (open: boolean) => void;
  setTermPrefs: (themeId: string, fontSize: number) => void;
  reconnectPane: (tabId: string, sessionId: string) => Promise<void>;
  appendOutput: (sessionId: string, text: string) => void;
  setPaneTitle: (sessionId: string, title: string) => void;
  setSelection: (sessionId: string, text: string) => void;
  recentOutput: (sessionId: string, maxChars?: number) => string;
}

export const useApp = create<AppState>((set, get) => ({
  view: 'hosts',
  lang: detectLang(),
  theme: detectTheme(),

  hosts: [],
  hostsLoaded: false,
  snippets: [],
  presets: [],

  tabs: [],
  activeTabId: null,
  focusedSessionId: null,

  aiPanelOpen: false,
  paletteOpen: false,
  shortcutsOpen: false,
  quickConnectOpen: false,
  outputRings: {},
  selections: {},
  broadcastTabs: {},
  serial: {},
  termThemeId: localStorage.getItem('patchbay-termtheme') ?? 'pilot-dark',
  // Contract default is 14 (DESIGN.md §视觉); a stored value wins.
  termFontSize: Number(localStorage.getItem('patchbay-fontsize') ?? 14) || 14,

  initSerial: (sessionId, prefs) => {
    const serial = { ...get().serial };
    if (!serial[sessionId]) {
      serial[sessionId] = { ...defaultSerialPrefs(), ...prefs };
      set({ serial });
    }
  },

  setSerial: (sessionId, patch) => {
    const serial = { ...get().serial };
    serial[sessionId] = { ...(serial[sessionId] ?? defaultSerialPrefs()), ...patch };
    set({ serial });
  },

  countSerialRx: (sessionId, bytes) => {
    const cur = get().serial[sessionId];
    if (!cur) return;
    get().setSerial(sessionId, { rx: cur.rx + bytes });
  },

  countSerialTx: (sessionId, bytes) => {
    const cur = get().serial[sessionId];
    if (!cur) return;
    get().setSerial(sessionId, { tx: cur.tx + bytes });
  },

  pushSerialHistory: (sessionId, text) => {
    const cur = get().serial[sessionId];
    if (!cur || cur.history.at(-1) === text) return;
    const history = [...cur.history, text];
    while (history.length > 100) history.shift();
    get().setSerial(sessionId, { history });
  },

  dropSerial: (sessionId) => {
    const serial = { ...get().serial };
    delete serial[sessionId];
    set({ serial });
  },

  setView: (v) => set({ view: v }),

  setLang: (l) => {
    localStorage.setItem('patchbay-lang', l);
    set({ lang: l });
  },

  setTheme: (t) => {
    localStorage.setItem('patchbay-theme', t);
    set({ theme: t });
  },

  t: (key) => translate(get().lang, key),

  refreshHosts: async () => {
    try {
      const { hosts } = await api.hostsList();
      set({ hosts, hostsLoaded: true });
    } catch {
      set({ hostsLoaded: true });
    }
  },

  refreshSnippets: async () => {
    try {
      const { snippets } = await api.snippetsList();
      set({ snippets });
    } catch {
      // backend absent (vite-only dev); leave empty
    }
  },

  refreshPresets: async () => {
    try {
      const { presets } = await api.aiPresets();
      set({ presets });
    } catch {
      // backend absent; settings view falls back to typed-in values
    }
  },

  openSession: async (spec, opts) => {
    const active = get().tabs.find((t) => t.id === get().activeTabId);
    const splitInto = opts?.split && active ? active : null;
    try {
      let body: Record<string, unknown>;
      if ('host-id' in spec) {
        body = { 'host-id': spec['host-id'], cols: 120, rows: 30 };
      } else if ('kind' in spec && spec.kind === 'tcp') {
        // raw TCP console (OpenOCD telnet, RTT)
        body = {
          kind: 'tcp',
          host: spec.host,
          port: spec.port,
          label: spec.label ?? `tcp ${spec.host}:${spec.port}`,
          cols: 120,
          rows: 30,
        };
      } else if ('kind' in spec && spec.kind === 'adb-quick') {
        body = {
          kind: 'adb',
          host: spec.serial,
          label: spec.label ?? spec.serial,
          cols: 120,
          rows: 30,
        };
      } else if ('kind' in spec && spec.kind === 'local') {
        body = { kind: 'local', cols: 120, rows: 30 };
      } else if ('host' in spec) {
        // quick connect: direct profile, nothing saved
        body = {
          host: spec.host,
          port: spec.port ?? 22,
          username: spec.username ?? '',
          label: spec.label ?? spec.host,
          cols: 120,
          rows: 30,
        };
      } else {
        body = { kind: 'local', cols: 120, rows: 30 };
      }
      const session = await api.terminalOpen(body as Parameters<typeof api.terminalOpen>[0]);
      const hostId = 'host-id' in spec ? spec['host-id'] : undefined;
      const pane: Pane = {
        sessionId: session.id,
        label: session.label,
        kind: session.kind,
        hostId,
      };
      // Startup command: sent into the session right after it opens.
      if (hostId) {
        const host = get().hosts.find((h) => h.id === hostId);
        const snippet = host?.['startup-snippet']?.trim();
        if (snippet) {
          setTimeout(() => {
            void api
              .terminalInput(session.id, snippet.endsWith('\n') ? snippet : `${snippet}\n`)
              .catch(() => undefined);
          }, 600);
        }
      }
      if (splitInto) {
        set({
          tabs: get().tabs.map((t) =>
            t.id === splitInto.id ? { ...t, panes: [...t.panes, pane] } : t,
          ),
          focusedSessionId: pane.sessionId,
        });
      } else {
        const tab: Tab = { id: nextId(), panes: [pane] };
        set({
          tabs: [...get().tabs, tab],
          activeTabId: tab.id,
          focusedSessionId: pane.sessionId,
        });
      }
    } catch (e) {
      console.error('open session failed', e);
      // Open failures must not be silent: the backend embeds a fault
      // classification for serial (busy / no-access / not-present) —
      // surface the matching recovery guidance when present.
      toast(serialFaultText(get().lang, e) ?? String(e).slice(0, 160), {
        error: true,
      });
    }
  },

  // Attach an already-open backend session (tools launch) as a new pane.
  attachSession: (session) => {
    const tab: Tab = {
      id: nextId(),
      panes: [
        {
          sessionId: session.id,
          label: session.label,
          kind: session.kind,
        },
      ],
    };
    set({
      tabs: [...get().tabs, tab],
      activeTabId: tab.id,
      focusedSessionId: session.id,
    });
  },

  closePane: (tabId, sessionId) => {
    void api.terminalClose(sessionId).catch(() => undefined);
    get().dropSerial(sessionId);
    const tabs = get()
      .tabs.map((t) =>
        t.id === tabId
          ? { ...t, panes: t.panes.filter((p) => p.sessionId !== sessionId) }
          : t,
      )
      .filter((t) => t.panes.length > 0);
    const activeTabId =
      tabs.find((t) => t.id === get().activeTabId)?.id ?? tabs.at(-1)?.id ?? null;
    set({ tabs, activeTabId });
    if (get().focusedSessionId === sessionId) {
      set({ focusedSessionId: activeTabId ? (tabs.find((t) => t.id === activeTabId)?.panes.at(-1)?.sessionId ?? null) : null });
    }
  },

  toggleBroadcast: (tabId) => {
    set({
      broadcastTabs: {
        ...get().broadcastTabs,
        [tabId]: !get().broadcastTabs[tabId],
      },
    });
  },

  reorderTabs: (from, to) => {
    const tabs = [...get().tabs];
    const [moved] = tabs.splice(from, 1);
    tabs.splice(to, 0, moved);
    set({ tabs });
  },

  closeTab: (tabId) => {
    const tab = get().tabs.find((t) => t.id === tabId);
    if (!tab) return;
    for (const p of tab.panes) {
      void api.terminalClose(p.sessionId).catch(() => undefined);
      get().dropSerial(p.sessionId);
    }
    const tabs = get().tabs.filter((t) => t.id !== tabId);
    const activeTabId =
      get().activeTabId === tabId
        ? (tabs.at(-1)?.id ?? null)
        : get().activeTabId;
    set({ tabs, activeTabId });
  },

  focusSession: (sessionId) => set({ focusedSessionId: sessionId }),

  setAiPanel: (open) => set({ aiPanelOpen: open }),
  setPalette: (open) => set({ paletteOpen: open }),
  setShortcutsOpen: (open) => set({ shortcutsOpen: open }),
  setQuickConnect: (open) => set({ quickConnectOpen: open }),

  setTermPrefs: (themeId, fontSize) => {
    localStorage.setItem('patchbay-termtheme', themeId);
    localStorage.setItem('patchbay-fontsize', String(fontSize));
    set({ termThemeId: themeId, termFontSize: fontSize });
  },

  reconnectPane: async (tabId, sessionId) => {
    const tab = get().tabs.find((t) => t.id === tabId);
    const old = tab?.panes.find((p) => p.sessionId === sessionId);
    if (!tab || !old) return;
    // Close the dead pane, then open a fresh one into the same tab.
    const hadPanes = tab.panes.length > 1;
    get().closePane(tabId, sessionId);
    await get().openSession(
      old.hostId
        ? { 'host-id': old.hostId, label: old.label }
        : { kind: 'local', label: old.label },
      { split: hadPanes && get().tabs.some((t) => t.id === tabId) },
    );
  },

  setPaneTitle: (sessionId, title) => {
    if (!title.trim()) return;
    set({
      tabs: get().tabs.map((t) => ({
        ...t,
        panes: t.panes.map((p) =>
          p.sessionId === sessionId ? { ...p, label: title } : p,
        ),
      })),
    });
  },

  appendOutput: (sessionId, text) => {
    if (!text) return;
    const rings = { ...get().outputRings };
    const ring = rings[sessionId] ?? { chunks: [], size: 0 };
    const chunks = [...ring.chunks, text];
    while (chunks.length > RING_CHUNKS) chunks.shift();
    rings[sessionId] = { chunks, size: ring.size + text.length };
    set({ outputRings: rings });
  },

  setSelection: (sessionId, text) => {
    set({ selections: { ...get().selections, [sessionId]: text } });
  },

  recentOutput: (sessionId, maxChars = 6000) => {
    const ring = get().outputRings[sessionId];
    if (!ring) return '';
    return ring.chunks.join('').slice(-maxChars);
  },
}));
