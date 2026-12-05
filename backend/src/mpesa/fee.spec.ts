import { calculateFee, calculateTotal, FEE_MAX_KES, FEE_MIN_KES, MPESA_COST_TABLE, mpesaCostKes, quoteFee } from './fee';

/**
 * THE GOLDEN TABLE. mobile-app/test/payment_utils_test.dart holds the same
 * rows: the app shows the fee, this file charges it, and the two must agree
 * to the shilling or the M-Pesa prompt contradicts the screen before it.
 * [job, fee] in whole KES.
 */
const GOLDEN: Array<[number, number]> = [
  [100, 30], // floor
  [300, 30],
  [599, 30],
  [600, 30], // 5% meets the floor
  [610, 31], // 30.5 rounds up
  [1_000, 50],
  [1_010, 51], // 50.5 rounds up
  [1_234, 62], // 61.7
  [2_500, 125],
  [5_000, 250],
  [10_000, 500],
  [19_990, 1_000], // 999.5 rounds up to the cap
  [20_000, 1_000], // 5% meets the cap
  [50_000, 1_000], // capped
  [150_000, 1_000],
];

describe('calculateFee: 5% of the job, minimum KES 30, maximum KES 1,000', () => {
  it.each(GOLDEN)('KES %i pays a fee of KES %i', (job, fee) => {
    expect(calculateFee(job)).toBe(fee);
    expect(calculateTotal(job)).toBe(job + fee);
  });

  it('never charges less than the floor or more than the cap', () => {
    for (let job = 100; job <= 60_000; job += 7) {
      const fee = calculateFee(job);
      if (fee < FEE_MIN_KES || fee > FEE_MAX_KES) throw new Error(`KES ${job} -> fee ${fee}`);
    }
  });

  it('never makes a dearer job cheaper in total (no cliff at any price)', () => {
    let last = 0;
    let firstCliff: number | null = null;
    for (let job = 100; job <= 60_000 && firstCliff === null; job += 1) {
      const total = calculateTotal(job);
      if (total <= last) firstCliff = job;
      last = total;
    }
    expect(firstCliff).toBeNull();
  });

  it('covers the M-Pesa cost of every job in the owner tariff table (2026-11-10)', () => {
    // [job, combined in + out cost] from the tariff table; jobs below KES 1,000
    // are held to the KES 1,000 cost, which is the most they can cost.
    const costs: Array<[number, number]> = [
      [100, 23], [300, 23], [500, 23], [1_000, 23], [2_500, 41],
      [5_000, 62], [10_000, 104], [20_000, 158], [50_000, 255],
    ];
    for (const [job, cost] of costs) expect(calculateFee(job)).toBeGreaterThan(cost);
  });

  it('refuses a job below the minimum payment', () => {
    expect(() => calculateFee(99)).toThrow(RangeError);
  });
});

/**
 * REPEAT GOLDEN TABLE. mobile-app/test/payment_utils_test.dart holds the same
 * rows. [job, repeat fee]: Help24's M-Pesa cost from the owner tariff table,
 * charged at the first row at or above the job.
 */
const REPEAT_GOLDEN: Array<[number, number]> = [
  [100, 23],
  [1_000, 23],
  [1_001, 41],
  [2_500, 41],
  [2_501, 62],
  [5_000, 62],
  [10_000, 104],
  [20_000, 158],
  [50_000, 255],
];

describe('quoteFee: a repeat job pays only what M-Pesa costs Help24', () => {
  it.each(REPEAT_GOLDEN)('a repeat KES %i job pays KES %i', (job, fee) => {
    expect(mpesaCostKes(job)).toBe(fee);
    expect(quoteFee(job, { repeat: true })).toEqual({ fee, basis: 'repeat' });
  });

  it('a first job pays the normal 5% rule', () => {
    for (const [job, fee] of GOLDEN) expect(quoteFee(job, { repeat: false })).toEqual({ fee, basis: 'standard' });
  });

  it('a repeat never costs more than a first job', () => {
    for (let job = 100; job <= 60_000; job += 13) {
      expect(quoteFee(job, { repeat: true }).fee).toBeLessThanOrEqual(calculateFee(job));
    }
  });

  it('above the tariff table a repeat pays the normal fee, not an unchecked number', () => {
    expect(mpesaCostKes(50_001)).toBeNull();
    expect(quoteFee(80_000, { repeat: true })).toEqual({ fee: FEE_MAX_KES, basis: 'standard' });
  });

  it('never makes a dearer repeat job cheaper in total', () => {
    let last = 0;
    for (let job = 100; job <= 60_000; job += 1) {
      const total = job + quoteFee(job, { repeat: true }).fee;
      if (total <= last) throw new Error(`cliff at KES ${job}`);
      last = total;
    }
  });

  it('the table is the one the 5% rule was checked against', () => {
    // fee.spec.ts "covers the M-Pesa cost": same owner tariff points.
    expect(MPESA_COST_TABLE.map(([, c]) => c)).toEqual([23, 41, 62, 104, 158, 255]);
  });
});
