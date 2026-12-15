import { useState } from 'react';
import { zoomerSound } from './sound';

/**
 * Zoomer Mode's brainrot SFX mute/unmute speaker beside the status bar's pin.
 */
export default function ZoomerSoundToggle() {
  const [on, setOn] = useState(() => zoomerSound.enabled());
  return (
    <button
      className="status-sound"
      aria-label="Zoomer sounds"
      aria-pressed={on}
      title={
        on
          ? 'Brainrot SFX are on. Click to mute them.'
          : 'Brainrot SFX are muted. Click to enable them.'
      }
      onClick={() => {
        const next = !on;
        zoomerSound.setEnabled(next);
        setOn(next);
        if (next) {
          zoomerSound.unlock();
          zoomerSound.play('coin');
        }
      }}
    >
      <svg viewBox="0 0 24 24" aria-hidden="true">
        <path d="M4 9.5h3.5l4.5-4v13l-4.5-4H4z" />
        {on ? (
          <path d="M15.5 9.2a4 4 0 0 1 0 5.6M18.2 6.6a7.6 7.6 0 0 1 0 10.8" />
        ) : (
          <path d="m16 9.5 5 5m0-5-5 5" />
        )}
      </svg>
    </button>
  );
}
