import OverviewHeader from "./OverviewHeader";
import { greetingName } from "@/lib/greeting-cookie";
import { DEFAULT_TIME_ZONE, dateLine, greetingForHour, hourIn } from "@/lib/greeting";

export default async function OverviewLayout({ children }: { children: React.ReactNode }) {
  // The greeting is in the first HTML: the name from the cookie set at sign-in
  // (lib/greeting-cookie.ts), the time of day in Nairobi. The browser re-reads
  // the clock in the viewer's own zone after mount, which only changes the
  // words for someone outside East Africa time.
  const now = new Date();
  const initial = {
    greeting: greetingForHour(hourIn(DEFAULT_TIME_ZONE, now)),
    date: dateLine(DEFAULT_TIME_ZONE, now),
    name: await greetingName(),
  };
  // The heading, the Overview tabs and, on General, the attention queue.
  return (
    <div>
      <OverviewHeader initial={initial} />
      {children}
    </div>
  );
}
