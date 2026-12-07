import { Suspense } from "react";
import { createServiceClient } from "@/lib/supabase-server";
import RecordList from "@/components/RecordList";
import { postItem } from "@/lib/post-items";
import { jobSalaryLabel, schemasByName, smartAnswerLines, type Json } from "@/lib/post-display";

// Rendered per request. `revalidate = 60` read as "at most a minute old", but
// Next rebuilds such a page only when someone asks, and answers that request
// with the old render — on 2026-10-29 the Jobs page left out a job posted 30
// minutes earlier. The dashboard is quiet and each query is one round trip:
// fresh beats fast here (lib/route-freshness.test.mjs).
export const dynamic = "force-dynamic";

// Hiring posts (type='job') — recruitment listings from the Smart Posting
// job journey. Previously these had NO admin surface at all.

type HiringRow = {
  id: string;
  title: string;
  category: string;
  location: string;
  price: number;
  pricing_type: string;
  employment_type: string | null;
  status: string;
  archived_at: string | null;
  author_user_id: string | null;
  created_at: string;
  attributes: Json | null;
  users: { name: string | null; email: string | null; phone_number: string | null; avatar_url: string | null; profile_image: string | null } | null;
};

const EMPLOYMENT_LABELS: Record<string, string> = {
  full_time: "Full-time",
  part_time: "Part-time",
  contract: "Contract",
  temporary: "Temporary",
};


async function getHiringPosts() {
  const db = createServiceClient();
  const { data } = await db
    .from("posts")
    .select("id, title, category, location, price, pricing_type, employment_type, status, archived_at, author_user_id, created_at, attributes, users(name, email, phone_number, avatar_url, profile_image)")
    .eq("type", "job")
    .order("created_at", { ascending: false })
    .limit(200);
  return (data ?? []) as unknown as HiringRow[];
}

async function getSchemas() {
  const db = createServiceClient();
  const { data } = await db.from("categories").select("name, question_schema");
  return schemasByName(data ?? []);
}

export default async function MarketplaceJobsPage() {
  const [rows, schemas] = await Promise.all([getHiringPosts(), getSchemas()]);

  return (
    <div className="space-y-4">
      <Suspense>
        <RecordList
          items={rows.map((r) =>
            postItem(r, {
              author: r.users,
              authorLabel: "employer",
              money: jobSalaryLabel(r.price, r.pricing_type),
              details: smartAnswerLines(schemas.get(r.category?.toLowerCase() ?? "") ?? null, "job", r.attributes),
              marks: r.employment_type ? [{ label: EMPLOYMENT_LABELS[r.employment_type] ?? r.employment_type, tone: "info" }] : [],
              tags: [r.archived_at ? "archived" : r.status ?? "open"],
            }),
          )}
          views={[
            { id: "open", label: "Open" },
            { id: "assigned", label: "Filled" },
            { id: "archived", label: "Archived" },
          ]}
          noun={["hiring post", "hiring posts"]}
          searchPlaceholder="Search role, employer, area"
          emptyTitle="No hiring posts yet."
          testId="jobs-list"
        />
      </Suspense>
    </div>
  );
}
