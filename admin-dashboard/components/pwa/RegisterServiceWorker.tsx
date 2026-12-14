"use client";

import { useEffect } from "react";

/**
 * Registers /sw.js, which makes the console installable and shows a calm
 * offline page when there is no signal. It caches no console data (see the
 * comment at the top of public/sw.js). Production only: a worker in
 * development outlives restarts and confuses hot reload.
 */
export default function RegisterServiceWorker() {
  useEffect(() => {
    if (process.env.NODE_ENV !== "production" || !("serviceWorker" in navigator)) return;
    navigator.serviceWorker.register("/sw.js", { scope: "/" }).catch(() => undefined);
  }, []);
  return null;
}
