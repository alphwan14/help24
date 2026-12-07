import { Suspense } from "react";
import { createServiceClient } from "@/lib/supabase-server";
import RecordList from "@/components/RecordList";
import { postItem } from "@/lib/post-items";
import { offerRateLabel, schemasByName, smartAnswerLines, type Json } from "@/lib/post-display";

// Who is offering what, and their numbers — prerendered at build time, this
// showed the offers as of the last deploy.
export const dynamic = "force-dynamic";

type OfferRow = {
  id: string;
  title: string;
  category: string;
  location: string;
  price: number;
  pricing_type: string;
  archived_at: string | null;
  author_user_id: string | null;
  created_at: string;
  attributes: Json | null;
  users: { name: string | null; email: string | null; phone_number: string | null; avatar_url: string | null; profile_image: string | null } | null;
};


async function getOffers() {
  const db = createServiceClient();
  const { data } = await db
    .from("posts")
    .select("id, title, category, location, price, pricing_type, archived_at, author_user_id, created_at, attributes, users(name, email, phone_number, avatar_url, profile_image)")
    .eq("type", "offer")
    .order("created_at", { ascending: false })
    .limit(200);
  return (data ?? []) as unknown as OfferRow[];
}

async function getSchemas() {
  const db = createServiceClient();
  const { data } = await db.from("categories").select("name, question_schema");
  return schemasByName(data ?? []);
}

export default async function MarketplaceOffersPage() {
  const [rows, schemas] = await Promise.all([getOffers(), getSchemas()]);

  return (
    <div className="space-y-4">
      <Suspense>
        <RecordList
          items={rows.map((r) =>
            postItem(r, {
              author: r.users,
              authorLabel: "provider",
              money: offerRateLabel(r.price, r.pricing_type),
              details: smartAnswerLines(schemas.get(r.category?.toLowerCase() ?? "") ?? null, "offer", r.attributes),
              // An offer is live until it is archived; the provider is paid on their M-Pesa number.
              status: r.archived_at ? undefined : null,
              marks: r.users?.phone_number ? [] : [{ label: "No M-Pesa number", tone: "critical" }],
              tags: [r.archived_at ? "archived" : "live", ...(r.users?.phone_number ? [] : ["nophone"])],
            }),
          )}
          views={[
            { id: "live", label: "Live" },
            { id: "nophone", label: "No M-Pesa number" },
            { id: "archived", label: "Archived" },
          ]}
          noun={["offer", "offers"]}
          searchPlaceholder="Search title, provider, phone, area"
          emptyTitle="No offers yet."
          testId="offers-list"
        />
      </Suspense>
    </div>
  );
}
