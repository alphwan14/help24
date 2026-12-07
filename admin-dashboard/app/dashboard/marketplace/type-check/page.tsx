import { Suspense } from "react";
import { createServiceClient } from "@/lib/supabase-server";
import RecordList from "@/components/RecordList";
import { postItem } from "@/lib/post-items";
import ReclassifyListing from "@/components/marketplace/ReclassifyListing";
import { LISTING_TYPE_WORDS, isListingType, reclassifyBlockedReason } from "@/lib/listing-type";
import { suggestPostType, type IntentSuggestion } from "@/lib/post-intent";

// Live listings whose own words say the other kind: "Edger here anyone in
// need of plumber", posted as a Request. Read fresh on every visit, so a
// listing an admin just changed has already left the list.
export const dynamic = "force-dynamic";

type PostRow = {
  id: string;
  title: string;
  description: string | null;
  category: string | null;
  location: string | null;
  type: string;
  status: string | null;
  archived_at: string | null;
  archived_by: string | null;
  author_user_id: string | null;
  selected_provider_id: string | null;
  created_at: string;
  users: { name: string | null; email: string | null; phone_number: string | null; avatar_url: string | null; profile_image: string | null } | null;
};

type Row = PostRow & { suggestion: IntentSuggestion; applications: number; blocked: string | null };


async function getRows(): Promise<{ rows: Row[]; error: string | null }> {
  const db = createServiceClient();
  const { data, error } = await db
    .from("posts")
    .select("id, title, description, category, location, type, status, archived_at, archived_by, author_user_id, selected_provider_id, created_at, users(name, email, phone_number, avatar_url, profile_image)")
    .in("type", ["request", "offer"])
    .is("archived_at", null)
    .order("created_at", { ascending: false })
    .limit(1000);
  if (error) return { rows: [], error: error.message };

  // The same check the app's composer runs (lib/post-intent.ts). Filtered here
  // as well as in the query, so a listing taken down meanwhile never shows.
  const flagged = ((data ?? []) as unknown as PostRow[]).flatMap((p) => {
    if (p.archived_at || (p.type !== "request" && p.type !== "offer")) return [];
    const suggestion = suggestPostType({ chosen: p.type, title: p.title ?? "", description: p.description });
    return suggestion ? [{ ...p, suggestion }] : [];
  });
  if (flagged.length === 0) return { rows: [], error: null };

  const { data: apps } = await db
    .from("applications")
    .select("post_id")
    .in("post_id", flagged.map((p) => p.id));
  const counts = new Map<string, number>();
  for (const a of (apps ?? []) as { post_id: string }[]) counts.set(a.post_id, (counts.get(a.post_id) ?? 0) + 1);

  const rows = flagged.map((p) => ({ ...p, applications: counts.get(p.id) ?? 0, blocked: reclassifyBlockedReason(p) }));
  // The ones an admin can change first, the clearest (a phrase, not only a
  // hint) first among those, newest first within each.
  rows.sort(
    (a, b) =>
      Number(!!a.blocked) - Number(!!b.blocked) ||
      Number(!a.suggestion.strong) - Number(!b.suggestion.strong) ||
      b.created_at.localeCompare(a.created_at),
  );
  return { rows, error: null };
}

function kind(type: string) {
  return isListingType(type) ? LISTING_TYPE_WORDS[type] : null;
}

export default async function TypeCheckPage() {
  const { rows, error } = await getRows();
  const changeable = rows.filter((r) => !r.blocked).length;

  return (
    <div className="space-y-4">
      <div className="space-y-1">
        <p className="text-sm text-gray-700">
          Live requests and offers whose own words read as the other kind, by the same phrase check the app runs before
          posting. A suggestion, not a verdict: open the listing when the words are unclear.
        </p>
        <p className="text-xs text-gray-400">
          {rows.length === 1 ? "1 listing" : `${rows.length} listings`}
          {rows.length > 0 && `, ${changeable} can be changed here`}. A changed listing leaves this list.
        </p>
      </div>
      {error ? (
        <p className="text-[13px] text-critical-700">Couldn&apos;t load the listings ({error}). Reload to try again.</p>
      ) : (
        <Suspense>
          <RecordList
            items={rows.map((r) => {
              const posted = kind(r.type);
              const reads = kind(r.suggestion.type);
              return postItem(r, {
                author: r.users,
                authorLabel: "author",
                status: null,
                marks: [
                  { label: `Reads as ${reads?.name.toLowerCase() ?? r.suggestion.type}`, tone: r.suggestion.strong ? "caution" : "neutral" },
                  ...(r.suggestion.strong ? [] : [{ label: "Weak: words both kinds use", tone: "neutral" as const, title: "Check the listing first." }]),
                ],
                details: [
                  `Posted as ${posted?.name.toLowerCase() ?? r.type}${posted ? `, shows as ${posted.feed}` : ""}`,
                  r.suggestion.evidence.map((e) => `“${e}”`).join(", "),
                ],
                extraLines: r.description ? [[r.description]] : [],
                tags: [r.blocked ? "blocked" : "changeable", ...(r.suggestion.strong ? ["strong"] : [])],
              });
            }).map((item, i) => ({
              ...item,
              extra: (
                <div className="max-w-sm">
                  <ReclassifyListing
                    key={rows[i].id}
                    postId={rows[i].id}
                    currentType={rows[i].type}
                    suggestedType={rows[i].suggestion.type}
                    applications={rows[i].applications}
                    blockedReason={rows[i].blocked}
                  />
                </div>
              ),
            }))}
            views={[
              { id: "changeable", label: "Can be changed" },
              { id: "strong", label: "Strong" },
              { id: "blocked", label: "Blocked" },
            ]}
            noun={["listing", "listings"]}
            searchPlaceholder="Search title, author, words"
            emptyTitle="No live listing reads as the other kind."
            testId="type-check-list"
          />
        </Suspense>
      )}
    </div>
  );
}
