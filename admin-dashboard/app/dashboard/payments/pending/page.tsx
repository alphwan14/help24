import { createServiceClient } from "@/lib/supabase-server";
import { ErrorState } from "@/components/moderation/States";
import { attachBuyers, attachPosts, type TxBuyer } from "@/lib/transaction-posts";
import { fmtKes } from "@/lib/post-display";
import { Suspense } from "react";
import RecordList from "@/components/RecordList";
import { paymentItem } from "@/lib/payment-items";

// Live money and job state. This page was prerendered at build time, so it
// showed the database as of the last deploy — and the alerts link here.
export const dynamic = "force-dynamic";

type TxRow = {
  id: string;
  post_id: string;
  buyer_user_id: string | null;
  amount: number;
  total_paid: number;
  status: string;
  mpesa_receipt: string | null;
  created_at: string;
  posts: { title: string | null } | null;
  buyer: TxBuyer;
};

async function getPending() {
  const db = createServiceClient();
  const { data, error } = await db
    .from("transactions")
    .select("id, post_id, buyer_user_id, amount, total_paid, status, mpesa_receipt, created_at")
    .eq("status", "pending")
    .order("created_at", { ascending: false })
    .limit(200);
  // A failed read is reported, never rendered as an empty table.
  if (error) return { rows: [] as TxRow[], error: error.message };
  const rows = await attachBuyers(db, await attachPosts(db, (data ?? []) as unknown as Array<{ post_id: string; buyer_user_id: string | null }>));
  return { rows: rows as unknown as TxRow[], error: null as string | null };
}

export default async function PendingPaymentsPage() {
  const { rows, error: loadError } = await getPending();
  const total = rows.reduce((s, r) => s + (r.total_paid ?? 0), 0);

  return (
    <div className="space-y-5">
      <p className="text-sm text-gray-500">
        {rows.length} pending · {fmtKes(total)} at stake
      </p>
      {loadError ? (
        <ErrorState message={`Transactions could not be loaded: ${loadError}`} />
      ) : (
        <Suspense>
          <RecordList
            items={rows.map((r) => paymentItem(r))}
            noun={["transaction", "transactions"]}
            searchPlaceholder="Search request, buyer, code, ID"
            emptyTitle="No pending transactions."
            emptyHint="A payment waits here while the buyer confirms on M-Pesa."
            testId="payments-list"
          />
        </Suspense>
      )}
    </div>
  );
}
