import { useEffect, useRef, useState, type FormEvent } from 'react';
import * as shares from './artifactShares';
import { errorText } from './report';

type View = shares.ByoHttpProviderView;
type NoteObj = { kind: 'ok' | 'error'; msg: string; retry?: boolean };
type RowNote = 'testing' | 'deleting' | NoteObj | undefined;
type FormErr = { field?: 'id' | 'url'; msg: string } | null;

const TOKEN_KEEP = 'Token saved — leave blank to keep';
const DUP_ID_MSG =
  'A destination with this ID already exists. Choose a new ID or edit the existing destination.';
const LOOPBACK = /^(localhost|.*\.localhost|127(\.\d{1,3}){3}|\[?::1\]?)$/;
const UNSUPPORTED =
  /\b(?:unknown [\w -]*(?:workflow|operation)|unsupported (?:workflow|operation)|not supported)\b/i;
const UNSUPPORTED_CREATE =
  /invalid share_byo request payload|unknown variant|unsupported|unknown.*operation/i;
const EMPTY = {
  id: '',
  label: '',
  url: '',
  authHeader: 'Authorization',
  authScheme: 'Bearer',
  authGated: false,
  audienceLabel: '',
  clearSecret: false,
};
type Draft = typeof EMPTY;
type FormState = { editing: View | null; draft: Draft; typed?: boolean };
type TextKey = 'id' | 'label' | 'url' | 'authHeader' | 'authScheme' | 'audienceLabel';

/** Validates a BYO HTTP base URL (HTTPS-only except loopback, no credentials/query/fragment). */
export function validateByoHttpUrl(raw: string): string | null {
  const s = raw.trim();
  if (!s) return 'Base URL is required.';
  if (/[\s\p{Cc}]/u.test(s)) return 'Base URL must not contain spaces or control characters.';
  let u: URL;
  try {
    u = new URL(s);
  } catch {
    return 'Enter a valid HTTPS URL (or loopback HTTP for local testing).';
  }
  if (u.username || u.password) return 'Base URL must not include embedded credentials.';
  if (u.search || u.hash || /[?#]/.test(s)) return 'Base URL must not include query or fragment.';
  const local = u.protocol === 'http:' && LOOPBACK.test(u.hostname.toLowerCase());
  return u.protocol === 'https:' || local
    ? null
    : 'Base URL must use HTTPS (or loopback HTTP such as http://127.0.0.1).';
}

const normUrl = (raw: string) =>
  validateByoHttpUrl(raw) ? raw.trim() : new URL(raw.trim()).href.replace(/\/+$/, '');
const errEl = (msg?: string) =>
  msg ? (
    <p className="share-error" role="alert">
      {msg}
    </p>
  ) : null;

function NoteRow({ note, onRetry }: { note: RowNote; onRetry?: () => void }) {
  if (typeof note !== 'object') return null;
  return (
    <div className="row" role={note.kind === 'error' ? 'alert' : 'status'}>
      <span className={note.kind === 'ok' ? 'share-live-pill' : 'share-error'}>{note.msg}</span>
      {note.retry && onRetry && (
        <button type="button" onClick={onRetry}>
          Retry
        </button>
      )}
    </div>
  );
}

/** Settings → Sharing → Custom Share Destinations (BYO HTTP endpoints). */
export function ByoShareSettings({
  onProviderIdsChange,
}: {
  onProviderIdsChange?(ids: ReadonlySet<string>): void;
} = {}) {
  const [providers, setProviders] = useState<View[] | null>(null);
  const [loadError, setLoadError] = useState('');
  const [loadTick, setLoadTick] = useState(0);
  const [form, setFormState] = useState<FormState | null>(null);
  const [err, setErr] = useState<FormErr>(null);
  const [saving, setSaving] = useState(false);
  const [notes, setNotes] = useState<Record<string, RowNote>>({});
  const [secretKey, setSecretKey] = useState(0);
  const idRef = useRef<HTMLInputElement>(null);
  const secretRef = useRef<HTMLInputElement>(null);
  const testSeqRef = useRef<Record<string, number>>({});

  useEffect(() => {
    let active = true;
    void shares.listByoShareProviders().then(
      (list) => {
        if (!active) return;
        setProviders(list);
        setLoadError('');
      },
      (e: unknown) => active && setLoadError(errorText(e)),
    );
    return () => {
      active = false;
    };
  }, [loadTick]);
  useEffect(() => {
    const seqs = testSeqRef.current;
    const stop = shares.subscribeShareProviderChanges((providerId) => {
      if (providerId) {
        seqs[providerId] = (seqs[providerId] ?? 0) + 1;
        seqs[''] = (seqs[''] ?? 0) + 1;
        setNotes((p) => ({ ...p, [providerId]: undefined, '': undefined }));
      } else {
        for (const k of Object.keys(seqs)) seqs[k] = (seqs[k] ?? 0) + 1;
        setNotes((p) => Object.fromEntries(Object.entries(p).filter(([, v]) => v === 'deleting')));
      }
      setLoadTick((n) => n + 1);
    });
    return () => {
      stop();
      for (const k of Object.keys(seqs)) seqs[k] = (seqs[k] ?? 0) + 1;
    };
  }, []);
  useEffect(() => {
    onProviderIdsChange?.(loadError ? new Set() : new Set((providers ?? []).map((p) => p.id)));
  }, [providers, loadError, onProviderIdsChange]);
  useEffect(() => () => onProviderIdsChange?.(new Set()), [onProviderIdsChange]);
  useEffect(() => {
    if (err?.field === 'id' && !saving) idRef.current?.focus();
  }, [err, saving, form?.editing]);
  const open = Boolean(form);
  useEffect(() => {
    const el = secretRef.current;
    const seqs = testSeqRef.current;
    return () => {
      if (el) el.value = '';
      seqs[''] = (seqs[''] ?? 0) + 1;
    };
  }, [open, secretKey]);

  const editing = form?.editing ?? null;
  const draft = form?.draft ?? EMPTY;
  const draftNote = notes[''];
  const busy = saving || draftNote === 'testing';
  const urlChanged =
    !!editing?.hasSecret &&
    !form?.typed &&
    !draft.clearSecret &&
    normUrl(draft.url) !== normUrl(editing.url);

  const setNote = (k: string, v: RowNote) => setNotes((p) => ({ ...p, [k]: v }));
  const invalidateTest = (key: string) => {
    testSeqRef.current[key] = (testSeqRef.current[key] ?? 0) + 1;
    setNote(key, undefined);
  };
  const wipeSecret = () => {
    if (secretRef.current) secretRef.current.value = '';
    setSecretKey((k) => k + 1);
  };
  const setForm = (next: null | 'add' | View) => {
    wipeSecret();
    setErr(null);
    invalidateTest('');
    if (!next) return setFormState(null);
    const edit = next === 'add' ? null : next;
    setFormState({
      editing: edit,
      draft: edit ? { ...EMPTY, ...edit, audienceLabel: edit.audienceLabel ?? '' } : EMPTY,
    });
  };
  const patchDraft = (patch: Partial<Draft>, typed?: boolean) => {
    invalidateTest('');
    setFormState((c) =>
      c ? { ...c, ...(typed !== undefined && { typed }), draft: { ...c.draft, ...patch } } : c,
    );
  };
  const runTest = async (key: string, input: Parameters<typeof shares.testByoShareProvider>[0]) => {
    const seq = (testSeqRef.current[key] = (testSeqRef.current[key] ?? 0) + 1);
    setNote(key, 'testing');
    const result: NoteObj = await shares.testByoShareProvider(input).then(
      ({ status }) => ({ kind: 'ok', msg: `Connected (HTTP ${status})` }),
      (e: unknown) => ({ kind: 'error', msg: errorText(e), retry: key !== '' }),
    );
    if (testSeqRef.current[key] !== seq) return;
    setNote(key, result);
  };
  const removeSaved = async (id: string) => {
    testSeqRef.current[id] = (testSeqRef.current[id] ?? 0) + 1;
    setNote(id, 'deleting');
    try {
      setProviders(await shares.deleteByoShareProvider(id));
      invalidateTest(id);
      setFormState((cur) => (cur?.editing?.id === id ? null : cur));
    } catch (e) {
      const raw = errorText(e);
      const hint = /revoke active or pending shares/i.test(raw)
        ? '. Revoke them in Active Shares above, then try again.'
        : '';
      setNote(id, { kind: 'error', msg: raw + hint });
    }
  };
  const submitDraft = async (mode: 'test' | 'save', event?: FormEvent) => {
    event?.preventDefault();
    const urlErr = validateByoHttpUrl(draft.url);
    if (urlErr) return setErr({ field: 'url', msg: urlErr });
    const id = draft.id.trim();
    if (!id) return setErr({ field: 'id', msg: 'Provider ID is required.' });
    if (!draft.label.trim()) return setErr({ msg: 'Label is required.' });
    if (mode === 'save' && !editing && providers?.some((p) => p.id === id.toLowerCase())) {
      return setErr({ field: 'id', msg: DUP_ID_MSG });
    }
    const config: shares.ByoHttpProviderConfig = {
      id,
      label: draft.label.trim(),
      url: draft.url.trim(),
      authHeader: draft.authHeader.trim() || 'Authorization',
      authScheme: draft.authScheme.trim(),
      authGated: draft.authGated,
      audienceLabel: draft.audienceLabel.trim() || null,
    };
    setErr(null);
    const raw = secretRef.current?.value ?? '';
    const sec = draft.clearSecret ? '' : raw.trim() ? raw : undefined;
    if (mode === 'test') return runTest('', { config, ...(sec !== undefined && { secret: sec }) });
    setSaving(true);
    try {
      const { provider, providers: next } = await shares.saveByoShareProvider(
        config,
        sec,
        !editing,
      );
      setProviders(next);
      invalidateTest(provider.id);
      setForm(null);
    } catch (e) {
      const msg = errorText(e);
      if (!editing && UNSUPPORTED_CREATE.test(msg)) {
        setErr({ msg: 'Update River Pilot on this computer to add custom share destinations.' });
      } else {
        const retired = /is retired/i.test(msg);
        const idErr = retired || /already exists/i.test(msg);
        if (retired) {
          setFormState(
            (c) => c && { ...c, editing: null, draft: { ...c.draft, clearSecret: false } },
          );
        }
        setErr(idErr ? { field: 'id', msg } : { msg });
      }
    } finally {
      setSaving(false);
    }
  };

  const field = (key: TextKey, text: string, placeholder: string) => (
    <>
      <label>
        <span>{text}</span>
        <input
          type="text"
          ref={key === 'id' ? idRef : undefined}
          value={draft[key]}
          disabled={busy || (key === 'id' && !!editing)}
          placeholder={placeholder}
          onChange={({ target: { value } }) => {
            patchDraft({ [key]: value });
            if (err?.field === key) setErr(null);
          }}
        />
      </label>
      {errEl(err?.field === key ? err.msg : undefined)}
    </>
  );
  const retryLoad = () => {
    setProviders(null);
    setLoadError('');
    setLoadTick((n) => n + 1);
  };
  const audPh = draft.authGated ? 'Restricted' : 'Anyone with the link';
  const listEl = providers?.length ? (
    <ul className="active-shares-list" aria-label="Custom share destinations">
      {providers.map((p) => {
        const note = notes[p.id];
        const del = note === 'deleting';
        const onTest = () => void runTest(p.id, { id: p.id });
        const onDel = () => void removeSaved(p.id);
        return (
          <li key={p.id} className="active-share-row" data-byo-provider={p.id}>
            <div className="active-share-main">
              <div className="active-share-title-row">
                <span className="active-share-title">{p.label}</span>
                <code className="approval-share-kind">{p.id}</code>
              </div>
              <div className="active-share-meta">
                <span className="active-shares-forget-url">{p.url}</span>
                <span className="share-audience-badge">{p.effectiveAudienceLabel}</span>
                <span>{p.hasSecret ? 'Token saved' : 'No token'}</span>
              </div>
              <NoteRow note={note} onRetry={onTest} />
            </div>
            <div className="active-share-actions">
              <button type="button" disabled={note === 'testing' || del} onClick={onTest}>
                {note === 'testing' ? 'Testing…' : 'Test'}
              </button>
              <button type="button" disabled={del || saving} onClick={() => setForm(p)}>
                Edit
              </button>
              <button type="button" className="share-revoke-button" disabled={del} onClick={onDel}>
                {del ? 'Removing…' : 'Remove'}
              </button>
            </div>
          </li>
        );
      })}
    </ul>
  ) : (
    <p className="muted">No custom HTTP share destinations configured on this computer.</p>
  );
  const formEl = form && (
    <form
      className="share-setup-card"
      aria-label={`${editing ? 'Edit' : 'Add'} HTTP share destination`}
      onSubmit={(e) => void submitDraft('save', e)}
    >
      {field('id', 'Provider ID', 'team-shares')}
      {field('label', 'Label', 'Team Share Server')}
      {field('url', 'Base URL', 'https://shares.example.com')}
      {field('authHeader', 'Auth header', 'Authorization')}
      {field('authScheme', 'Auth scheme', 'Bearer')}
      <label className="check">
        <input
          type="checkbox"
          checked={draft.authGated}
          disabled={busy}
          onChange={({ target: { checked } }) => patchDraft({ authGated: checked })}
        />
        <span>Auth-gated endpoint</span>
      </label>
      {field('audienceLabel', 'Audience label', audPh)}
      <label>
        <span>Token</span>
        <input
          key={secretKey}
          ref={secretRef}
          type="password"
          autoComplete="off"
          spellCheck={false}
          disabled={busy || draft.clearSecret}
          placeholder={editing?.hasSecret ? TOKEN_KEEP : 'Optional access token'}
          onChange={(e) => patchDraft({}, e.currentTarget.value.length > 0)}
        />
      </label>
      {editing?.hasSecret && <p className="muted">{TOKEN_KEEP}</p>}
      {editing?.hasSecret && (
        <label className="check">
          <input
            type="checkbox"
            checked={draft.clearSecret}
            disabled={busy}
            onChange={({ target: { checked } }) => {
              patchDraft({ clearSecret: checked }, checked ? false : undefined);
              if (checked) wipeSecret();
            }}
          />
          <span>Clear saved token</span>
        </label>
      )}
      {urlChanged && (
        <p className="share-audience-note" role="note">
          Changing the URL clears the saved token; enter a token for the new URL if required.
        </p>
      )}
      <NoteRow note={draftNote} />
      {errEl(err && !err.field ? err.msg : undefined)}
      <div className="row provider-actions">
        <button type="button" disabled={busy} onClick={() => void submitDraft('test')}>
          {draftNote === 'testing' ? 'Testing…' : 'Test connection'}
        </button>
        <button type="button" disabled={saving} onClick={() => setForm(null)}>
          Cancel
        </button>
        <button type="submit" className="primary" disabled={saving}>
          {saving ? 'Saving…' : 'Save'}
        </button>
      </div>
    </form>
  );

  return (
    <div className="active-shares-section" data-search="custom share destination http byo endpoint">
      <p className="muted">
        Publish files, briefs, and plans to custom HTTP endpoints configured on this computer.
      </p>
      {loadError ? (
        UNSUPPORTED.test(loadError) ? (
          <p className="muted" role="status">
            Update this computer&apos;s River Pilot daemon to manage custom share destinations.
          </p>
        ) : (
          <div className="share-error share-revoke-row" role="alert">
            <span>Could not load custom share destinations: {loadError}</span>
            <button type="button" onClick={retryLoad}>
              Retry
            </button>
          </div>
        )
      ) : !providers ? (
        <p className="share-loading" role="status">
          Loading custom share destinations…
        </p>
      ) : (
        <>
          {listEl}
          {formEl ?? (
            <div className="row">
              <button type="button" disabled={saving} onClick={() => setForm('add')}>
                Add destination
              </button>
            </div>
          )}
        </>
      )}
    </div>
  );
}
