"use client";

import { useEffect, useState, useSyncExternalStore } from "react";
import { dismissedRecently, isIOS, isInstalledApp, isMobileDevice, rememberDismissed } from "./device";

/**
 * "Install Help24 Admin", once, quietly, at the bottom of the screen.
 *
 * Phones and tablets only, never on a laptop or desktop. Never inside the
 * installed app, and never in a browser tab once the console is already on the
 * home screen (getInstalledRelatedApps, through the manifest's
 * related_applications). "Not now" puts it away for 30 days.
 *
 * When Chrome announces the page as installable (beforeinstallprompt), one tap
 * installs it. Chrome withholds that announcement until it judges the visitor
 * engaged (seen on the S20+: its menu offered "Install" while the page never
 * heard), and Samsung Internet, Firefox and Safari never send it. Those get
 * one line saying where the browser keeps it instead.
 */

const DISMISSED_KEY = "h24_install_dismissed_at";
const QUIET_FOR_MS = 30 * 24 * 60 * 60 * 1000;
/** How long to wait for Chrome's announcement before saying where the menu is. */
const WAIT_FOR_PROMPT_MS = 3500;

type Related = { platform: string; url?: string };
async function installedAlready(): Promise<boolean> {
  try {
    const nav = navigator as Navigator & { getInstalledRelatedApps?: () => Promise<Related[]> };
    if (typeof nav.getInstalledRelatedApps !== "function") return false;
    return (await nav.getInstalledRelatedApps()).some((a) => a.platform === "webapp");
  } catch {
    return false;
  }
}

type InstallEvent = Event & { prompt: () => Promise<void>; userChoice: Promise<{ outcome: "accepted" | "dismissed" }> };

// Chrome announces installability once per page load, sometimes before React
// has mounted anything, so the announcement is caught as soon as this module
// loads and kept here.
let pending: InstallEvent | null = null;
const subscribers = new Set<() => void>();
const notify = () => subscribers.forEach((f) => f());
if (typeof window !== "undefined") {
  window.addEventListener("beforeinstallprompt", (e) => {
    e.preventDefault(); // our banner instead of Chrome's own bar
    pending = e as InstallEvent;
    notify();
  });
  window.addEventListener("appinstalled", () => {
    pending = null;
    notify();
  });
}
const subscribe = (f: () => void) => {
  subscribers.add(f);
  return () => subscribers.delete(f);
};

export default function InstallBanner() {
  const installEvent = useSyncExternalStore(subscribe, () => pending, () => null);
  const [eligible, setEligible] = useState<"android" | "ios" | null>(null);
  const [waited, setWaited] = useState(false);
  const [visible, setVisible] = useState(false);

  useEffect(() => {
    if (!isMobileDevice() || isInstalledApp() || dismissedRecently(DISMISSED_KEY, QUIET_FOR_MS)) return;
    let live = true;
    const t = setTimeout(() => live && setWaited(true), WAIT_FOR_PROMPT_MS);
    void installedAlready().then((yes) => {
      if (live && !yes) setEligible(isIOS() ? "ios" : "android");
    });
    return () => {
      live = false;
      clearTimeout(t);
    };
  }, []);

  // One tap when Chrome offers it; otherwise, after a short wait, where the menu is.
  const oneTap = eligible === "android" && installEvent != null;
  const show = eligible === "ios" || oneTap || (eligible === "android" && waited);
  // In after the page has settled, so it never competes with the page itself.
  useEffect(() => {
    if (!show) return;
    const t = setTimeout(() => setVisible(true), 1200);
    return () => clearTimeout(t);
  }, [show]);

  if (!show) return null;

  const dismiss = () => {
    rememberDismissed(DISMISSED_KEY);
    setVisible(false);
    setTimeout(() => setEligible(null), 250);
  };

  const install = async () => {
    const e = pending;
    if (!e) return;
    await e.prompt();
    const { outcome } = await e.userChoice;
    pending = null;
    notify();
    if (outcome === "dismissed") rememberDismissed(DISMISSED_KEY);
    setEligible(null);
  };

  return (
    <div
      role="region"
      aria-label="Install Help24 Admin"
      className={`fixed inset-x-3 bottom-[calc(12px+env(safe-area-inset-bottom))] z-30 mx-auto max-w-md transition-all duration-300 ease-out motion-reduce:transition-none ${
        visible ? "translate-y-0 opacity-100" : "pointer-events-none translate-y-3 opacity-0"
      }`}
    >
      <div className="card flex items-center gap-3 p-3 shadow-lg">
        {/* eslint-disable-next-line @next/next/no-img-element -- a fixed 40px icon from /public */}
        <img src="/app-icons/icon-192.png" alt="" width={40} height={40} className="h-10 w-10 shrink-0 rounded-[10px]" />
        <div className="min-w-0 flex-1">
          <p className="text-sm font-semibold text-gray-900">Install Help24 Admin</p>
          <p className="text-xs leading-snug text-gray-500">
            {eligible === "ios"
              ? "Tap Share, then Add to Home Screen."
              : oneTap
                ? "Open it from your home screen."
                : "From the browser menu, add it to your Home screen."}
          </p>
        </div>
        {!oneTap ? (
          <button type="button" className="btn-ghost shrink-0 px-3" onClick={dismiss}>
            Got it
          </button>
        ) : (
          <>
            <button type="button" className="btn-ghost shrink-0 px-2.5" onClick={dismiss}>
              Not now
            </button>
            <button type="button" className="btn-primary shrink-0 px-3.5" onClick={install}>
              Install
            </button>
          </>
        )}
      </div>
    </div>
  );
}
