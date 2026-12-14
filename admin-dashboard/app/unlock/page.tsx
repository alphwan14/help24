import AuthShell from "@/components/auth/AuthShell";
import RegisterServiceWorker from "@/components/pwa/RegisterServiceWorker";
import { SIGN_IN_HELP } from "@/lib/auth-audiences";
import { adminAppMetadata, adminAppViewport } from "@/lib/app-metadata";
import { greetingName } from "@/lib/greeting-cookie";
import { safeNext } from "@/lib/device-trust-policy";
import UnlockClient from "./UnlockClient";

export const metadata = adminAppMetadata;
export const viewport = adminAppViewport;
export const dynamic = "force-dynamic";

/**
 * /unlock: the lock screen of a phone that stays signed in
 * (lib/device-trust-policy.ts). Middleware sends a locked phone here and lets
 * nobody else in: no session goes to /login, an unlocked one goes on.
 */
export default async function UnlockPage({ searchParams }: { searchParams: Promise<{ next?: string }> }) {
  const { next } = await searchParams;
  const name = await greetingName();
  return (
    <AuthShell
      product="Help24 Operations"
      notice="Authorised Help24 staff only"
      help={SIGN_IN_HELP}
      title={name ? `Welcome back, ${name}` : "Welcome back"}
      subtitle="Unlock to continue to Help24 Operations"
    >
      <UnlockClient next={safeNext(next)} />
      <RegisterServiceWorker />
    </AuthShell>
  );
}
