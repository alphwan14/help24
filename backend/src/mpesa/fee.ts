/**
 * Help24's payment protection fee, paid by the customer on top of the job.
 *
 * Owner decision 2026-11-10: 5% of the job, minimum KES 30, maximum
 * KES 1,000. The provider keeps 100% of the agreed price; the fee pays for
 * M-Pesa in (STK Push) and out (B2C) and for holding the money until the job
 * is done. It replaces the flat tiers (20/45/95/195/295), which lost money on
 * mid-size jobs once both M-Pesa legs were counted.
 *
 * Why a floor and not a booking fee or a higher rate on small jobs: M-Pesa
 * costs are close to fixed per job (about KES 23 in and out at KES 1,000,
 * less below it), so 5% alone loses money under roughly KES 460. A floor
 * fixes exactly those jobs and nothing else (it only applies below KES 600),
 * the total never jumps at a price boundary, and the rule is one sentence.
 *
 * Why a cap: big jobs are where a customer and a fundi are most tempted to
 * settle in cash, and KES 2,500 on a KES 50,000 job is worth dodging while
 * KES 1,000 reads as cheap protection. M-Pesa costs about KES 255 there, so
 * the capped fee still clears about KES 745. The cap starts at KES 20,000.
 *
 * MIRRORED in mobile-app/lib/utils/payment_utils.dart, which shows the fee
 * before the customer pays. Change both together; fee.spec.ts and
 * mobile-app/test/payment_utils_test.dart pin the same golden table.
 */
export const FEE_RATE_PERCENT = 5;
export const FEE_MIN_KES = 30;
export const FEE_MAX_KES = 1_000;

/** The smallest job Help24 takes payment for; mpesa.service.ts refuses below it too. */
const MIN_JOB_KES = 100;

/**
 * What M-Pesa charges Help24 to take one job's payment in (STK Push) and send
 * it out to the provider (B2C), from the owner's tariff table (2026-11-10):
 * [job up to KES, combined cost in KES]. Each job is charged the cost of the
 * first row at or above it, so the figure is never below what M-Pesa takes.
 *
 * Owner decision 2026-12-05: a REPEAT job (the customer already has a
 * completed, paid-out job with the same provider) pays exactly this cost and
 * nothing more, and the app shows the number. Going around Help24 then saves
 * the customer almost nothing and costs them the protection.
 *
 * BEFORE MPESA_ENV=production: replace these rows with the Safaricom tariff on
 * Help24's own shortcode (Paybill and Till are charged differently). The
 * table stops at KES 50,000; above it the cost is not known, so a repeat job
 * pays the normal fee rather than a number nobody has checked.
 *
 * MIRRORED in mobile-app/lib/utils/payment_utils.dart (mpesaCostTable).
 */
export const MPESA_COST_TABLE: ReadonlyArray<readonly [number, number]> = [
  [1_000, 23],
  [2_500, 41],
  [5_000, 62],
  [10_000, 104],
  [20_000, 158],
  [50_000, 255],
];

/** Help24's M-Pesa cost for a job of [amount], or null above the table. */
export function mpesaCostKes(amount: number): number | null {
  const job = Math.round(amount);
  for (const [upTo, cost] of MPESA_COST_TABLE) {
    if (job <= upTo) return cost;
  }
  return null;
}

/** Why the fee is what it is: the normal 5% rule, or a repeat job at cost. */
export type FeeBasis = 'standard' | 'repeat';

export interface FeeQuote {
  fee: number;
  basis: FeeBasis;
}

/**
 * The fee for a job, given whether it is a repeat with the same provider.
 * A repeat job pays Help24's M-Pesa cost, never more than the normal fee.
 */
export function quoteFee(amount: number, opts: { repeat: boolean }): FeeQuote {
  const standard = calculateFee(amount);
  if (!opts.repeat) return { fee: standard, basis: 'standard' };
  const cost = mpesaCostKes(amount);
  if (cost === null || cost >= standard) return { fee: standard, basis: 'standard' };
  return { fee: cost, basis: 'repeat' };
}

export function calculateFee(amount: number): number {
  if (amount < MIN_JOB_KES) {
    throw new RangeError(`Amount must be at least ${MIN_JOB_KES} KES (received ${amount})`);
  }
  // amount * 5 is an exact integer, so the half-shilling case (KES 1,010 ->
  // 50.5) rounds up the same way Dart's round() does on the app side.
  const percent = Math.round((Math.round(amount) * FEE_RATE_PERCENT) / 100);
  return Math.min(FEE_MAX_KES, Math.max(FEE_MIN_KES, percent));
}

export function calculateTotal(amount: number): number {
  return amount + calculateFee(amount);
}
