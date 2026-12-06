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
 * A REPEAT job (the customer already has a completed, paid-out job with the
 * same provider) pays a lower protection fee: 3% of the job, minimum KES 30,
 * maximum KES 500, and never more than the normal fee.
 *
 * Owner decision 2026-12-07, replacing 2026-12-05's "only Help24's M-Pesa
 * cost": protection still costs Help24 work (holding the money, disputes,
 * support), so every repeat job must still earn something. The biggest cut is
 * on big jobs, where going around Help24 is most tempting (KES 1,000 normally,
 * KES 500 on a repeat). The KES 30 floor keeps small jobs above M-Pesa cost.
 *
 * MIRRORED in mobile-app/lib/utils/payment_utils.dart (repeatJobFee). Change
 * both together; fee.spec.ts and payment_utils_test.dart pin one table.
 */
export const REPEAT_FEE_RATE_PERCENT = 3;
export const REPEAT_FEE_MIN_KES = 30;
export const REPEAT_FEE_MAX_KES = 500;

/**
 * What M-Pesa charges Help24 to take one job's payment in (STK Push) and send
 * it out to the provider (B2C), from the owner's tariff table (2026-11-10):
 * [job up to KES, combined cost in KES]. Not a price any more: fee.spec.ts
 * uses it to prove both fees clear M-Pesa's cost on every row.
 *
 * BEFORE MPESA_ENV=production: replace these rows with the Safaricom tariff on
 * Help24's own shortcode (Paybill and Till are charged differently), and
 * re-run fee.spec.ts.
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

/** The repeat-job fee: 3% of the job, min KES 30, max KES 500, never above the normal fee. */
export function calculateRepeatFee(amount: number): number {
  const standard = calculateFee(amount);
  // amount * 3 is an exact integer, so half-shilling cases round the same way
  // Dart's round() does on the app side.
  const percent = Math.round((Math.round(amount) * REPEAT_FEE_RATE_PERCENT) / 100);
  const repeat = Math.min(REPEAT_FEE_MAX_KES, Math.max(REPEAT_FEE_MIN_KES, percent));
  return Math.min(repeat, standard);
}

/**
 * The fee for a job, given whether it is a repeat with the same provider.
 * `basis` is 'repeat' only when the repeat rule actually lowers the fee (on a
 * small job both come to KES 30, and that is the normal fee).
 */
export function quoteFee(amount: number, opts: { repeat: boolean }): FeeQuote {
  const standard = calculateFee(amount);
  if (!opts.repeat) return { fee: standard, basis: 'standard' };
  const repeat = calculateRepeatFee(amount);
  return repeat < standard ? { fee: repeat, basis: 'repeat' } : { fee: standard, basis: 'standard' };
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
