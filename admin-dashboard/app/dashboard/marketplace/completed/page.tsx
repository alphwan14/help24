import { createServiceClient } from "@/lib/supabase-server";
import { Suspense } from "react";
import RecordList from "@/components/RecordList";
import { maskMediaUrl } from "@/lib/media-link";
import { fmtDay } from "@/lib/payment-items";
import { personActions } from "@/lib/post-items";
import { fmtPhone } from "@/lib/provider-matching";
import { ratingLabel, type ProviderRep } from "@/lib/reputation";

// Rendered per request. `revalidate = 60` read as "at most a minute old", but
// Next rebuilds such a page only when someone asks, and answers that request
// with the old render — on 2026-10-29 the Jobs page left out a job posted 30
// minutes earlier. The dashboard is quiet and each query is one round trip:
// fresh beats fast here (lib/route-freshness.test.mjs).
export const dynamic = "force-dynamic";

// Sourced from provider_reputation (server-derived, same as the mobile app) —
// the dead users.* stat columns are not read.

type CompletedRow = ProviderRep & {
  name: string | null;
  email: string | null;
  phone_number: string | null;
  photo: string | null;
  created_at: string | null;
};


async function getCompletedProviders(): Promise<CompletedRow[]> {
  const db = createServiceClient();
  const { data: reps, error } = await db
    .from("provider_reputation")
    .select(
      "provider_id, completed_jobs, avg_rating, total_reviews, completion_rate, dispute_rate, open_disputes, tier",
    )
    .gt("completed_jobs", 0)
    .order("completed_jobs", { ascending: false })
    .limit(200);
  if (error) console.error("[marketplace/completed] ERROR:", error.message);
  const repRows = (reps ?? []) as ProviderRep[];
  if (repRows.length === 0) return [];

  const { data: users } = await db
    .from("users")
    .select("id, name, email, phone_number, avatar_url, profile_image, created_at")
    .in("id", repRows.map((r) => r.provider_id));
  const byId = new Map((users ?? []).map((u) => [u.id, u]));

  return repRows.map((r) => {
    const u = byId.get(r.provider_id);
    return {
      ...r,
      name: u?.name ?? null,
      email: u?.email ?? null,
      phone_number: u?.phone_number ?? null,
      photo: u?.avatar_url || u?.profile_image || null,
      created_at: u?.created_at ?? null,
    };
  });
}

export default async function CompletedPage() {
  const rows = await getCompletedProviders();

  const totalCompleted = rows.reduce((s, r) => s + (r.completed_jobs ?? 0), 0);

  return (
    <div className="space-y-4">
      <p className="text-gray-500 text-sm">
        {rows.length} provider{rows.length !== 1 ? "s" : ""} · {totalCompleted.toLocaleString("en-KE")} total jobs completed
      </p>
      <Suspense>
        <RecordList
          items={rows.map((r) => {
            const href = `/dashboard/users/${encodeURIComponent(r.provider_id)}`;
            const rating = ratingLabel(r);
            return {
              id: r.provider_id,
              href,
              person: { name: r.name || r.email || "Unnamed provider", photo: maskMediaUrl(r.photo) },
              title: r.name || r.email || "Unnamed provider",
              marks: rating ? [{ label: rating, tone: "caution" as const }] : [],
              lines: [[r.email, r.phone_number ? fmtPhone(r.phone_number) : null], [r.created_at ? `Joined ${fmtDay(r.created_at)}` : null, r.open_disputes ? `${r.open_disputes} open ${r.open_disputes === 1 ? "dispute" : "disputes"}` : null]],
              aside: `${r.completed_jobs} ${r.completed_jobs === 1 ? "job" : "jobs"}`,
              status: r.tier ? { label: r.tier.replace(/_/g, " ").replace(/^\w/, (c) => c.toUpperCase()), tone: "neutral" as const } : null,
              tags: r.open_disputes ? ["disputes"] : [],
              search: [r.provider_id, r.phone_number].filter(Boolean).join(" "),
              actions: personActions("provider", r.provider_id, { email: r.email, phone: r.phone_number }),
            };
          })}
          views={[{ id: "disputes", label: "With open disputes" }]}
          noun={["provider", "providers"]}
          searchPlaceholder="Search name, email, phone"
          emptyTitle="No completed jobs yet."
          testId="completed-list"
        />
      </Suspense>
    </div>
  );
}
