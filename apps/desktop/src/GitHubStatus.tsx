import { useEffect, useState } from 'react';
import { backend } from './api';
import { report } from './report';

interface Status {
  state: 'connected' | 'notFound' | 'signedOut' | 'unavailable';
  login?: string | null;
  version?: string | null;
  path?: string | null;
  checkedAt?: string;
  lastSyncAt?: string | null;
}

function summary(status: Status) {
  switch (status.state) {
    case 'connected':
      return status.login ? `Connected as ${status.login}` : 'Connected';
    case 'notFound':
      return 'Pilot can’t find GitHub CLI';
    case 'signedOut':
      return 'Not signed in';
    default:
      return 'Status unavailable';
  }
}

const localTime = (at: string) =>
  new Date(at).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' });

/** Mounted only for a connected personal computer that supports the check. */
export function GitHubStatus({ name, host }: { name: string; host?: string }) {
  const [status, setStatus] = useState<Status>();
  const [attempt, setAttempt] = useState(0);
  useEffect(() => {
    let active = true;
    void backend<Status>('github_cli_status', host ? { host } : {}).then(
      (value) => {
        if (active) setStatus(value);
      },
      (error: unknown) => {
        if (!active) return;
        setStatus({ state: 'unavailable' });
        void report(error);
      },
    );
    return () => {
      active = false;
    };
  }, [host, attempt]);
  return (
    <tr role="row" className="github-status">
      <td colSpan={3} role="cell">
        <div className="github-status-line">
          <details>
            <summary aria-label={`GitHub on ${name}`}>
              GitHub{' '}
              <span className="muted" role="status">
                {status ? summary(status) : 'Checking…'}
                {status?.checkedAt && (
                  <time dateTime={status.checkedAt} title={localTime(status.checkedAt)}>
                    {' '}
                    · Checked{' '}
                    {new Date(status.checkedAt).toLocaleTimeString(undefined, {
                      timeStyle: 'short',
                    })}
                  </time>
                )}
              </span>
            </summary>
            {status && (
              <div className="github-status-details muted">
                {status.state === 'notFound' && (
                  <p>
                    Install GitHub CLI or make <code>gh</code> available on {name}’s PATH, then
                    check again.
                  </p>
                )}
                {status.state === 'signedOut' && (
                  <p>
                    Run <code>gh auth login</code> on {name}, then check again.
                  </p>
                )}
                {status.state === 'unavailable' && (
                  <p>
                    Check the connection and run <code>gh auth status</code> on {name}.
                  </p>
                )}
                {status.version && <div>GitHub CLI {status.version}</div>}
                {status.path && <code>{status.path}</code>}
                <div>
                  Last successful PR sync:{' '}
                  {status.lastSyncAt ? localTime(status.lastSyncAt) : 'Not recorded'}
                </div>
              </div>
            )}
          </details>
          <button
            type="button"
            className="subtle"
            aria-label={`Check GitHub again on ${name}`}
            disabled={!status}
            onClick={() => {
              setStatus(undefined);
              setAttempt((value) => value + 1);
            }}
          >
            Check again
          </button>
        </div>
      </td>
    </tr>
  );
}
