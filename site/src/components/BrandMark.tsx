import { useId } from "react";

interface BrandMarkProps {
  size?: number;
  variant?: "icon" | "mark";
  className?: string;
}

/**
 * Vector ClipNest brand mark (5A Sky Classic — Origami Swift):
 * sky-to-royal-blue gradient, crisp white origami swift gliding into
 * a layered pearl-white nest cradle, with a warm sync spark.
 */
export function BrandMark({ size = 36, variant = "icon", className = "" }: BrandMarkProps) {
  const uid = useId();
  const bgId = `cn-bg-${uid}`;
  const bloomId = `cn-bloom-${uid}`;
  const w1Id = `cn-w1-${uid}`;
  const w2Id = `cn-w2-${uid}`;
  const n1Id = `cn-n1-${uid}`;
  const shadowId = `cn-sh-${uid}`;

  if (variant === "mark") {
    return (
      <svg
        width={size}
        height={size}
        viewBox="64 72 384 368"
        fill="none"
        xmlns="http://www.w3.org/2000/svg"
        className={className}
        aria-hidden="true"
      >
        <defs>
          <linearGradient id={w1Id} x1="98" y1="104" x2="412" y2="298" gradientUnits="userSpaceOnUse">
            <stop offset="0%" stopColor="#38BDF8" />
            <stop offset="100%" stopColor="#2563EB" />
          </linearGradient>
          <linearGradient id={n1Id} x1="100" y1="306" x2="412" y2="408" gradientUnits="userSpaceOnUse">
            <stop offset="0%" stopColor="#38BDF8" />
            <stop offset="100%" stopColor="#1D4ED8" />
          </linearGradient>
        </defs>
        <path
          d="M98 184L412 104L276 298L222 232L98 184Z"
          fill={`url(#${w1Id})`}
        />
        <path
          d="M412 104L222 232L236 312L276 298L412 104Z"
          fill="#60A5FA"
        />
        <path
          d="M222 232L236 312L294 264L222 232Z"
          fill="#1D4ED8"
        />
        <path
          d="M100 306C134 374 192 408 256 408C320 408 378 374 412 306"
          stroke={`url(#${n1Id})`}
          strokeWidth="34"
          strokeLinecap="round"
        />
        <circle cx="388" cy="232" r="14" fill="#F59E0B" />
      </svg>
    );
  }

  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 512 512"
      fill="none"
      xmlns="http://www.w3.org/2000/svg"
      className={className}
      aria-hidden="true"
    >
      <defs>
        <linearGradient id={bgId} x1="48" y1="24" x2="464" y2="488" gradientUnits="userSpaceOnUse">
          <stop offset="0%" stopColor="#4CC9FF" />
          <stop offset="52%" stopColor="#2563EB" />
          <stop offset="100%" stopColor="#1E3A8A" />
        </linearGradient>
        <radialGradient id={bloomId} cx="28%" cy="20%" r="58%">
          <stop offset="0%" stopColor="#E0F2FE" stopOpacity="0.42" />
          <stop offset="100%" stopColor="#38BDF8" stopOpacity="0" />
        </radialGradient>
        <linearGradient id={w1Id} x1="104" y1="112" x2="408" y2="270" gradientUnits="userSpaceOnUse">
          <stop offset="0%" stopColor="#FFFFFF" />
          <stop offset="100%" stopColor="#E0F2FE" />
        </linearGradient>
        <linearGradient id={w2Id} x1="210" y1="168" x2="390" y2="306" gradientUnits="userSpaceOnUse">
          <stop offset="0%" stopColor="#BAE6FD" />
          <stop offset="100%" stopColor="#7DD3FC" />
        </linearGradient>
        <linearGradient id={n1Id} x1="102" y1="304" x2="410" y2="416" gradientUnits="userSpaceOnUse">
          <stop offset="0%" stopColor="#FFFFFF" />
          <stop offset="100%" stopColor="#BAE6FD" stopOpacity="0.86" />
        </linearGradient>
        <filter id={shadowId} x="-16%" y="-16%" width="132%" height="136%">
          <feDropShadow dx="0" dy="16" stdDeviation="15" floodColor="#0F172A" floodOpacity="0.28" />
        </filter>
      </defs>

      <rect width="512" height="512" rx="116" fill={`url(#${bgId})`} />
      <rect width="512" height="512" rx="116" fill={`url(#${bloomId})`} />

      <path
        d="M126 322C160 368 206 388 256 388C306 388 352 368 386 322"
        stroke="#93C5FD"
        strokeOpacity="0.45"
        strokeWidth="24"
        strokeLinecap="round"
      />

      <g filter={`url(#${shadowId})`}>
        <path d="M98 184L412 104L276 298L222 232L98 184Z" fill={`url(#${w1Id})`} />
        <path d="M412 104L222 232L236 312L276 298L412 104Z" fill={`url(#${w2Id})`} />
        <path d="M222 232L236 312L294 264L222 232Z" fill="#3B82F6" />
        <path
          d="M104 183L404 107"
          stroke="#FFFFFF"
          strokeWidth="3"
          strokeOpacity="0.85"
          strokeLinecap="round"
        />
      </g>

      <path
        d="M100 306C134 374 192 408 256 408C320 408 378 374 412 306"
        stroke={`url(#${n1Id})`}
        strokeWidth="34"
        strokeLinecap="round"
      />

      <circle cx="388" cy="232" r="26" fill="#FDE047" fillOpacity="0.24" />
      <circle cx="388" cy="232" r="14" fill="#FEF08A" />

      <rect
        x="6"
        y="6"
        width="500"
        height="500"
        rx="110"
        stroke="#FFFFFF"
        strokeOpacity="0.24"
        strokeWidth="2"
      />
    </svg>
  );
}
