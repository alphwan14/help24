"use client";

/**
 * What kind of screen the console is on. Browser-only (call after mount).
 *
 * Installing is offered on phones and tablets only. A laptop already has the
 * console one tab away, and the admin asked that the offer stay off the web.
 */

type UAData = { mobile?: boolean; platform?: string };

export function isMobileDevice(): boolean {
  const uad = (navigator as Navigator & { userAgentData?: UAData }).userAgentData;
  if (uad && typeof uad.mobile === "boolean") return uad.mobile || uad.platform === "Android";
  const ua = navigator.userAgent;
  if (/Android|iPhone|iPad|iPod|Mobile/i.test(ua)) return true;
  // iPadOS asks for the desktop site and says it is a Mac; touch gives it away.
  return /Macintosh/.test(ua) && navigator.maxTouchPoints > 1;
}

export function isIOS(): boolean {
  const ua = navigator.userAgent;
  return /iPhone|iPad|iPod/.test(ua) || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1);
}

/** Opened from the home screen, not in a browser tab. */
export function isInstalledApp(): boolean {
  return (
    window.matchMedia?.("(display-mode: standalone)").matches ||
    window.matchMedia?.("(display-mode: fullscreen)").matches ||
    (navigator as Navigator & { standalone?: boolean }).standalone === true
  );
}

/** A fingerprint, face or screen lock can confirm it is the phone's owner. */
export async function canUsePasskeyHere(): Promise<boolean> {
  try {
    return (
      typeof window.PublicKeyCredential === "function" &&
      (await window.PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable())
    );
  } catch {
    return false;
  }
}

/** Remembered "Not now", so a dismissed offer stays away for a while. */
export function dismissedRecently(key: string, forMs: number): boolean {
  try {
    const at = Number(localStorage.getItem(key));
    return Number.isFinite(at) && at > 0 && Date.now() - at < forMs;
  } catch {
    return false;
  }
}

export function rememberDismissed(key: string): void {
  try {
    localStorage.setItem(key, String(Date.now()));
  } catch {
    /* private mode: it shows again next time, which is harmless */
  }
}
