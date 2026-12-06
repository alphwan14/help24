import { SectionNav } from "@/components/SectionTabs";

export default function InboxLayout({ children }: { children: React.ReactNode }) {
  return (
    <div>
      <div className="page-header">
        <h1>Inbox</h1>
        <p>
          Messages from the app and mail to support@, info@, security@ and dataprotection@. Answers go back the way they
          came.
        </p>
      </div>
      <SectionNav section="inbox" />
      {children}
    </div>
  );
}
