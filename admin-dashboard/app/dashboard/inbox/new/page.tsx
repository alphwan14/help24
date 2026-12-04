import { startFromParam } from "@/lib/support-inboxes";
import NewMessageForm from "./NewMessageForm";

/**
 * Write to a member first, by email. `?from=security` opens it as Help24
 * Security and `?from=dataprotection` as Help24 Data Protection (those views
 * link here that way); otherwise Help24 Support.
 */
export default async function NewMessagePage({ searchParams }: { searchParams: Promise<{ email?: string; from?: string }> }) {
  const { email, from } = await searchParams;
  return (
    <NewMessageForm
      initialEmail={typeof email === "string" ? email.slice(0, 320) : ""}
      initialFrom={startFromParam(from)}
    />
  );
}
