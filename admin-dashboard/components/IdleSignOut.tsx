"use client";

import { useEffect } from "react";
import { getSupabaseBrowser } from "@/lib/supabase-browser";
import { signOutOfConsole } from "@/lib/sign-out-client";
import { ACTIVE_AT_KEY, pastIdleLimit, signedInAt } from "@/lib/session-limits";

const WRITE_EVERY = 10_000;
const CHECK_EVERY = 20_000;
/** On a trusted phone, activity the server cannot see renews the unlock this often. */
const TOUCH_EVERY = 5 * 60_000;

/**
 * The 30-minute idle limit (lib/session-limits.ts). Any touch in any console
 * tab (a key, a click, a scroll, a pointer move) counts as activity, shared
 * through localStorage, so reading in one tab keeps the others signed in.
 * When nobody has touched the console for 30 minutes, every tab signs out.
 * A laptop that slept past the limit signs out the moment it wakes.
 *
 * On a phone the admin trusted with a passkey (lib/device-trust-policy.ts) the
 * same limit LOCKS instead: the sign-in stays, and /unlock asks for their
 * fingerprint or face. While they read or scroll, the unlock is renewed every
 * few minutes, because middleware only sees page requests.
 */
export default function IdleSignOut({ enabled, trusted = false }: { enabled: boolean; trusted?: boolean }) {
  useEffect(() => {
    if (!enabled) return;
    let lastWrite = 0;
    let lastTouch = Date.now();
    let signedIn: number | null = null;
    let leaving = false;

    const read = (): number | null => {
      try {
        const v = Number(localStorage.getItem(ACTIVE_AT_KEY));
        return Number.isFinite(v) && v > 0 ? v : null;
      } catch {
        return null;
      }
    };
    const touch = () => {
      const now = Date.now();
      if (now - lastWrite < WRITE_EVERY) return;
      lastWrite = now;
      try {
        localStorage.setItem(ACTIVE_AT_KEY, String(now));
      } catch {
        /* private mode: this tab still counts its own activity below */
      }
    };
    // This tab's own last touch. Opening the page does not count until the
    // check below has run: reopening a tab after two idle hours is not activity.
    let local = 0;
    const lockNow = () => {
      leaving = true;
      const here = window.location.pathname + window.location.search;
      void fetch("/api/device/lock", { method: "POST" })
        .catch(() => undefined)
        .finally(() => window.location.assign(`/unlock?next=${encodeURIComponent(here)}`));
    };
    const keepUnlocked = () => {
      const now = Date.now();
      if (!trusted || leaving || now - lastTouch < TOUCH_EVERY) return;
      lastTouch = now;
      void fetch("/api/device/touch", { method: "POST" })
        .then((r) => {
          if (r.status === 401 && !leaving) lockNow();
        })
        .catch(() => undefined);
    };
    const onActivity = () => {
      local = Date.now();
      touch();
      keepUnlocked();
    };
    const check = () => {
      if (leaving) return;
      const last = Math.max(read() ?? 0, local);
      if (pastIdleLimit(last, signedIn)) {
        if (trusted) {
          lockNow();
          return;
        }
        leaving = true;
        void signOutOfConsole("/login?error=signed-out-idle");
      }
    };

    void getSupabaseBrowser()
      .auth.getSession()
      .then((res: { data: { session: { access_token: string } | null } }) => {
        signedIn = signedInAt(res.data.session?.access_token);
        check();
        if (!leaving) {
          local = Date.now();
          touch();
        }
      });

    const events = ["pointerdown", "pointermove", "keydown", "wheel", "touchstart", "scroll"] as const;
    for (const e of events) window.addEventListener(e, onActivity, { passive: true, capture: true });
    const onVisible = () => document.visibilityState === "visible" && check();
    document.addEventListener("visibilitychange", onVisible);
    window.addEventListener("focus", check);
    const timer = setInterval(check, CHECK_EVERY);

    return () => {
      for (const e of events) window.removeEventListener(e, onActivity, { capture: true });
      document.removeEventListener("visibilitychange", onVisible);
      window.removeEventListener("focus", check);
      clearInterval(timer);
    };
  }, [enabled, trusted]);

  return null;
}
