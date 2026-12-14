"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { startAuthentication } from "@simplewebauthn/browser";
import { ACTIVE_AT_KEY } from "@/lib/session-limits";
import { signOutOfConsole } from "@/lib/sign-out-client";

type State = "idle" | "working" | "failed";

/**
 * One button: the phone asks for the fingerprint, face or screen lock it
 * already uses, and the server checks the passkey's signature. Asked once by
 * itself when the screen opens, so most of the time the admin only touches the
 * sensor.
 */
export default function UnlockClient({ next }: { next: string }) {
  const [state, setState] = useState<State>("idle");
  const asked = useRef(false);

  const unlock = useCallback(async () => {
    setState("working");
    try {
      const r = await fetch("/api/device/unlock-options", { method: "POST" });
      if (r.status === 401 || r.status === 403) {
        // No session, or this phone no longer holds a trusted passkey.
        window.location.assign("/login");
        return;
      }
      const body = (await r.json()) as { options?: Parameters<typeof startAuthentication>[0]["optionsJSON"] };
      if (!body.options) throw new Error("options");
      const assertion = await startAuthentication({ optionsJSON: body.options });
      const v = await fetch("/api/device/unlock", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(assertion),
      });
      if (!v.ok) throw new Error("verify");
      try {
        // A fresh start for the idle limit, or the console would lock again
        // at once on the last activity from before it locked.
        localStorage.setItem(ACTIVE_AT_KEY, String(Date.now()));
      } catch {
        /* private mode */
      }
      window.location.replace(next);
    } catch (e) {
      setState((e as Error)?.name === "NotAllowedError" ? "idle" : "failed");
    }
  }, [next]);

  useEffect(() => {
    if (asked.current) return;
    asked.current = true;
    if (document.visibilityState === "visible") void unlock();
  }, [unlock]);

  const otherWay = async () => {
    setState("working");
    // Signing in another way also stops trusting this phone, so a passkey that
    // was deleted from the phone can never keep the admin at this screen.
    await fetch("/api/device/forget", { method: "POST" }).catch(() => undefined);
    await signOutOfConsole("/login");
  };

  return (
    <div className="space-y-3">
      {state === "failed" && (
        <div role="alert" className="rounded-lg border border-critical-200 bg-critical-50 px-3.5 py-3 text-[13px] leading-snug text-critical-700">
          That didn&apos;t work. Try again.
        </div>
      )}
      <button type="button" className="btn-primary w-full gap-2" onClick={unlock} disabled={state === "working"}>
        <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth={1.8} strokeLinecap="round" className="h-[18px] w-[18px]" aria-hidden>
          <path d="M12 11v3m-4.5-3.5a4.5 4.5 0 0 1 9 0V14a8 8 0 0 1-1.2 4.2M7.5 10.5V14a8 8 0 0 0 1.4 4.5M4.8 8A8 8 0 0 1 19.2 8M4 12.5v1.5m16-1.5v.5" />
        </svg>
        {state === "working" ? "Unlocking" : "Unlock"}
      </button>
      <button type="button" className="btn-ghost w-full" onClick={otherWay} disabled={state === "working"}>
        Sign in another way
      </button>
    </div>
  );
}
