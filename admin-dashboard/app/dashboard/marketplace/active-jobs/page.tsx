import { Suspense } from "react";
import { createServiceClient } from "@/lib/supabase-server";
import RecordList from "@/components/RecordList";
import { ErrorState } from "@/components/moderation/States";
import { personActions, postItem } from "@/lib/post-items";
import { fmtPhone } from "@/lib/provider-matching";
import { loadPeople, type Person } from "@/lib/marketplace-people";
import { requestBudgetLabel } from "@/lib/post-display";

// Live money and job state. This page was prerendered at build time, so it
// showed the database as of the last deploy — and the alerts link here.
export const dynamic = "force-dynamic";

type JobRow = {
  id: string;
  title: string;
  category: string;
  location: string;
  price: number;
  pricing_type: string;
  status: string;
  archived_at: string | null;
  author_user_id: string | null;
  selected_provider_id: string | null;
  created_at: string;
};


async function getActiveJobs() {
  const db = createServiceClient();
  const { data, error } = await db
    .from("posts")
    .select("id, title, category, location, price, pricing_type, status, archived_at, author_user_id, selected_provider_id, created_at")
    .eq("type", "request")
    .not("selected_provider_id", "is", null)
    .order("created_at", { ascending: false })
    .limit(200);
  // A failed read is an error on screen, never "No active jobs."
  if (error) return { rows: [] as JobRow[], error: error.message };
  return { rows: (data ?? []) as unknown as JobRow[], error: null as string | null };
}

export default async function ActiveJobsPage() {
  const { rows, error: loadError } = await getActiveJobs();

  // Both people on every job, with the number to call — the dashboard cannot
  // message users outside a dispute.
  let people = new Map<string, Person>();
  let peopleError: string | null = null;
  try {
    people = await loadPeople(rows.flatMap((r) => [r.author_user_id, r.selected_provider_id]));
  } catch (e) {
    peopleError = e instanceof Error ? e.message : String(e);
  }

  return (
    <div className="space-y-4">
      {peopleError && (
        <p className="card p-3 text-[12.5px] text-critical-700">
          Contact details could not be loaded ({peopleError}). Names, photos and numbers are missing below because of that. Reload to try again.
        </p>
      )}
      {loadError ? (
        <ErrorState message={`Active jobs could not be loaded: ${loadError}`} />
      ) : (
        <Suspense>
          <RecordList
            items={rows.map((r) => {
              const provider = r.selected_provider_id ? people.get(r.selected_provider_id) : undefined;
              const providerName = provider?.name || provider?.email || (r.selected_provider_id ? `${r.selected_provider_id.slice(0, 12)}…` : "Unknown");
              return postItem(r, {
                author: r.author_user_id ? people.get(r.author_user_id) : undefined,
                authorLabel: "client",
                money: requestBudgetLabel(r.price),
                status: r.archived_at ? undefined : { label: "In progress", tone: "caution" },
                extraLines: [[`Provider: ${providerName}`, provider?.phone ? fmtPhone(provider.phone) : null]],
                actions: personActions("provider", r.selected_provider_id, provider),
              });
            })}
            noun={["active job", "active jobs"]}
            searchPlaceholder="Search job, client, provider, phone"
            emptyTitle="No active jobs."
            emptyHint="A request moves here once the client chooses a provider."
            testId="active-jobs-list"
          />
        </Suspense>
      )}
    </div>
  );
}
