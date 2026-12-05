// Help24's payment protection fee: 5% of the job, minimum KES 30, maximum
// KES 1,000, paid by the customer on top of the job. The provider keeps 100%.
//
// MIRRORS backend/src/mpesa/fee.ts, which charges it. This file only shows
// it, before the customer pays, so the two must agree to the shilling or the
// M-Pesa prompt contradicts the screen. test/payment_utils_test.dart and
// backend/src/mpesa/fee.spec.ts pin the same golden table.
const int feeRatePercent = 5;
const int feeMinKes = 30;
const int feeMaxKes = 1000;

/// The rule in one line, for the fee's explanation on the payment screen.
const String feeRuleText =
    '$feeRatePercent% of the service cost, minimum KES $feeMinKes, '
    'never more than KES 1,000. Your money is held until you approve the work.';

/// Returns the payment protection fee in KES for the given [amount] (also in
/// KES). Matches backend calculateFee() in fee.ts.
double calculatePlatformFee(double amount) {
  if (amount <= 0) return 0;
  final amountInt = amount.round();
  // amountInt * 5 is exact, so the half-shilling case (KES 1,010 -> 50.5)
  // rounds up, the same as Math.round on the backend.
  final percent = (amountInt * feeRatePercent / 100).round();
  final floored = percent < feeMinKes ? feeMinKes : percent;
  return (floored > feeMaxKes ? feeMaxKes : floored).toDouble();
}

/// Returns the total the buyer pays (amount + payment protection fee).
double calculateTotal(double amount) => amount + calculatePlatformFee(amount);

/// What M-Pesa charges Help24 to take a job's payment in and send it out,
/// from the owner's tariff table: [job up to KES, cost in KES]. A REPEAT job
/// (one more with a provider the customer already finished a paid job with)
/// pays exactly this as its protection fee.
///
/// MIRRORS MPESA_COST_TABLE in backend/src/mpesa/fee.ts, which charges it.
/// The payment screen shows the server's quote, never this; it is only for
/// the Hire again form's preview. test/payment_utils_test.dart and
/// backend/src/mpesa/fee.spec.ts pin the same repeat table.
const List<(int, int)> mpesaCostTable = [
  (1000, 23),
  (2500, 41),
  (5000, 62),
  (10000, 104),
  (20000, 158),
  (50000, 255),
];

/// Help24's M-Pesa cost for a job of [amount], or null above the table.
int? mpesaCostKes(double amount) {
  final job = amount.round();
  for (final (upTo, cost) in mpesaCostTable) {
    if (job <= upTo) return cost;
  }
  return null;
}

/// The protection fee on a repeat job: Help24's M-Pesa cost, never more than
/// the normal fee; the normal fee above the tariff table. Matches backend
/// quoteFee(amount, { repeat: true }).
double repeatJobFee(double amount) {
  final standard = calculatePlatformFee(amount);
  final cost = mpesaCostKes(amount);
  if (cost == null || cost >= standard) return standard;
  return cost.toDouble();
}

/// The repeat-job fee, explained where it is shown.
const String repeatFeeRuleText =
    'You have worked with this provider through Help24 before, so this job '
    'costs only what M-Pesa charges Help24 to take and send the payment. '
    'Your money is still held until you approve the work.';
