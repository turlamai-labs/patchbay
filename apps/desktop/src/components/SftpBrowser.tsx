import { useEffect, useState } from 'react';
import { api } from '@patchbay/core';
import { useApp } from '../state/store';
import { toast } from '../state/feedback';
import { confirmDialog } from '../state/feedback';

interface SftpEntry {
  name: string;
  dir: boolean;
  size: number | null;
  perms: string;
}

// Blob download helper: base64 (GBytes wire) -> binary blob link.
function saveBase64As(name: string, b64: string) {
  const bin = atob(b64);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  const url = URL.createObjectURL(new Blob([bytes]));
  const a = document.createElement('a');
  a.href = url;
  a.download = name;
  a.click();
  URL.revokeObjectURL(url);
}

// SFTP directory browser (the SFTP slice of the transfer surface):
// interactive browsing, uploads (file/folder/drag-drop), rename,
// octal permission edits, deletes, downloads. Only SSH-class hosts
// appear — the protocol's valid-target rule.
export default function SftpBrowser() {
  const hosts = useApp((s) => s.hosts);
  const t = useApp((s) => s.t);
  const [hostId, setHostId] = useState('');
  const [cwd, setCwd] = useState('.');
  const [entries, setEntries] = useState<SftpEntry[]>([]);
  const [error, setError] = useState('');
  const [busy, setBusy] = useState(false);
  const [uploadCwd, setUploadCwd] = useState('');

  const sshHosts = hosts.filter((h) =>
    ['ssh', 'mosh'].includes(h['connection-kind'] ?? 'ssh'),
  );

  useEffect(() => {
    if (sshHosts.length > 0 && !sshHosts.some((h) => h.id === hostId)) {
      setHostId(sshHosts[0].id);
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [hosts, hostId]);

  const load = async (path: string) => {
    if (!hostId) return;
    setBusy(true);
    setError('');
    try {
      const r = await api.sftpList(hostId, path);
      setEntries(r.entries);
      setCwd(path);
      setUploadCwd(path);
    } catch (e) {
      setError(String(e).slice(0, 160));
    }
    setBusy(false);
  };

  const fmtSize = (n: number | null) =>
    n === null || n === undefined
      ? ''
      : n > 1048576
        ? `${(n / 1048576).toFixed(1)}M`
        : n > 1024
          ? `${(n / 1024).toFixed(0)}K`
          : `${n}B`;

  const download = async (e: SftpEntry) => {
    const path = cwd === '.' ? e.name : `${cwd}/${e.name}`;
    setBusy(true);
    try {
      const b64 = await api.sftpDownload(hostId, path);
      saveBase64As(e.name, b64);
    } catch (err) {
      setError(String(err).slice(0, 160));
    }
    setBusy(false);
  };

  const upload = async (file: File) => {
    if (!file) return;
    const path = uploadCwd === '.' ? file.name : `${uploadCwd}/${file.name}`;
    setBusy(true);
    try {
      const bytes = new Uint8Array(await file.arrayBuffer());
      await api.sftpUpload(hostId, path, bytes);
      await load(uploadCwd);
    } catch (err) {
      setError(String(err).slice(0, 160));
    }
    setBusy(false);
  };

  const uploadFiles = async (files: FileList) => {
    for (const file of Array.from(files)) {
      try {
        const path = cwd === '.' ? file.name : `${cwd}/${file.name}`;
        const bytes = new Uint8Array(await file.arrayBuffer());
        await api.sftpUpload(hostId, path, bytes);
      } catch (err) {
        toast(`${file.name}: ${String(err).slice(0, 100)}`, { error: true });
      }
    }
    await load(cwd);
  };

  // Directory drops and folder picks transfer the tree in one call.
  // The walk collects {relative-path, bytes} pairs; the backend does
  // one batch sftp run per tree (see backend/sftp.rkt upload-dir!).
  const readEntries = (reader: FileSystemDirectoryReader): Promise<FileSystemEntry[]> =>
    new Promise((res, rej) => reader.readEntries(res, rej));

  const readEntryTree = async (
    entry: FileSystemEntry,
    base: string,
    out: { path: string; data: Uint8Array }[],
  ): Promise<void> => {
    if (entry.isFile) {
      const file = await new Promise<File>((res, rej) =>
        (entry as FileSystemFileEntry).file(res, rej),
      );
      out.push({ path: `${base}${entry.name}`, data: new Uint8Array(await file.arrayBuffer()) });
    } else if (entry.isDirectory) {
      const reader = (entry as FileSystemDirectoryEntry).createReader();
      let batch: FileSystemEntry[];
      do {
        batch = await readEntries(reader);
        for (const child of batch) await readEntryTree(child, `${base}${entry.name}/`, out);
      } while (batch.length > 0);
    }
  };

  const uploadDir = async (files: { path: string; data: Uint8Array }[]) => {
    if (files.length === 0 || !hostId || !uploadCwd) return;
    setBusy(true);
    try {
      const r = await api.sftpUploadDir(hostId, uploadCwd, files);
      toast(`${t('sftp.upload-dir.done')}: ${r.count}`);
      await load(uploadCwd);
    } catch (err) {
      toast(String(err).slice(0, 140), { error: true });
    }
    setBusy(false);
  };

  return (
    <div
      className="sidebar-view sftp-dropzone"
      onDragOver={(e) => {
        if (hostId && uploadCwd) e.preventDefault();
      }}
      onDrop={(e) => {
        if (!hostId || !uploadCwd) return;
        e.preventDefault();
        // Capture the entries synchronously — the item list dies with
        // the event, the entries themselves stay valid.
        const dropped = Array.from(e.dataTransfer.items)
          .map((i) => i.webkitGetAsEntry())
          .filter((x): x is FileSystemEntry => !!x);
        if (dropped.some((d) => d.isDirectory)) {
          const files: { path: string; data: Uint8Array }[] = [];
          void (async () => {
            for (const d of dropped) await readEntryTree(d, '', files);
            await uploadDir(files);
          })();
        } else if (e.dataTransfer.files.length > 0) {
          void uploadFiles(e.dataTransfer.files);
        }
      }}
    >
      <div className="row">
        <select value={hostId} onChange={(e) => { setHostId(e.target.value); setCwd('.'); }}>
          <option value="">{t('view.hosts')}…</option>
          {sshHosts.map((h) => (
            <option key={h.id} value={h.id}>{h.label}</option>
          ))}
        </select>
        <code className="sftp-cwd">{cwd}</code>
      </div>
      <div className="sidebar-scroll">
        {entries.map((e) => (
          <div key={e.name} className="snippet-row">
            <div className="snippet-body">
              <button
                className="host-btn"
                onClick={() =>
                  e.dir ? void load(cwd === '.' ? e.name : `${cwd}/${e.name}`) : void download(e)
                }
              >
                <span className="host-label">{e.dir ? '📁' : '📄'} {e.name}</span>
                <span className="host-addr">{e.perms} · {fmtSize(e.size)}</span>
              </button>
            </div>
            <div className="snippet-actions">
              <button
                className="btn-icon"
                title={t('sftp.chmod')}
                onClick={() => {
                  const mode = window.prompt(t('sftp.chmod'), '0644');
                  if (!mode) return;
                  const path = cwd === '.' ? e.name : `${cwd}/${e.name}`;
                  void (async () => {
                    try {
                      await api.sftpChmod(hostId, path, mode.trim());
                      await load(cwd);
                    } catch (err) {
                      setError(String(err).slice(0, 160));
                    }
                  })();
                }}
              >
                ⚿
              </button>
              <button
                className="btn-icon"
                title={t('sftp.rename')}
                onClick={() => {
                  const name = window.prompt(t('sftp.rename'), e.name);
                  if (!name || name === e.name) return;
                  const from = cwd === '.' ? e.name : `${cwd}/${e.name}`;
                  const to = cwd === '.' ? name : `${cwd}/${name}`;
                  void (async () => {
                    try {
                      await api.sftpRename(hostId, from, to);
                      await load(cwd);
                    } catch (err) {
                      setError(String(err).slice(0, 160));
                    }
                  })();
                }}
              >
                ✎
              </button>
              {e.dir && (
                <button
                  className="btn-icon"
                  title={t('sftp.dldir')}
                  onClick={() =>
                    void (async () => {
                      setBusy(true);
                      try {
                        const path = cwd === '.' ? e.name : `${cwd}/${e.name}`;
                        const b64 = await api.sftpDownloadDir(hostId, path);
                        saveBase64As(`${e.name}.zip`, b64);
                      } catch (err) {
                        setError(String(err).slice(0, 160));
                      }
                      setBusy(false);
                    })()
                  }
                >
                  ⤓
                </button>
              )}
              <button
                className="btn-icon"
                title={t('common.delete')}
                onClick={async () => {
                  if (!(await confirmDialog(t('common.confirm-delete'), { danger: true }))) return;
                  const path = cwd === '.' ? e.name : `${cwd}/${e.name}`;
                  try {
                    if (e.dir) await api.sftpRmdir(hostId, path);
                    else await api.sftpDelete(hostId, path);
                    await load(cwd);
                  } catch (err) {
                    setError(String(err).slice(0, 160));
                  }
                }}
              >
                ✕
              </button>
            </div>
          </div>
        ))}
        {entries.length === 0 && !busy && (
          <p className="hint">{hostId ? t('sftp.empty') : t('sftp.placeholder')}</p>
        )}
        {error && <p className="error">{error}</p>}
      </div>
      <div className="sidebar-actions">
        <div className="row">
          <button
            className="btn"
            disabled={!hostId || cwd === '.'}
            onClick={() => void load(cwd.split('/').slice(0, -1).join('/') || '.')}
          >
            ⬆
          </button>
          <button
            className="btn"
            disabled={!hostId}
            onClick={async () => {
              const name = window.prompt(t('sftp.mkdir'), 'new-dir');
              if (!name) return;
              const path = cwd === '.' ? name : `${cwd}/${name}`;
              try {
                await api.sftpMkdir(hostId, path);
                await load(cwd);
              } catch (err) {
                setError(String(err).slice(0, 160));
              }
            }}
          >
            ＋📁
          </button>
          <label className={`btn ${hostId && uploadCwd ? '' : 'disabled'}`}>
            ⬆ {t('sftp.upload')}
            <input
              type="file"
              style={{ display: 'none' }}
              onChange={(e) => {
                const f = e.target.files?.[0];
                if (f) void upload(f);
                e.target.value = '';
              }}
            />
          </label>
          <label
            className={`btn ${hostId && uploadCwd ? '' : 'disabled'}`}
            title={t('sftp.upload-folder')}
          >
            ⬆📁 {t('sftp.upload-folder')}
            <input
              type="file"
              style={{ display: 'none' }}
              {...({ webkitdirectory: '', directory: '' } as Record<string, string>)}
              onChange={(e) => {
                const fs = e.target.files;
                if (fs && fs.length > 0) {
                  void (async () => {
                    const files: { path: string; data: Uint8Array }[] = [];
                    for (const f of Array.from(fs)) {
                      files.push({
                        // webkitRelativePath names the picked folder
                        // itself first: myproj/src/a.ts
                        path: f.webkitRelativePath || f.name,
                        data: new Uint8Array(await f.arrayBuffer()),
                      });
                    }
                    await uploadDir(files);
                  })();
                }
                e.target.value = '';
              }}
            />
          </label>
        </div>
      </div>
    </div>
  );
}
