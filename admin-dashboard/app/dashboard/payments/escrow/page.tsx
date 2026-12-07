import { createServiceClient } from "@/lib/supabase-server";
import { ErrorState } from "@/components/moderation/States";
import { attachBuyers, attachPosts, type TxBuyer } from "@/lib/transaction-posts";
import { paymentStatusWords } from "@/lib/payment-status";
import { fmtKes } from "@/lib/post-display";
import { getCurrentAdmin } from "@/lib/api";
import ReconcileButton from "./ReconcileButton";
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
  total_paid: number;
  status: string;
  mpesa_receipt: string | null;
  /** Set on a 'paid' transaction when a B2C payout was attempted and failed. */
  failure_reason: string | null;
  created_at: string;
  updated_at: string;
  posts: { title: string | null; archived_at: string | null } | null;
  buyer: TxBuyer;
};

// Transaction statuses that represent funds currently held in escrow.
// 'paid' = STK confirmed, locked; 'payout_pending' = B2C in-flight; 'disputed' = frozen.
const ESCROW_STATUSES = ["paid", "payout_pending", "disputed"];

async function getData() {
  const db = createServiceClient();
  const { data, error } = await db
    .from("transactions")
    .select("id, post_id, buyer_user_id, amount, total_paid, status, mpesa_receipt, failure_reason, created_at")
    .in("status", ["paid", "payout_pending", "disputed"])
    .order("created_at", { ascending: false })
    .limit(300);
  // A failed read is reported, never rendered as an empty table.
  if (error) return { rows: [] as TxRow[], error: error.message };
  const rows = await attachBuyers(db, await attachPosts(db, (data ?? []) as unknown as Array<{ post_id: string; buyer_user_id: string | null }>));
  return { rows: rows as unknown as TxRow[], error: null as string | null };
}

export default async function EscrowStatusPage() {
  const [{ rows, error: loadError }, admin] = await Promise.all([getData(), getCurrentAdmin()]);
  const canReconcile = admin?.role === "senior_admin" || admin?.role === "super_admin";
  const locked = rows.reduce((s, r) => s + (r.total_paid ?? 0), 0);

  const byStatus = ESCROW_STATUSES.map((s) => ({
    status: s,
    count: rows.filter((r) => r.status === s).length,
    total: rows.filter((r) => r.status === s).reduce((sum, r) => sum + (r.total_paid ?? 0), 0),
  }));

  return (
    <div className="space-y-6">
      <div className="grid grid-cols-1 gap-4 sm:grid-cols-3">
        {byStatus.map((b) => (
          <div key={b.status} className="card p-4">
            <p className="mb-1 text-xs text-gray-400">{paymentStatusWords(b.status)}</p>
            <p className="text-xl font-bold text-gray-900 tabular-nums">{b.count}</p>
            <p className="text-sm font-medium text-amber-600 tabular-nums">{fmtKes(b.total)}</p>
          </div>
        ))}
      </div>

      <p className="text-sm text-gray-500">
        {rows.length} transactions · {fmtKes(locked)} in escrow
      </p>

      {loadError ? (
        <ErrorState message={`Transactions could not be loaded: ${loadError}`} />
      ) : (
        <Suspense>
          <RecordList
            items={rows.map((r) => ({
              ...paymentItem(r),
              // Waiting on M-Pesa's answer about a payout: a senior admin can ask it.
              extra:
                r.status !== "payout_pending" ? null : canReconcile ? (
                  <ReconcileButton postId={r.post_id} />
                ) : (
                  <span className="text-[12px] text-gray-400">A senior admin can check with M-Pesa</span>
                ),
            }))}
            views={paymentViews(ESCROW_STATUSES)}
            noun={["transaction", "transactions"]}
            searchPlaceholder="Search request, buyer, code, ID"
            emptyTitle="Nothing is held in escrow."
            testId="payments-list"
          />
        </Suspense>
      )}
    </div>
  );
}
