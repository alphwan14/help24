import { createServiceClient } from "@/lib/supabase-server";
import { ErrorState } from "@/components/moderation/States";
import { attachBuyers, attachPosts, type TxBuyer } from "@/lib/transaction-posts";
import { fmtKes } from "@/lib/post-display";
import { Suspense } from "react";
import RecordList from "@/components/RecordList";
import { paymentItem, paymentViews } from "@/lib/payment-items";

// Live money and job state. This page was prerendered at build time, so it
// showed the database as of the last deploy — and the alerts link here.
export const dynamic = "force-dynamic";

type TxRow = {
  id: string;
  post_id: string;
  buyer_user_id: string | null;
  amount: number;
  fee: number;
  total_paid: number;
  status: string;
  mpesa_receipt: string | null;
  failure_reason: string | null;
  created_at: string;
  posts: { title: string | null; archived_at: string | null } | null;
  buyer: TxBuyer;
  // One receipt per transaction (UNIQUE on transaction_id), so this embed is
  // an array of at most one. Absent until a participant first opens it.
  payment_receipts: { receipt_number: string }[] | null;
};

async function getTransactions() {
  const db = createServiceClient();
  const { data, error } = await db
    .from("transactions")
    .select(
      "id, post_id, buyer_user_id, amount, fee, total_paid, status, mpesa_receipt, failure_reason, created_at, payment_receipts(receipt_number)",
    )
    .order("created_at", { ascending: false })
    .limit(200);
  // A failed read is reported, never rendered as an empty table.
  if (error) return { rows: [] as TxRow[], error: error.message };
  const withPosts = await attachPosts(db, (data ?? []) as unknown as Array<{ post_id: string; buyer_user_id: string | null }>);
  const rows = await attachBuyers(db, withPosts);
  return { rows: rows as unknown as TxRow[], error: null as string | null };
}

export default async function PaymentsPage() {
  const { rows, error: loadError } = await getTransactions();

  const totalVolume = rows
    .filter((r) => ["paid", "payout_pending", "released"].includes(r.status))
    .reduce((s, r) => s + (r.total_paid ?? 0), 0);

  return (
    <div className="space-y-5">
      <p className="text-sm text-gray-500">
        {rows.length} transactions · Total volume:{" "}
        <span className="font-semibold text-gray-700">{fmtKes(totalVolume)}</span>
      </p>
      {loadError ? (
        <ErrorState message={`Transactions could not be loaded: ${loadError}`} />
      ) : (
        <Suspense>
          <RecordList
            items={rows.map((r) => paymentItem(r, { showFee: true }))}
            views={paymentViews(["pending", "paid", "payout_pending", "released", "failed"])}
            noun={["transaction", "transactions"]}
            searchPlaceholder="Search request, buyer, code, receipt, ID"
            emptyTitle="No transactions yet."
            testId="payments-list"
          />
        </Suspense>
      )}
    </div>
  );
}
