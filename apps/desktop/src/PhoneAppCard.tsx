import { useId } from 'react';
import { openWebUrl } from './openLink';
import type { ProviderPreset } from './types';

/** Where to get the iPhone app, in the colours and under the mark of whoever offers it. */
export function PhoneAppCard({
  preset,
  url,
  fail,
}: {
  preset: ProviderPreset;
  url: string;
  fail(error: unknown): void;
}) {
  const ground = preset.offer?.ground;
  return (
    <section
      className="phone-app"
      aria-label="River Pilot for iPhone"
      style={
        ground && ground.length > 1
          ? { backgroundImage: `linear-gradient(150deg, ${ground.join(', ')})` }
          : undefined
      }
    >
      {preset.icon && <Marks path={preset.icon} />}
      <div>
        <h4>
          River Pilot
          <br />
          for iPhone
        </h4>
        <p>Answer your agents from anywhere.</p>
        <button type="button" onClick={() => void openWebUrl(url).catch(fail)}>
          Get the app
        </button>
      </div>
      <Phone />
    </section>
  );
}

/** The mark in rows, fading in towards the bottom right. */
function Marks({ path }: { path: string }) {
  const id = useId();
  return (
    <svg className="phone-app-marks" width="100%" height="100%" aria-hidden="true">
      <pattern id={id} width="18" height="14.5" patternUnits="userSpaceOnUse">
        <path d={path} transform="translate(2 0) scale(.54)" fill="#fff" />
      </pattern>
      <rect width="100%" height="100%" fill={`url(#${id})`} />
    </svg>
  );
}

/** The toy's marks, as the app draws them: needs you, working, finished. */
const NEEDS = '#e8a020';
const WORKING = '#25272c';
const FINISHED = '#4b8df0';

/** The app's first screen, simplified: how the threads stand, then a project's, off the card's edge. */
function Phone() {
  return (
    <svg
      className="phone-app-phone"
      viewBox="0 0 112 150"
      width="112"
      height="150"
      aria-hidden="true"
    >
      <rect
        x=".75"
        y=".75"
        width="110.5"
        height="230"
        rx="20"
        fill="#05070d"
        stroke="#8f9bbd"
        strokeWidth="1.5"
      />
      <rect x="4.5" y="4.5" width="103" height="222" rx="16.5" fill="#f3f3ef" />
      <rect x="42" y="9" width="28" height="8" rx="4" fill="#05070d" />
      <text x="13" y="36" fontSize="12.5" fontWeight="700" letterSpacing="-.3" fill="#15171b">
        7 threads
      </text>
      <rect x="13" y="42" width="24" height="3.5" rx="1.75" fill={NEEDS} />
      <rect x="39" y="42" width="34" height="3.5" rx="1.75" fill={WORKING} />
      <rect x="75" y="42" width="14" height="3.5" rx="1.75" fill={FINISHED} />
      <rect x="91" y="42" width="8" height="3.5" rx="1.75" fill="#d3d4ce" />
      <rect x="9" y="53" width="94" height="120" rx="11" fill="#fff" />
      <circle cx="18.5" cy="64" r="2.4" fill="#a2609f" />
      <text x="25" y="66.8" fontSize="8" fontWeight="700" fill="#15171b">
        Training runs
      </text>
      <path d="M25 73H103M25 97H103M25 121H103" stroke="#ecece7" strokeWidth=".8" />
      <path
        d="M16.4 82.2a2.9 2.9 0 1 0 4.2 0"
        fill="none"
        stroke={WORKING}
        strokeWidth="1.4"
        strokeLinecap="round"
      />
      <Row y={73} title="Fix loss spike" detail={42} />
      <path d="m18.5 105 3.4 3.4-3.4 3.4-3.4-3.4Z" fill={NEEDS} />
      <Row y={97} title="Launch 8B run" detail={50} />
      <circle cx="18.5" cy="132.4" r="3" fill={FINISHED} />
      <Row y={121} title="Eval sweep" detail={26} />
    </svg>
  );
}

function Row({ y, title, detail }: { y: number; title: string; detail: number }) {
  return (
    <>
      <text x="25" y={y + 11.5} fontSize="7.5" fontWeight="600" fill="#15171b">
        {title}
      </text>
      <rect x="25" y={y + 15.5} width={detail} height="3" rx="1.5" fill="#dcddd7" />
    </>
  );
}
