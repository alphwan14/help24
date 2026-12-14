"use client";

import { useEffect, useState } from "react";
import { startRegistration } from "@simplewebauthn/browser";
import { canUsePasskeyHere, dismissedRecently, isInstalledApp, rememberDismissed } from "./device";

/**
 * "Stay signed in on this phone", offered inside the INSTALLED console only.
 *
 * Turning it on saves a passkey on this phone (the fingerprint, face or screen
 * lock the phone already has). From then on the console locks instead of
 * signing out, and opens again with a touch (lib/device-trust-policy.ts).
 * "Not now" puts the offer away for a week; the normal limits apply meanwhile.
 */

const DISMISSED_KEY = "h24_stay_signed_in_dismissed_at";
const QUIET_FOR_MS = 7 * 24 * 60 * 60 * 1000;

type State = "hidden" | "offer" | "working" | "failed" | "done";

export default function StaySignedInOffer({ trusted, onTrusted }: { trusted: boolean; onTrusted: () => void }) {
  const [state, setState] = useState<State>("hidden");
  const [visible, setVisible] = useState(false);

  useEffect(() => {
    if (trusted || !isInstalledApp() || dismissedRecently(DISMISSED_KEY, QUIET_FOR_MS)) return;
    let live = true;
    void canUsePasskeyHere().then((ok) => {
      if (!live || !ok) return;
      setState("offer");
      setTimeout(() => live && setVisible(true), 1200);
    });
    return () => {
      live = false;
    };
  }, [trusted]);

  if (state === "hidden") return null;

  const close = () => {
    setVisible(false);
    setTimeout(() => setState("hidden"), 250);
  };

  const notNow = () => {
    rememberDismissed(DISMISSED_KEY);
    close();
  };

  const turnOn = async () => {
    setState("working");
    try {
      const r = await fetch("/api/device/register-options", { method: "POST" });
      const body = (await r.json()) as { ok: boolean; options?: Parameters<typeof startRegistration>[0]["optionsJSON"] };
      if (!r.ok || !body.options) throw new Error("options");
      const credential = await startRegistration({ optionsJSON: body.options });
      const v = await fetch("/api/device/register", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify(credential),
      });
      if (!v.ok) throw new Error("verify");
      setState("done");
      onTrusted();
      setTimeout(close, 2500);
    } catch (e) {
      // Closing the phone's own prompt is a choice, not a failure.
      setState((e as Error)?.name === "NotAllowedError" ? "offer" : "failed");
    }
  };

  return (
    <div
      role="region"
      aria-label="Stay signed in on this phone"
      className={`fixed inset-x-3 bottom-[calc(12px+env(safe-area-inset-bottom))] z-30 mx-auto max-w-md transition-all duration-300 ease-out motion-reduce:transition-none ${
        visible ? "translate-y-0 opacity-100" : "pointer-events-none translate-y-3 opacity-0"
      }`}
    >
      <div className="card p-4 shadow-lg">
        {state === "done" ? (
          <p className="text-sm font-medium text-gray-900" role="status">
            Done. This phone stays signed in.
          </p>
        ) : (
          <>
            <p className="text-sm font-semibold text-gray-900">Stay signed in on this phone</p>
            <p className="mt-0.5 text-xs leading-snug text-gray-500">
              {state === "failed"
                ? "That didn't work. You can try again."
                : "Open the console with your fingerprint or face instead of signing in again. You sign in fully once a month."}
            </p>
            <div className="mt-3 flex justify-end gap-2">
              <button type="button" className="btn-ghost px-3" onClick={notNow} disabled={state === "working"}>
                Not now
              </button>
              <button type="button" className="btn-primary px-4" onClick={turnOn} disabled={state === "working"}>
                {state === "working" ? "Turning on" : "Turn on"}
              </button>
            </div>
          </>
        )}
      </div>
    </div>
  );
}
