import { useId } from "react";

interface BrandMarkProps {
  size?: number;
  variant?: "icon" | "mark";
  className?: string;
}

/**
 * Vector ClipNest brand mark matching Apps/SharedAssets AppIcon:
 * royal-blue-to-cyan gradient, layered frosted liquid-glass clipboard sheets,
 * and a luminous mint-cyan sparkle.
 */
export function BrandMark({ size = 36, variant = "icon", className = "" }: BrandMarkProps) {
  const uid = useId();
  const bgId = `cn-bg-${uid}`;
  const backId = `cn-back-${uid}`;
  const frontId = `cn-front-${uid}`;
  const clipId = `cn-clip-${uid}`;
  const glowId = `cn-glow-${uid}`;
  const shadowId = `cn-sh-${uid}`;

  if (variant === "mark") {
    return (
      <svg
        width={size}
        height={size}
        viewBox="190 150 670 720"
        fill="none"
        xmlns="http://www.w3.org/2000/svg"
        className={className}
        aria-hidden="true"
      >
        <defs>
          <linearGradient id={backId} x1="0.15" y1="0" x2="0.85" y2="1">
            <stop offset="0%" stopColor="#38E6DD" />
            <stop offset="100%" stopColor="#1B9BF5" />
          </linearGradient>
          <linearGradient id={frontId} x1="0.1" y1="0.05" x2="0.9" y2="0.95">
            <stop offset="0%" stopColor="#2691FF" />
            <stop offset="100%" stopColor="#0055D4" />
          </linearGradient>
        </defs>
        <rect
          x="252"
          y="256"
          width="408"
          height="496"
          rx="58"
          fill={`url(#${backId})`}
          fillOpacity="0.92"
        />
        <rect x="404" y="196" width="104" height="58" rx="28" fill={`url(#${backId})`} />
        <rect x="342" y="228" width="228" height="60" rx="30" fill="#70EAFA" fillOpacity="0.9" />
        <rect
          x="342"
          y="338"
          width="408"
          height="488"
          rx="58"
          fill={`url(#${frontId})`}
          fillOpacity="0.9"
          stroke="#FFFFFF"
          strokeOpacity="0.45"
          strokeWidth="12"
        />
        <path
          d="M758 190 C762 226 780 244 816 248 C780 252 762 270 758 306 C754 270 736 252 700 248 C736 244 754 226 758 190 Z"
          fill="#38E6DD"
        />
      </svg>
    );
  }

  return (
    <svg
      width={size}
      height={size}
      viewBox="0 0 1024 1024"
      fill="none"
      xmlns="http://www.w3.org/2000/svg"
      className={className}
      aria-hidden="true"
    >
      <defs>
        <linearGradient id={bgId} x1="0.1" y1="0.95" x2="0.92" y2="0.05">
          <stop offset="0%" stopColor="#192872" />
          <stop offset="48%" stopColor="#0E55BD" />
          <stop offset="100%" stopColor="#12A7E8" />
        </linearGradient>
        <linearGradient id={backId} x1="0.2" y1="0" x2="0.8" y2="1">
          <stop offset="0%" stopColor="#FFFFFF" stopOpacity="0.92" />
          <stop offset="58%" stopColor="#E4F0FF" stopOpacity="0.84" />
          <stop offset="100%" stopColor="#BDD4F4" stopOpacity="0.8" />
        </linearGradient>
        <linearGradient id={frontId} x1="0.12" y1="0.08" x2="0.88" y2="0.95">
          <stop offset="0%" stopColor="#FFFFFF" stopOpacity="0.88" />
          <stop offset="52%" stopColor="#D8EAFF" stopOpacity="0.54" />
          <stop offset="100%" stopColor="#9BC5F5" stopOpacity="0.46" />
        </linearGradient>
        <linearGradient id={clipId} x1="0" y1="0" x2="0" y2="1">
          <stop offset="0%" stopColor="#FFFFFF" stopOpacity="0.96" />
          <stop offset="100%" stopColor="#C8DCF8" stopOpacity="0.76" />
        </linearGradient>
        <radialGradient id={glowId} cx="50%" cy="50%" r="50%">
          <stop offset="0%" stopColor="#7AFEF2" stopOpacity="0.72" />
          <stop offset="100%" stopColor="#7AFEF2" stopOpacity="0" />
        </radialGradient>
        <filter id={shadowId} x="-16%" y="-14%" width="134%" height="136%">
          <feDropShadow dx="0" dy="22" stdDeviation="24" floodColor="#071338" floodOpacity="0.34" />
        </filter>
      </defs>

      <rect width="1024" height="1024" rx="228" fill={`url(#${bgId})`} />
      <rect
        x="10"
        y="10"
        width="1004"
        height="1004"
        rx="218"
        stroke="#FFFFFF"
        strokeOpacity="0.18"
        strokeWidth="16"
      />

      {/* Back clipboard body & clasp */}
      <g filter={`url(#${shadowId})`}>
        <rect
          x="266"
          y="258"
          width="408"
          height="498"
          rx="52"
          fill={`url(#${backId})`}
          stroke="#FFFFFF"
          strokeOpacity="0.65"
          strokeWidth="10"
        />
        <rect
          x="416"
          y="198"
          width="108"
          height="60"
          rx="28"
          fill={`url(#${clipId})`}
          stroke="#FFFFFF"
          strokeOpacity="0.72"
          strokeWidth="8"
        />
        <rect
          x="352"
          y="228"
          width="236"
          height="64"
          rx="32"
          fill={`url(#${clipId})`}
          stroke="#FFFFFF"
          strokeOpacity="0.78"
          strokeWidth="9"
        />
      </g>

      {/* Overlapping foreground frosted glass sheet */}
      <g filter={`url(#${shadowId})`}>
        <rect
          x="350"
          y="338"
          width="408"
          height="488"
          rx="52"
          fill={`url(#${frontId})`}
          stroke="#FFFFFF"
          strokeOpacity="0.78"
          strokeWidth="11"
        />
      </g>

      {/* Mint-cyan 4-point sparkle */}
      <circle cx="750" cy="248" r="96" fill={`url(#${glowId})`} />
      <path
        d="M750 190 C754 226 772 244 808 248 C772 252 754 270 750 306 C746 270 728 252 692 248 C728 244 746 226 750 190 Z"
        fill="#9CFFF6"
      />
    </svg>
  );
}
