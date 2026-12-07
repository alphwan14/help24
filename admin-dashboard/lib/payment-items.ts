import "server-only";
import type { RecordItem, RecordView, Tone } from "@/components/RecordList";
import { maskMediaUrl } from "@/lib/media-link";
import { PAYMENT_STATUS_WORDS, paymentHref, paymentStatusWords } from "@/lib/payment-status";
import { fmtKes } from "@/lib/post-display";
import type { TxBuyer } from "@/lib/transaction-posts";

/**
 * One payment as a row of the dashboard's list (components/RecordList.tsx),
 * for every Payments page: who paid (their photo), what for, the amount, the
 * state, and the three identifiers people quote to support, each labelled.
 * The Help24 receipt number is what a customer reads off their receipt
 * screen; the M-Pesa code is what Safaricom sent them. Unlabelled, an agent
 * searches for one in the other's system.
 */

export type PaymentRowData = {
  id: string;
  post_id: string;
  buyer_user_id: string | null;
  amount?: number | null;
  fee?: number | null;
  total_paid: number | null;
  status: string;
  mpesa_receipt?: string | null;
  failure_reason?: string | null;
  created_at: string;
  posts?: { title: string | null; archived_at?: string | null } | null;
  buyer?: TxBuyer;
  payment_receipts?: { receipt_number: string }[] | null;
};

export const PAYMENT_TONES: Record<string, Tone> = {
  pending: "caution",
  paid: "positive",
  payout_pending: "info",
  released: "neutral",
  failed: "critical",
  disputed: "critical",
  refunded: "positive",
  refund_requested: "caution",
  cancelled: "neutral",
};

/** Views for a list holding payments in several states. */
export function paymentViews(statuses: string[]): RecordView[] {
  return statuses.map((s) => ({ id: s, label: PAYMENT_STATUS_WORDS[s] ?? s.replace(/_/g, " ") }));
}

export function fmtDay(iso: string): string {
  return new Date(iso).toLocaleDateString("en-KE", { day: "numeric", month: "short", year: "numeric" });
}

export function paymentItem(r: PaymentRowData, opts: { showFee?: boolean } = {}): RecordItem {
  const receipt = r.payment_receipts?.[0]?.receipt_number ?? null;
  const buyerName = r.buyer?.name?.trim() || r.buyer?.email || null;
  // A paid transaction that carries a reason is a payout M-Pesa refused: the
  // money is back in escrow and the provider has not been paid.
  const payoutFailed = r.status === "paid" && !!r.failure_reason;
  return {
    id: r.id,
    href: paymentHref(r.id),
    person: { name: buyerName ?? "Unknown buyer", photo: maskMediaUrl(r.buyer?.photo ?? null) },
    title: r.posts?.title?.trim() || `Request ${r.post_id.slice(0, 8)}`,
    marks: r.posts?.archived_at ? [{ label: "Archived", tone: "neutral" }] : [],
    lines: [
      [buyerName ? `Paid by ${buyerName}` : r.buyer_user_id ? `Paid by ${r.buyer_user_id.slice(0, 12)}…` : "Buyer not recorded",
        r.mpesa_receipt && `M-Pesa ${r.mpesa_receipt}`,
        receipt && `Receipt ${receipt}`],
      [opts.showFee && r.fee ? `${fmtKes(r.amount ?? 0)} + ${fmtKes(r.fee)} fee` : null,
        payoutFailed ? `Payout failed: ${r.failure_reason}` : null],
    ],
    aside: fmtKes(r.total_paid ?? 0),
    asideSub: fmtDay(r.created_at),
    status: {
      label: paymentStatusWords(r.status, r.failure_reason ?? null),
      tone: payoutFailed ? "critical" : PAYMENT_TONES[r.status] ?? "neutral",
    },
    faded: !!r.posts?.archived_at,
    tags: [r.status],
    search: [r.post_id, r.buyer_user_id, r.buyer?.email, r.mpesa_receipt, receipt, String(r.total_paid ?? "")].filter(Boolean).join(" "),
    actions: [
      { label: "Open payment", href: paymentHref(r.id) },
      { label: "Open request", href: `/dashboard/marketplace/requests/${encodeURIComponent(r.post_id)}` },
      ...(r.buyer_user_id ? [{ label: "Open buyer", href: `/dashboard/users/${encodeURIComponent(r.buyer_user_id)}` }] : []),
      ...(r.mpesa_receipt ? [{ label: "Copy M-Pesa code", copy: r.mpesa_receipt, what: "M-Pesa code" }] : []),
      ...(receipt ? [{ label: "Copy receipt number", copy: receipt, what: "Receipt number" }] : []),
      { label: "Copy transaction ID", copy: r.id, what: "Transaction ID" },
    ],
  };
}
