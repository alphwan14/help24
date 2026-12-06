"use client";

import { useState } from "react";

/**
 * A person, as a face. The dashboard used to show names only (the Inbox) or a
 * grey initial even where a photo existed (the account card): members upload
 * a photo in the app or sign up with Google, and that photo is who they are to
 * the team.
 *
 * The photo when there is one; otherwise, or if it fails to load, initials on
 * a soft tint picked from the name, so the same person always gets the same
 * colour and two people side by side rarely share one.
 */

const TINTS = [
  "bg-info-50 text-info-700",
  "bg-positive-50 text-positive-700",
  "bg-caution-50 text-caution-700",
  "bg-gray-100 text-gray-600",
  "bg-critical-50 text-critical-700",
] as const;

/** Up to two letters: first and last word ("Wanjiku Mwangi" → "WM"), or an
 *  email's first letter. */
export function initialsOf(name: string | null | undefined): string {
  const words = (name ?? "").replace(/@.*/, "").split(/[\s._-]+/).filter((w) => /[a-z0-9]/i.test(w));
  if (!words.length) return "?";
  const first = words[0][0];
  const last = words.length > 1 ? words[words.length - 1][0] : "";
  return (first + last).toUpperCase();
}

export function tintOf(name: string | null | undefined): string {
  let h = 0;
  for (const ch of (name ?? "").toLowerCase()) h = (h * 31 + ch.charCodeAt(0)) >>> 0;
  return TINTS[h % TINTS.length];
}

export default function PersonAvatar({
  name,
  src,
  size = 36,
  className = "",
}: {
  name: string | null | undefined;
  src?: string | null;
  size?: number;
  className?: string;
}) {
  const [failed, setFailed] = useState(false);
  const style = { width: size, height: size, fontSize: Math.max(10, Math.round(size * 0.36)) };
  if (src && !failed) {
    return (
      // eslint-disable-next-line @next/next/no-img-element
      <img
        src={src}
        alt=""
        style={style}
        loading="lazy"
        // Google's photo links refuse some referrers; the photo is not secret.
        referrerPolicy="no-referrer"
        onError={() => setFailed(true)}
        className={`shrink-0 rounded-full bg-gray-100 object-cover ${className}`}
      />
    );
  }
  return (
    <span
      aria-hidden="true"
      style={style}
      className={`inline-flex shrink-0 select-none items-center justify-center rounded-full font-semibold ${tintOf(name)} ${className}`}
    >
      {initialsOf(name)}
    </span>
  );
}
