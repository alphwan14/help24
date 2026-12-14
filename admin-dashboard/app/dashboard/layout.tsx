import { cookies } from "next/headers";
import AdminShell from "@/components/AdminShell";
import { adminAppMetadata, adminAppViewport } from "@/lib/app-metadata";
import { DEVICE_COOKIE, readDevice } from "@/lib/device-trust";

export const metadata = adminAppMetadata;
export const viewport = adminAppViewport;

export default async function DashboardLayout({ children }: { children: React.ReactNode }) {
  // Whose passkey this phone holds, if any (lib/device-trust-policy.ts). The
  // shell compares it with the signed-in admin to lock instead of signing out
  // when idle; middleware is what actually enforces the lock.
  const device = await readDevice((await cookies()).get(DEVICE_COOKIE)?.value);

  // AdminShell (client) owns the single arbitration-restore + readiness gate and
  // renders the sidebar + main layout once arbitration access is confirmed.
  return <AdminShell deviceOwner={device?.s ?? null}>{children}</AdminShell>;
}
