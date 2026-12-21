// Terminal pane: one xterm.js instance bound to one backend session.
// Output rides the streaming byte channel; input and resize ride typed
// invokes. Theme/font come from the app settings (per-host font-size
// override wins). Includes in-pane search, clickable links, copy on
// select, and a reconnect affordance when the stream ends. Theme or
// font changes re-key the whole pane (xterm options are immutable here
// by design — a fresh instance is simpler and leak-free).

import '@xterm/xterm/css/xterm.css';
import { useCallback, useEffect, useRef, useState } from 'react';
import { FitAddon } from '@xterm/addon-fit';
import { SearchAddon } from '@xterm/addon-search';
import { WebLinksAddon } from '@xterm/addon-web-links';
import { Terminal } from '@xterm/xterm';
import { api, apiStream, findTermTheme } from '@patchbay/core';
import { useApp, type AppState } from './state/store';
import { Icon } from './components/Icon';
import SerialControls, { hexDump, serialDefaultsFromHost } from './components/SerialControls';
import { serialFaultText } from './utils';

export interface TerminalPaneProps {
  sessionId: string;
  focused: boolean;
  onClose: () => void;
  onReconnect?: () => void;
}

export default function TerminalPane({
  sessionId,
  focused,
  onClose,
  onReconnect,
}: TerminalPaneProps) {
  const containerRef = useRef<HTMLDivElement>(null);
  const closedRef = useRef(false);
  const searchRef = useRef<HTMLInputElement>(null);
  const addonRef = useRef<SearchAddon | null>(null);
  const [streamEnded, setStreamEnded] = useState(false);
  const [searchOpen, setSearchOpen] = useState(false);
  const [searchText, setSearchText] = useState('');
  const [regexSearch, setRegexSearch] = useState(false);
  const [paused, setPaused] = useState(false);
  const [copied, setCopied] = useState(false);
  const [logging, setLogging] = useState(false);
  const [recording, setRecording] = useState(false);
  const [evidenceSaved, setEvidenceSaved] = useState(false);

  const saveEvidence = async () => {
    try {
      const ev = await api.terminalEvidence(sessionId);
      const blob = new Blob(
        [JSON.stringify(ev, null, 2)],
        { type: 'application/json' },
      );
      const url = URL.createObjectURL(blob);
      const a = document.createElement('a');
      a.href = url;
      a.download = `patchbay-evidence-${ev.sha1.slice(0, 8)}.json`;
      a.click();
      URL.revokeObjectURL(url);
      setEvidenceSaved(true);
      setTimeout(() => setEvidenceSaved(false), 1200);
    } catch {
      // evidence export is best-effort
    }
  };

  const pane = useApp(
    (s: AppState) =>
      s.tabs.flatMap((tab) => tab.panes).find((p) => p.sessionId === sessionId),
  );
  const isSerial = pane?.kind === 'serial';
  const serialHost = useApp((s: AppState) =>
    pane?.hostId ? s.hosts.find((h) => h.id === pane.hostId) : undefined,
  );
  const label = pane?.label ?? sessionId;
  const tabsInTab = useApp(
    (s: AppState) =>
      s.tabs.find((t) => t.panes.some((p) => p.sessionId === sessionId))
        ?.panes.length ?? 1,
  );
  const fontSize = useApp((s: AppState) => s.termFontSize);
  const themeId = useApp((s: AppState) => s.termThemeId);
  const hostFontSize = useApp((s: AppState) => {
    if (!pane?.hostId) return 0;
    return s.hosts.find((h) => h.id === pane.hostId)?.['font-size'] ?? 0;
  });
  const appendOutput = useApp((s: AppState) => s.appendOutput);
  const setSelection = useApp((s: AppState) => s.setSelection);
  const focusSession = useApp((s: AppState) => s.focusSession);
  const setPaneTitle = useApp((s: AppState) => s.setPaneTitle);
  const t = useApp((s: AppState) => s.t);

  // OSC 0/2 window-title extraction: sequences may split across chunks,
  // so the extractor keeps a carry between writes and strips partial
  // tails from what it hands the terminal-independent title watcher.
  const oscRef = useRef('');
  const extractTitle = (chunk: string): string | null => {
    oscRef.current += chunk;
    const buf = oscRef.current;
    const m = buf.match(/\u001b\][012];([^\u0007\u001b]*)(?:\u0007|\u001b\\)/);
    oscRef.current = buf.slice(-32); // keep a tail for split sequences
    return m ? m[1].trim() : null;
  };

  const effectiveFontSize = hostFontSize > 0 ? hostFontSize : fontSize;

  // Serial monitor state mirrors: pause buffering and the byte offset
  // for the HEX gutter live in refs so the stream callback always sees
  // current values without re-subscribing.
  const pausedRef = useRef(false);
  const pauseBufRef = useRef<string[]>([]);
  const hexOffsetRef = useRef(0);
  const writeChunkRef = useRef<((chunk: string) => void) | null>(null);
  // Line assembly for the monitor affordances (timestamps / persistent
  // filter): chunks may split lines anywhere, so a carry holds the
  // pending partial line until a terminator arrives. \r and \n both
  // end a line (MCU logs commonly use \r alone); the consumed
  // terminator is re-emitted so the terminal keeps its line rhythm.
  const lineCarryRef = useRef('');

  const stamp = (): string => {
    const d = new Date();
    const p2 = (n: number) => String(n).padStart(2, '0');
    const p3 = (n: number) => String(n).padStart(3, '0');
    return `[${p2(d.getHours())}:${p2(d.getMinutes())}:${p2(d.getSeconds())}.${p3(d.getMilliseconds())}]`;
  };

  const lineMatches = (
    line: string,
    filter: string,
    regex: boolean,
  ): boolean => {
    if (!filter) return true;
    if (regex) {
      // A bad pattern never throws here: it falls back to plain text
      // (the monitor bar shows the fallback hint).
      try {
        return new RegExp(filter).test(line);
      } catch {
        return line.includes(filter);
      }
    }
    return line.includes(filter);
  };

  useEffect(() => {
    const container = containerRef.current;
    if (!container) return;

    if (isSerial) {
      useApp
        .getState()
        .initSerial(sessionId, serialDefaultsFromHost(serialHost));
      hexOffsetRef.current = 0;
      pauseBufRef.current = [];
      lineCarryRef.current = '';
    }

    const term = new Terminal({
      cursorBlink: true,
      fontSize: effectiveFontSize || 14,
      fontFamily:
        'ui-monospace, SFMono-Regular, Menlo, Consolas, "Liberation Mono", monospace',
      // The contract's per-session buffer bound: 2000 lines.
      scrollback: 2000,
      theme: findTermTheme(themeId).theme as never,
    });
    const fit = new FitAddon();
    const search = new SearchAddon();
    addonRef.current = search;
    term.loadAddon(fit);
    term.loadAddon(search);
    term.loadAddon(new WebLinksAddon());
    term.open(container);
    try {
      fit.fit();
    } catch {
      // zero-size container during transitions; resize lands later
    }

    const abort = new AbortController();
    let endedWithErr = false;

    const writeChunk = (chunk: string) => {
      const prefs = useApp.getState().serial[sessionId];
      // HEX rows are complete lines by construction; text chunks go
      // through the line assembler only when a monitor affordance
      // (timestamps / persistent filter) is active — plain passthrough
      // keeps byte-exact behavior otherwise.
      const text = prefs?.hexView
        ? `${hexDump(chunk, hexOffsetRef.current)}\r\n`
        : chunk;
      if (prefs && !prefs.hexView && (prefs.timestamps || prefs.filter)) {
        lineCarryRef.current += text;
        const parts = lineCarryRef.current.split(/(\r\n|\r|\n)/);
        lineCarryRef.current = parts.pop() ?? '';
        for (let i = 0; i < parts.length; i += 2) {
          const line = parts[i];
          const termStr = parts[i + 1] ?? '';
          if (lineMatches(line, prefs.filter, prefs.filterRegex)) {
            term.write(
              (prefs.timestamps ? `${stamp()} ` : '') + line + termStr,
            );
          }
        }
      } else if (prefs?.hexView) {
        const lines = text.split(/\r\n/);
        for (const line of lines) {
          if (!line) continue;
          if (lineMatches(line, prefs.filter, prefs.filterRegex)) {
            term.write(`${prefs.timestamps ? `${stamp()} ` : ''}${line}\r\n`);
          }
        }
      } else {
        term.write(new TextEncoder().encode(chunk));
      }
      hexOffsetRef.current += new TextEncoder().encode(chunk).length;
    };
    writeChunkRef.current = writeChunk;

    apiStream(
      '/api/terminal/stream',
      { id: sessionId },
      (chunk) => {
        if (isSerial) {
          useApp
            .getState()
            .countSerialRx(sessionId, new TextEncoder().encode(chunk).length);
          // Pause keeps a snapshot: incoming chunks buffer and flush on
          // resume; receiving itself never stops.
          if (pausedRef.current) {
            pauseBufRef.current.push(chunk);
            return;
          }
          writeChunk(chunk);
        } else {
          term.write(new TextEncoder().encode(chunk));
        }
        appendOutput(sessionId, chunk);
        const title = extractTitle(chunk);
        if (title) setPaneTitle(sessionId, title);
      },
      abort.signal,
    )
      .catch((err: unknown) => {
        if (!closedRef.current) {
          // Serial faults carry a classified recovery hint from the
          // backend (busy / no-access / not-present); others stay
          // generic. Deduplicated against the finally-side banner.
          const hint = serialFaultText(useApp.getState().lang, err);
          term.write(
            `\r\n\x1b[31m[${hint ?? `session stream ended: ${String(err)}`}]\x1b[0m\r\n`,
          );
          endedWithErr = true;
        }
      })
      .finally(() => {
        if (!closedRef.current) {
          setStreamEnded(true);
          // A serial stream that ends without an error report is most
          // often an unplug — say so instead of nothing.
          if (isSerial && !endedWithErr) {
            term.write(
              `\r\n\x1b[31m[${t('serial.stream-ended')}]\x1b[0m\r\n`,
            );
          }
        }
      });

    const inputSub = term.onData((data) => {
      void api.terminalInput(sessionId, data).catch(() => undefined);
    });

    const resizeSub = term.onResize(({ cols, rows }) => {
      void api.terminalResize(sessionId, cols, rows).catch(() => undefined);
    });
    const observer = new ResizeObserver(() => {
      try {
        fit.fit();
      } catch {
        // container collapsed
      }
    });
    observer.observe(container);

    // Copy on select: the selection lands in the clipboard as soon as it
    // is made (terminal convention); the pane shows a brief confirmation.
    const selSub = term.onSelectionChange(() => {
      const text = term.getSelection();
      setSelection(sessionId, text);
      if (text.trim()) {
        void navigator.clipboard
          .writeText(text)
          .then(() => {
            setCopied(true);
            setTimeout(() => setCopied(false), 900);
          })
          .catch(() => undefined);
      }
    });
    const focusIn = () => focusSession(sessionId);
    container.addEventListener('focusin', focusIn);

    return () => {
      closedRef.current = true;
      abort.abort();
      observer.disconnect();
      container.removeEventListener('focusin', focusIn);
      selSub.dispose();
      resizeSub.dispose();
      inputSub.dispose();
      search.dispose();
      term.dispose();
      void api.terminalClose(sessionId).catch(() => undefined);
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [sessionId, themeId, effectiveFontSize]);

  const runSearch = useCallback(
    (dir: 'next' | 'prev') => {
      if (!addonRef.current || !searchText) return;
      // The contract's log filter: plain text or a regular expression
      // (the addon's regex mode; a bad pattern just fails to match).
      const opts = { regex: regexSearch, caseSensitive: false };
      if (dir === 'next') addonRef.current.findNext(searchText, opts);
      else addonRef.current.findPrevious(searchText, opts);
    },
    [searchText, regexSearch],
  );

  return (
    <div
      className={`terminal-pane ${focused ? 'focused' : ''}`}
      onMouseDown={() => focusSession(sessionId)}
    >
      <div className="terminal-pane-bar">
        {tabsInTab > 1 && <span className="terminal-pane-title">{label}</span>}
        <span className="terminal-pane-tools">
          {copied && <span className="hint">{t('terminal.copied')}</span>}
          {searchOpen && (
            <span className="terminal-search">
              <input
                ref={searchRef}
                value={searchText}
                placeholder={t('terminal.search')}
                onChange={(e) => setSearchText(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === 'Enter') runSearch(e.shiftKey ? 'prev' : 'next');
                  if (e.key === 'Escape') {
                    addonRef.current?.clearDecorations();
                    setSearchOpen(false);
                  }
                }}
                autoFocus
              />
              <label className="mini-check" title={t('terminal.regex')}>
                <input
                  type="checkbox"
                  checked={regexSearch}
                  onChange={(e) => setRegexSearch(e.target.checked)}
                />
                .*
              </label>
            </span>
          )}
          {isSerial && (
            <button
              className={`btn-icon ${paused ? 'recording' : ''}`}
              title={paused ? t('terminal.resume') : t('terminal.pause')}
              onClick={() => {
                const next = !paused;
                setPaused(next);
                pausedRef.current = next;
                if (!next && pauseBufRef.current.length) {
                  // Flush the buffered snapshot in order; receiving
                  // continued throughout the pause.
                  const buffered = pauseBufRef.current;
                  pauseBufRef.current = [];
                  for (const chunk of buffered) writeChunkRef.current?.(chunk);
                }
              }}
            >
              <Icon name={paused ? 'play' : 'pause'} size={13} />
            </button>
          )}
          <button
            className="btn-icon"
            title={t('terminal.search')}
            aria-label={t('terminal.search')}
            onClick={() => setSearchOpen((v) => !v)}
          >
            <Icon name="search" size={13} />
          </button>
          <button
            className="btn-icon"
            title={logging ? t('terminal.log-stop') : t('terminal.log-start')}
            onClick={() => {
              if (logging) {
                void api.terminalLogStop(sessionId);
                setLogging(false);
              } else {
                void api.terminalLogStart(sessionId);
                setLogging(true);
              }
            }}
          >
            <Icon name={logging ? 'circle-dot' : 'circle'} size={13} />
          </button>
          <button
            className={`btn-icon ${recording ? 'recording' : ''}`}
            title={
              recording
                ? t('terminal.record-stop')
                : t('terminal.record-start')
            }
            onClick={() => {
              if (recording) {
                void api.terminalLogStop(sessionId);
                setRecording(false);
              } else {
                void api.terminalRecordStart(sessionId);
                setRecording(true);
              }
            }}
          >
            <Icon name={recording ? 'circle-dot' : 'circle'} size={13} />
          </button>
          <button
            className="btn-icon"
            title={t('terminal.evidence')}
            onClick={() => void saveEvidence()}
          >
            <Icon name="shield" size={13} />
          </button>
          {evidenceSaved && <span className="hint">✓</span>}
          {streamEnded && onReconnect && (
            <button
              className="btn-icon"
              title={t('terminal.reconnect')}
              onClick={onReconnect}
            >
              <Icon name="rotate-cw" size={13} />
            </button>
          )}
          <button className="btn-icon" title="Close" onClick={onClose}>
            <Icon name="x" size={13} />
          </button>
        </span>
      </div>
      <div className="terminal-pane-body" ref={containerRef} />
      {isSerial && (
        <SerialControls
          sessionId={sessionId}
          flowControl={serialHost?.['flow-control'] ?? 'none'}
          disabled={streamEnded}
          host={serialHost}
          onSend={async (payload) => {
            try {
              if (payload.bytes) {
                await api.terminalInputBytes(sessionId, payload.bytes);
              } else {
                await api.terminalInput(sessionId, payload.text ?? '');
              }
              return true;
            } catch {
              return false;
            }
          }}
        />
      )}
    </div>
  );
}
