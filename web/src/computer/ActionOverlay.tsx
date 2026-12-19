import type { RippleItem, TrailItem } from "./types";

export function ComputerActionOverlay({
  botName,
  cursor,
  ripples,
  trails,
  pill,
}: {
  botName: string;
  cursor?: { x: number; y: number; visible: boolean };
  ripples: RippleItem[];
  trails: TrailItem[];
  pill?: string;
}) {
  return (
    <div className="desk-overlay" aria-hidden="true">
      {trails.length > 0 && (
        <svg
          className="desk-trails"
          viewBox="0 0 1920 1080"
          preserveAspectRatio="none"
        >
          {trails.map((tr) => (
            <g key={tr.id} className={"desk-trail " + tr.source}>
              <line
                x1={tr.x}
                y1={tr.y}
                x2={tr.toX}
                y2={tr.toY}
                strokeWidth="8"
                strokeLinecap="round"
              />
              <circle cx={tr.x} cy={tr.y} r="7" />
              <circle cx={tr.toX} cy={tr.toY} r="9" />
            </g>
          ))}
        </svg>
      )}
      {ripples.map((rp) => (
        <span
          key={rp.id}
          className={
            "desk-ripple " + rp.source + (rp.double ? " is-double" : "")
          }
          style={{
            left: (rp.x / 1920) * 100 + "%",
            top: (rp.y / 1080) * 100 + "%",
          }}
        >
          <i className="desk-ripple-ring r1" />
          {rp.double && <i className="desk-ripple-ring r2" />}
        </span>
      ))}
      {cursor && cursor.visible && (
        <div
          className="desk-cursor"
          style={{
            left: (cursor.x / 1920) * 100 + "%",
            top: (cursor.y / 1080) * 100 + "%",
          }}
        >
          <svg
            className="desk-cursor-svg"
            width="24"
            height="24"
            viewBox="0 0 24 24"
            fill="none"
          >
            <path
              d="M4.5 3.5L19.5 11.2L12.6 13.4L9.7 20.1L4.5 3.5Z"
              className="desk-cursor-path"
              strokeWidth="2.1"
              strokeLinejoin="round"
            />
          </svg>
          <span className="desk-cursor-badge">{botName}</span>
        </div>
      )}
      {pill && (
        <div className="desk-pill" role="status">
          <span className="desk-pill-dot" />
          <span>{pill}</span>
        </div>
      )}
    </div>
  );
}
