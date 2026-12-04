import Link from "next/link";
import { notFound } from "next/navigation";
import { createServiceClient } from "@/lib/supabase-server";
import { PostStatusBadge } from "@/components/PostStatusBadge";
import { CandidateRow, PersonCard, PhoneLink, StandingBadges, TIER_LABELS, accountHref } from "@/components/marketplace/People";
import NotifyProviders, { type NotifyCandidate } from "@/components/marketplace/NotifyProviders";
import ReclassifyListing from "@/components/marketplace/ReclassifyListing";
import { LISTING_TYPE_WORDS, changeLabel, isListingType, reclassifyBlockedReason } from "@/lib/listing-type";
import { CANNOT_TAKE_WORK, loadMatchingData, loadPeople, type Person } from "@/lib/marketplace-people";
import { candidatesFor, countByTier, type Candidate } from "@/lib/provider-matching";
import { requestBudgetLabel, schemasByName, smartAnswerLines, type Json } from "@/lib/post-display";
import { age, fmtDate, fmtKES, humanise } from "@/lib/moderation-labels";

export const dynamic = "force-dynamic";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

type PostRow = {
  id: string;
  title: string;
  description: string | null;
  category: string | null;
  location: string | null;
  latitude: number | null;
  longitude: number | null;
  urgency: string | null;
  is_urgent: boolean | null;
  price: number | null;
  type: string;
  status: string;
  archived_at: string | null;
  archived_by: string | null;
  author_user_id: string | null;
  author_name: string | null;
  selected_provider_id: string | null;
  created_at: string;
  attributes: Json | null;
};

type TypeChangeRow = {
  from_type: string;
  to_type: string;
  changed_by_kind: "owner" | "admin" | "system";
  admin_email: string | null;
  reason: string | null;
  created_at: string;
};

type ApplicationRow = {
  id: string;
  applicant_user_id: string | null;
  applicant_name: string | null;
  message: string | null;
  proposed_price: number | null;
  created_at: string;
};

type JobState = {
  payment: { status: string; total_paid: number | null; amount: number | null; failure_reason: string | null; created_at: string; escrow: { status: string } | Array<{ status: string }> | null } | null;
  completion: { status: string; created_at: string; reviewed_at: string | null } | null;
  dispute: { id: string; status: string; created_at: string } | null;
};

type PageProps = { params: Promise<{ id: string }> };

/**
 * One listing, for an admin who has to phone someone: the people on it with
 * their numbers and, while a request is unanswered, who on Help24 could take
 * it — or plainly that nobody offers that work yet.
 */
export default async function MarketplaceRequestPage({ params }: PageProps) {
  const { id } = await params;
  if (!UUID.test(id)) notFound();

  const db = createServiceClient();
  const [postRes, appsRes, schemaRes, changesRes] = await Promise.all([
    db
      .from("posts")
      .select("id, title, description, category, location, latitude, longitude, urgency, is_urgent, price, type, status, archived_at, archived_by, author_user_id, author_name, selected_provider_id, created_at, attributes")
      .eq("id", id)
      .maybeSingle(),
    db
      .from("applications")
      .select("id, applicant_user_id, applicant_name, message, proposed_price, created_at")
      .eq("post_id", id)
      .order("created_at", { ascending: false })
      .limit(200),
    db.from("categories").select("name, question_schema"),
    // Every change of kind, by the author in the app or by an admin here
    // (migration 145).
    db
      .from("post_type_changes")
      .select("from_type, to_type, changed_by_kind, admin_email, reason, created_at")
      .eq("post_id", id)
      .order("created_at", { ascending: false })
      .limit(10),
  ]);
  if (postRes.error) throw new Error(`Could not load the listing: ${postRes.error.message}`);
  const post = postRes.data as PostRow | null;
  if (!post) notFound();
  // A failed read is said out loud, never shown as "nobody has applied".
  const appsError = appsRes.error?.message ?? null;
  const applications = (appsRes.data ?? []) as ApplicationRow[];
  const changesError = changesRes.error?.message ?? null;
  const typeChanges = (changesRes.data ?? []) as TypeChangeRow[];
  const answers = smartAnswerLines(
    schemasByName(schemaRes.data ?? []).get(post.category?.toLowerCase() ?? "") ?? null,
    post.type,
    post.attributes,
  );

  const assigned = !!post.selected_provider_id;
  // Only an open, unanswered-by-choice request needs someone found for it.
  const needsProvider = post.type === "request" && !assigned && post.status === "open" && !post.archived_at;

  let candidates: Candidate[] = [];
  let hiddenUnavailable = 0;
  let matchError: string | null = null;
  if (needsProvider) {
    try {
      const data = await loadMatchingData();
      const all = candidatesFor(post, data.seeds, data.registry);
      candidates = all.filter((c) => !CANNOT_TAKE_WORK.has(data.status.get(c.userId) ?? "active"));
      hiddenUnavailable = all.length - candidates.length;
    } catch (e) {
      matchError = e instanceof Error ? e.message : String(e);
    }
  }

  let job: JobState | null = null;
  let jobError: string | null = null;
  if (assigned) {
    try {
      job = await loadJobState(post.id);
    } catch (e) {
      jobError = e instanceof Error ? e.message : String(e);
    }
  }

  let people = new Map<string, Person>();
  let peopleError: string | null = null;
  try {
    people = await loadPeople([
      post.author_user_id,
      post.selected_provider_id,
      ...applications.map((a) => a.applicant_user_id),
      ...candidates.map((c) => c.userId),
    ]);
  } catch (e) {
    peopleError = e instanceof Error ? e.message : String(e);
  }

  const applied = new Set(applications.map((a) => a.applicant_user_id).filter(Boolean));

  // Request rescue: who has already been told about THIS request, and who has
  // a phone registered for push. Shown to the admin; the backend re-checks both.
  const shortlist = candidates.slice(0, 25);
  let notifyList: NotifyCandidate[] = [];
  let alreadyNotified = 0;
  if (needsProvider && shortlist.length) {
    const ids = shortlist.map((c) => c.userId);
    const [told, devices, legacy] = await Promise.all([
      db.from("notifications").select("user_id").eq("type", "request_match").or(`data->>listing_id.eq.${post.id},data->>post_id.eq.${post.id}`),
      db.from("fcm_tokens").select("user_id").in("user_id", ids),
      db.from("users").select("id, fcm_tokens").in("id", ids),
    ]);
    const toldIds = new Set((told.data ?? []).map((n) => n.user_id as string));
    alreadyNotified = toldIds.size;
    const reachable = new Set([
      ...(devices.data ?? []).map((d) => d.user_id as string),
      ...(legacy.data ?? []).filter((u) => Array.isArray(u.fcm_tokens) && u.fcm_tokens.length > 0).map((u) => u.id as string),
    ]);
    notifyList = shortlist.map((c) => {
      const person = people.get(c.userId);
      const note = applied.has(c.userId) ? "Already applied" : toldIds.has(c.userId) ? "Already told about this request" : undefined;
      return {
        userId: c.userId,
        name: person?.name ?? "Unnamed provider",
        tierLabel: TIER_LABELS[c.tier],
        eligible: !note && !told.error,
        note: told.error ? "Could not check who was already told" : note,
        // Pushes are counted from the device tables; a failed read only hides the hint.
        reachable: reachable.has(c.userId),
      };
    });
  }
  const urgent = post.urgency === "urgent" || post.is_urgent === true;
  const authorLabel = post.type === "request" ? "Client" : post.type === "offer" ? "Provider (their offer)" : "Posted by";

  return (
    <div className="space-y-5">
      <Link
        href={assigned ? "/dashboard/marketplace/active-jobs" : "/dashboard/marketplace/requests?status=open"}
        className="text-[12.5px] font-semibold text-gray-500 hover:text-gray-800"
      >
        ← {assigned ? "Active jobs" : "Requests"}
      </Link>

      {peopleError && (
        <p className="card p-3 text-[12.5px] text-critical-700 bg-critical-100">
          Contact details could not be loaded ({peopleError}). Numbers missing below are missing because of that — reload to try again.
        </p>
      )}

      <section className="card p-4 sm:p-5 space-y-3">
        <div className="flex flex-wrap items-center gap-1.5">
          {post.type !== "request" && <span className="badge bg-gray-100 text-gray-600">{humanise(post.type)}</span>}
          {urgent && <span className="badge bg-critical-100 text-critical-700">Urgent</span>}
          <PostStatusBadge status={post.status} archivedAt={post.archived_at} />
        </div>
        <h2 className="text-[17px] font-semibold text-gray-900">{post.title}</h2>
        <p className="text-[12.5px] text-gray-500">
          {[post.category, post.location].filter(Boolean).join(" · ") || "No category or location"}
          {" · "}posted {fmtDate(post.created_at)} ({age(post.created_at)} ago)
          {post.type === "request" && post.price != null ? ` · Budget ${requestBudgetLabel(post.price)}` : ""}
        </p>
        {post.description && <p className="text-[13px] text-gray-700 whitespace-pre-line line-clamp-6">{post.description}</p>}
        {answers.length > 0 && <p className="text-[12px] text-indigo-500">{answers.join(" · ")}</p>}
      </section>

      <div className="grid grid-cols-1 gap-5 items-start lg:grid-cols-[minmax(0,1fr)_320px]">
        <div className="space-y-5 min-w-0">
          {needsProvider && (
            <section className="card p-4 sm:p-5">
              <h3 className="text-[14px] font-semibold text-gray-900">Who could take this</h3>
              {matchError ? (
                <p className="mt-2 text-[13px] text-critical-700">
                  Couldn&apos;t check who could take this ({matchError}). That says nothing about whether anyone can — reload to try again.
                </p>
              ) : candidates.length === 0 ? (
                <SupplyGap category={post.category} location={post.location} />
              ) : (
                <>
                  <p className="mt-1 text-[12.5px] text-gray-500">{summary(candidates)} Call them, or tell them in the app below.</p>
                  <ul className="mt-2 divide-y divide-gray-100">
                    {candidates.slice(0, 25).map((c) => (
                      <CandidateRow key={c.userId} candidate={c} person={people.get(c.userId)} applied={applied.has(c.userId)} />
                    ))}
                  </ul>
                  {candidates.length > 25 && <p className="mt-2 text-[11.5px] text-gray-400">Showing the best 25 of {candidates.length}.</p>}
                  <NotifyProviders
                    postId={post.id}
                    title={post.title}
                    location={post.location}
                    candidates={notifyList}
                    alreadyNotified={alreadyNotified}
                  />
                </>
              )}
              {!matchError && (
                <p className="mt-3 text-[11.5px] text-gray-400">
                  Matched on trade and category through the registry the app&apos;s feed uses; distances only where both have map
                  coordinates.
                  {hiddenUnavailable > 0 &&
                    ` ${hiddenUnavailable} suspended or banned account${hiddenUnavailable === 1 ? " is" : "s are"} left out.`}
                </p>
              )}
            </section>
          )}

          {job && <JobStateCard job={job} />}
          {jobError && (
            <section className="card p-4 sm:p-5">
              <h3 className="text-[14px] font-semibold text-gray-900 mb-2">Where the job stands</h3>
              <p className="text-[13px] text-critical-700">{jobError}. Reload to try again.</p>
            </section>
          )}

          <section className="card p-4 sm:p-5">
            <h3 className="text-[14px] font-semibold text-gray-900 mb-2">
              Applications{applications.length ? ` (${applications.length})` : ""}
            </h3>
            {appsError ? (
              <p className="text-[13px] text-critical-700">Couldn&apos;t load the applications ({appsError}). Reload to try again.</p>
            ) : applications.length === 0 ? (
              <p className="text-[13px] text-gray-400">Nobody has applied yet.</p>
            ) : (
              <ul className="divide-y divide-gray-100">
                {applications.map((a) => (
                  <ApplicationRowView
                    key={a.id}
                    a={a}
                    person={a.applicant_user_id ? people.get(a.applicant_user_id) : undefined}
                    chosen={!!a.applicant_user_id && a.applicant_user_id === post.selected_provider_id}
                  />
                ))}
              </ul>
            )}
          </section>
        </div>

        <aside className="space-y-5 min-w-0">
          <PersonCard
            label={authorLabel}
            userId={post.author_user_id}
            person={post.author_user_id ? people.get(post.author_user_id) : undefined}
            showRecord={post.type === "offer"}
          />
          {assigned && (
            <PersonCard
              label="Provider"
              userId={post.selected_provider_id}
              person={people.get(post.selected_provider_id!)}
              showRecord
            />
          )}
          <ListingTypeCard
            post={post}
            applications={applications.length}
            changes={typeChanges}
            changesError={changesError}
          />
        </aside>
      </div>
    </div>
  );
}

/**
 * What kind of listing this is, a way to fix it when it was posted as the
 * wrong kind ("Edger here anyone in need of plumber" as a Request), and every
 * change so far.
 */
function ListingTypeCard({
  post,
  applications,
  changes,
  changesError,
}: {
  post: PostRow;
  applications: number;
  changes: TypeChangeRow[];
  changesError: string | null;
}) {
  const words = isListingType(post.type) ? LISTING_TYPE_WORDS[post.type] : null;
  const by = (c: TypeChangeRow) =>
    c.changed_by_kind === "owner" ? "the author, in the app" : c.changed_by_kind === "admin" ? (c.admin_email ?? "an admin") : "Help24";
  return (
    <section className="card p-4 sm:p-5 space-y-3">
      <div>
        <h3 className="text-[14px] font-semibold text-gray-900">Listing type</h3>
        <p className="mt-1 text-[13px] text-gray-800">
          {words ? `${words.name}, shown in the app as ${words.feed}.` : humanise(post.type)}
        </p>
        {words && <p className="text-[12px] text-gray-500">{words.means}</p>}
      </div>
      <ReclassifyListing
        postId={post.id}
        currentType={post.type}
        applications={applications}
        blockedReason={reclassifyBlockedReason(post)}
      />
      {changesError ? (
        <p className="text-[12px] text-critical-700">Couldn&apos;t load earlier changes ({changesError}).</p>
      ) : (
        changes.length > 0 && (
          <ul className="space-y-2" data-testid="type-changes">
            {changes.map((c) => (
              <li key={`${c.created_at}-${c.to_type}`} className="text-[12px] text-gray-600">
                <span className="font-medium text-gray-800">{changeLabel(c.from_type, c.to_type)}</span>
                {` by ${by(c)}, ${fmtDate(c.created_at)}`}
                {c.reason && <span className="block text-gray-500">{c.reason}</span>}
              </li>
            ))}
          </ul>
        )
      )}
    </section>
  );
}

async function loadJobState(postId: string): Promise<JobState> {
  const db = createServiceClient();
  const [tx, completion, dispute] = await Promise.all([
    db
      .from("transactions")
      .select("status, total_paid, amount, failure_reason, created_at, escrow(status)")
      .eq("post_id", postId)
      .order("created_at", { ascending: false })
      .limit(1),
    db.from("job_completions").select("status, created_at, reviewed_at").eq("post_id", postId).order("created_at", { ascending: false }).limit(1),
    db.from("disputes").select("id, status, created_at").eq("post_id", postId).order("created_at", { ascending: false }).limit(1),
  ]);
  for (const r of [tx, completion, dispute]) if (r.error) throw new Error(`Couldn't load where the job stands (${r.error.message})`);
  return {
    payment: (tx.data?.[0] as JobState["payment"]) ?? null,
    completion: (completion.data?.[0] as JobState["completion"]) ?? null,
    dispute: (dispute.data?.[0] as JobState["dispute"]) ?? null,
  };
}

function summary(candidates: Candidate[]): string {
  const n = countByTier(candidates);
  const parts = [
    n.same ? `${n.same} doing this work` : null,
    n.related ? `${n.related} in a related trade` : null,
    n.mentions ? `${n.mentions} whose trade is only mentioned` : null,
  ].filter(Boolean);
  return `${candidates.length} ${candidates.length === 1 ? "person" : "people"}: ${parts.join(", ")}.`;
}

function SupplyGap({ category, location }: { category: string | null; location: string | null }) {
  const cat = category?.trim();
  if (!cat || cat.toLowerCase() === "other") {
    return (
      <p className="mt-2 text-[13px] text-gray-700">
        Nobody&apos;s trade or open offer matches this request&apos;s words. It is filed under &ldquo;Other&rdquo;, so only its text can
        match.
      </p>
    );
  }
  return (
    <div className="mt-2 space-y-1">
      <p className="text-[13px] font-medium text-critical-700">Nobody on Help24 has a trade or an open offer that fits {cat}.</p>
      <p className="text-[12.5px] text-gray-600">
        This is a supply gap. The fix is recruiting a {cat} provider{location ? ` for ${location}` : ""}, which happens outside the
        dashboard. Meanwhile you can call the client and say so.
      </p>
    </div>
  );
}

function JobStateCard({ job }: { job: JobState }) {
  const escrow = Array.isArray(job.payment?.escrow) ? job.payment?.escrow[0] : job.payment?.escrow;
  return (
    <section className="card p-4 sm:p-5">
      <h3 className="text-[14px] font-semibold text-gray-900 mb-2">Where the job stands</h3>
      <dl className="grid grid-cols-[110px_minmax(0,1fr)] gap-x-3 gap-y-2 text-[13px]">
        <dt className="text-gray-400">Payment</dt>
        <dd className="text-gray-800">
          {job.payment ? (
            <>
              {humanise(job.payment.status)} · {fmtKES(job.payment.total_paid ?? job.payment.amount)} · {fmtDate(job.payment.created_at)}
              {escrow?.status && <span className="text-gray-500"> · escrow {humanise(escrow.status).toLowerCase()}</span>}
              {job.payment.failure_reason && (
                <span className="block text-[12px] text-caution-700">M-Pesa said: {job.payment.failure_reason}</span>
              )}
            </>
          ) : (
            "No payment yet"
          )}
        </dd>
        <dt className="text-gray-400">Work</dt>
        <dd className="text-gray-800">
          {!job.completion
            ? "The provider has not marked it done"
            : job.completion.status === "pending_approval"
              ? `Marked done ${age(job.completion.created_at)} ago — waiting for the client to approve`
              : job.completion.status === "approved"
                ? `Approved by the client ${fmtDate(job.completion.reviewed_at)}`
                : `${humanise(job.completion.status)} · ${fmtDate(job.completion.created_at)}`}
        </dd>
        {job.dispute && (
          <>
            <dt className="text-gray-400">Dispute</dt>
            <dd>
              <Link href={`/dashboard/disputes/${job.dispute.id}`} className="text-info-700 font-medium hover:underline">
                {humanise(job.dispute.status)} — open the case →
              </Link>
            </dd>
          </>
        )}
      </dl>
    </section>
  );
}

function ApplicationRowView({ a, person, chosen }: { a: ApplicationRow; person: Person | undefined; chosen: boolean }) {
  const name = person?.name || person?.email || a.applicant_name || "Unnamed applicant";
  return (
    <li className="py-3 flex flex-wrap items-start justify-between gap-x-4 gap-y-1.5">
      <div className="min-w-0 space-y-1">
        <div className="flex flex-wrap items-center gap-1.5">
          {a.applicant_user_id ? (
            <Link href={accountHref(a.applicant_user_id)} className="text-[13.5px] font-semibold text-gray-900 hover:underline">
              {name}
            </Link>
          ) : (
            <span className="text-[13.5px] font-semibold text-gray-900">{name}</span>
          )}
          {chosen && <span className="badge bg-positive-100 text-positive-700">Chosen</span>}
          {person && <StandingBadges person={person} />}
        </div>
        <p className="text-[12px] text-gray-500">
          Applied {fmtDate(a.created_at)}
          {a.proposed_price != null && a.proposed_price > 0 ? ` · proposed ${fmtKES(a.proposed_price)}` : ""}
        </p>
        {a.message && <p className="text-[12.5px] text-gray-600 whitespace-pre-line line-clamp-3">{a.message}</p>}
      </div>
      <PhoneLink phone={person?.phone} compact />
    </li>
  );
}
