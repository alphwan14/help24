import { redirect } from "next/navigation";
import { Suspense } from "react";
import { FilterResults, FilterScope } from "@/components/FilterTransition";
import { createServiceClient } from "@/lib/supabase-server";
import RecordList, { type RecordMark } from "@/components/RecordList";
import { ErrorState } from "@/components/moderation/States";
import { postItem } from "@/lib/post-items";
import { requestBudgetLabel, schemasByName, smartAnswerLines, type Json } from "@/lib/post-display";
import { CANNOT_TAKE_WORK, loadMatchingData } from "@/lib/marketplace-people";
import { candidatesFor, countByTier, type MatchTier } from "@/lib/provider-matching";

type RequestRow = {
  id: string;
  title: string;
  description: string | null;
  category: string;
  location: string;
  latitude: number | null;
  longitude: number | null;
  price: number;
  pricing_type: string;
  urgency: string;
  status: string;
  archived_at: string | null;
  author_user_id: string | null;
  selected_provider_id: string | null;
  created_at: string;
  attributes: Json | null;
  users: { name: string | null; email: string | null; phone_number: string | null; avatar_url: string | null; profile_image: string | null } | null;
};



async function getRequests() {
  const db = createServiceClient();
  const query = db
    .from("posts")
    .select("id, title, description, category, location, latitude, longitude, price, pricing_type, urgency, status, archived_at, author_user_id, selected_provider_id, created_at, attributes, users(name, email, phone_number, avatar_url, profile_image)")
    .eq("type", "request")
    .order("created_at", { ascending: false })
    .limit(200);

  const { data, error } = await query;
  // A failed read is an error on screen, never "No requests found."
  if (error) return { rows: [] as RequestRow[], error: error.message };
  return { rows: (data ?? []) as unknown as RequestRow[], error: null as string | null };
}

// Smart Posting: category question schemas, for resolving answer labels.
async function getSchemas() {
  const db = createServiceClient();
  const { data } = await db.from("categories").select("name, question_schema");
  return schemasByName(data ?? []);
}

/** Only an open request nobody has been chosen for needs someone found. */
function needsProvider(r: RequestRow): boolean {
  return !r.selected_provider_id && r.status === "open" && !r.archived_at;
}

/** How many people could take each request that still needs someone, by strength of evidence. */
async function getSupply(rows: RequestRow[]): Promise<Map<string, Record<MatchTier, number>>> {
  const data = await loadMatchingData();
  const out = new Map<string, Record<MatchTier, number>>();
  for (const r of rows.filter(needsProvider)) {
    const available = candidatesFor(r, data.seeds, data.registry).filter(
      (c) => !CANNOT_TAKE_WORK.has(data.status.get(c.userId) ?? "active"),
    );
    out.set(r.id, countByTier(available));
  }
  return out;
}

/** Who could take it, strongest evidence first, as a mark after the title. */
function supplyMark(counts: Record<MatchTier, number>): RecordMark {
  if (counts.same) return { label: `${counts.same} doing this work`, tone: "positive" };
  if (counts.related) return { label: `${counts.related} in a related trade`, tone: "info" };
  if (counts.mentions) return { label: `${counts.mentions} possible`, tone: "neutral" };
  return { label: "Nobody can take it", tone: "critical", title: "Nobody on Help24 has a trade or open offer that fits" };
}

const URGENCY: Record<string, RecordMark> = {
  urgent: { label: "Urgent", tone: "critical" },
  soon: { label: "Soon", tone: "caution" },
};


export default async function MarketplaceRequestsPage({
  searchParams,
}: {
  searchParams: Promise<{ status?: string }>;
}) {
  // The Open / Assigned tabs became views of one list; old links keep working.
  const params = await searchParams;
  if (params.status === "open") redirect("/dashboard/marketplace/requests?view=needs");
  if (params.status === "assigned") redirect("/dashboard/marketplace/requests?view=assigned");

  const [{ rows, error: loadError }, schemas] = await Promise.all([getRequests(), getSchemas()]);

  // A failed check is shown as a failed check — never as "Nobody".
  let supply: Map<string, Record<MatchTier, number>> | null = null;
  let supplyError: string | null = null;
  try {
    supply = await getSupply(rows);
  } catch (e) {
    supplyError = e instanceof Error ? e.message : String(e);
  }

  const items = rows.map((r) => {
    const answers = smartAnswerLines(schemas.get(r.category?.toLowerCase() ?? "") ?? null, "request", r.attributes);
    const counts = needsProvider(r) ? supply?.get(r.id) : undefined;
    const supplyM = counts ? supplyMark(counts) : null;
    const tags = [
      ...(needsProvider(r) ? ["needs"] : []),
      ...(r.selected_provider_id ? ["assigned"] : []),
      ...(supplyM?.tone === "critical" ? ["nobody"] : []),
      ...(r.urgency === "urgent" ? ["urgent"] : []),
    ];
    return postItem(r, {
      author: r.users,
      authorLabel: "client",
      money: requestBudgetLabel(r.price),
      details: answers,
      marks: [...(URGENCY[r.urgency] ? [URGENCY[r.urgency]] : []), ...(supplyM ? [supplyM] : [])],
      tags,
    });
  });

  return (
    <FilterScope>
    <div className="space-y-4">
      {supplyError && (
        <p className="card p-3 text-[12.5px] text-critical-700">
          Couldn&apos;t work out who could take these requests ({supplyError}). Rows show no &ldquo;could take it&rdquo; count because of
          that, not because nobody can.
        </p>
      )}
      <FilterResults>
        {loadError ? (
          <ErrorState message={`Requests could not be loaded: ${loadError}`} />
        ) : (
          <Suspense>
            <RecordList
              items={items}
              views={[
                { id: "needs", label: "Needs a provider" },
                { id: "assigned", label: "Provider chosen" },
                { id: "nobody", label: "Nobody can take it" },
                { id: "urgent", label: "Urgent" },
              ]}
              noun={["request", "requests"]}
              searchPlaceholder="Search title, client, phone, area"
              emptyTitle="No requests found."
              testId="requests-list"
            />
          </Suspense>
        )}
      </FilterResults>
    </div>
    </FilterScope>
  );
}
