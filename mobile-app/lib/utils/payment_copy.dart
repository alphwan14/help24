import 'format_utils.dart';

/// WHAT HELP24 PROMISES ABOUT MONEY, TOLD TO THE PERSON IT APPLIES TO.
///
/// THE BUG THIS EXISTS TO PREVENT
/// ------------------------------
/// The "Payment Protected" card on a request took no role at all. It rendered
/// for `post.type == request && post.price > 0`, which is every viewer, so a
/// provider looking at a job they might offer service on was shown the buyer's
/// script verbatim: "Pay through Help24 ... until YOU approve the completed
/// work. The provider is paid only after YOUR approval." Confirmed on the
/// physical S20+ — the same screen whose call to action reads "Offer Service"
/// told the person being paid that they were the one paying.
///
/// TRUTHFULNESS IS PART OF THE COPY, NOT A REVIEW STEP
/// ---------------------------------------------------
/// The provider's line deliberately does NOT say the money is "released
/// automatically when the job is completed". `JobsService.approve` refuses
/// anyone but the post author ("Only the post author can approve completion")
/// and there is no auto-approval timer anywhere in the backend — marking work
/// complete raises `job.completed`, and only the client's approval raises
/// `payment.payout_requested`. Promising a release on completion would promise
/// a payout the system does not make.
///
/// What IS automatic is the payout once the client approves: `approve()` emits
/// the event and `EventProcessorService` calls `releasePayout` on its own, with
/// no one to chase. That is the real reassurance, and it is the one given.
///
/// Kept out of the widget so the rule can be checked without building a screen
/// — see `test/payment_copy_test.dart`.
class PaymentCopy {
  PaymentCopy._();

  /// [isAuthor] is the client who posted the job and will pay for it.
  /// Everyone else reading a request is a potential provider.
  static String protectionTitle({required bool isAuthor}) =>
      isAuthor ? 'Pay securely through Help24' : 'You get paid securely';

  /// Whether the card belongs on a request in [status] at all. It promises
  /// what WILL happen to the money ("held safely until you approve", "you get
  /// paid securely"), which is true only before the job ends: on an open or
  /// assigned request. On a finished job it told the customer, beside "Hire
  /// <name> again", that their money was held until they approve work they
  /// had already approved (owner report from the S20+, 2026-12-07). A
  /// disputed or cancelled job has its own state elsewhere on the screen.
  static bool protectionApplies(String status) =>
      status == 'open' || status == 'assigned';

  static String protectionBody({required bool isAuthor}) => isAuthor
      ? 'Pay through Help24 with M-Pesa and your money is held safely until '
          'you approve the completed work. The provider is paid only after '
          'your approval.'
      : 'Payment through Help24 is secure: the client’s money is held safely '
          'before you start. Once they approve the completed job, your M-Pesa '
          'payout is released automatically. $reviewsLine';

  /// Why a provider should want the job paid through Help24 rather than in
  /// cash. TRUE IN CODE: ReviewsService refuses a review unless the job's
  /// payment went through Help24 (a paid, paying-out or released
  /// transaction), so a cash job can never be reviewed.
  static const String reviewsLine =
      'Only jobs paid through Help24 earn reviews and count on your profile.';
}

/// Paying for a job, told to the customer while it happens.
///
/// TRUE IN CODE:
///   - M-Pesa reports only the end of a payment (paid or failed). Nothing says
///     the prompt was opened or a PIN was typed, so no line claims it was;
///   - after about 20 seconds the wording changes because TIME has passed, and
///     it says so: it asks whether the prompt came, and offers no progress;
///   - the money is held until the customer approves the work, or sends the
///     materials money when they chose that.
class PayCopy {
  PayCopy._();

  static String button(double total) => 'Pay ${formatPriceDisplay(total)}';
  static String held(double total) => '${formatPriceDisplay(total)} held by Help24';

  static String readyTitle({required bool advance}) => advance
      ? 'Held by Help24 until you send or approve it'
      : 'Held by Help24 until you approve the work';
  static String readyDetail(String phone) => 'An M-Pesa prompt will be sent to $phone.';

  /// Hire again: nothing to pay until the provider says yes.
  static const String notYetTitle = "The provider hasn't accepted yet";
  static const String notYetDetail = "You can pay once they do. We'll let you know.";

  static const String contactingTitle = 'Contacting M-Pesa';
  static const String contactingDetail = 'Keep this page open.';

  static const String pinTitle = 'Enter your M-Pesa PIN';
  static String pinDetail(String phone) =>
      'The prompt is on its way to $phone. Type your PIN there, never in Help24.';

  static const String waitingTitle = 'Waiting for M-Pesa';
  static String waitingDetail(String phone) =>
      'If you entered your PIN, this page updates on its own. No prompt yet? '
      'Check that $phone is on and has network.';

  static String heldTitle({required bool advance}) => advance
      ? 'It moves only when you send or approve it'
      : 'Released only when you approve the work';
  static String heldDetail(String receipt) => 'M-Pesa receipt $receipt';

  static const String expiredTitle = "M-Pesa didn't answer in time";
  static const String expiredDetail =
      "If M-Pesa sent you a message saying you paid, don't pay again. Contact support.";
}

/// Releasing the payment when the work is done, told to the customer.
///
/// TRUE IN CODE:
///   - the provider gets the whole job price, so the amount named is the amount
///     sent (JobLifecycle.leftToRelease, less materials money already sent);
///   - approving only STARTS the M-Pesa payout (EventProcessorService sends it
///     moments later and retries), so the outcome says "on its way" and never
///     "received";
///   - there is no undo: a dispute raised once the payout has started cannot
///     freeze it, and after it has arrived is refused (DisputesService).
class ReleaseCopy {
  ReleaseCopy._();

  static const String approve = 'Approve and release';
  static const String notYet = 'Not yet';
  static const String noUndo = "Once it is sent, it can't be pulled back.";
  static const String releasing = 'Releasing';
  static const String released = 'Released';
  static const String approved = 'Approved';

  static String _who(String? provider) => provider ?? 'your provider';

  static String question({required double amount, required String? provider, bool partSent = false}) =>
      'Release ${partSent ? 'the remaining ' : ''}${formatPriceDisplay(amount)} to ${_who(provider)}?';

  static String button(double amount) => 'Release ${formatPriceDisplay(amount)}';

  static String onItsWay({required double amount, required String? provider}) =>
      '${formatPriceDisplay(amount)} is on its way to ${_who(provider)} by M-Pesa.';
}

/// Materials Advance, told to each side (backend/src/mpesa/advance.ts).
///
/// On a job of KES 10,000 or more with a verified provider, the customer may
/// let 40% go to the provider early for materials. The customer sends it, from
/// the job, when the provider is ready to buy; Help24 holds the rest until the
/// work is approved. TRUE IN CODE, and pinned by test/payment_copy_test.dart:
///   - the total is the same as paying normally (fee.ts, no extra charge);
///   - nothing is sent until the customer taps Send (never automatic);
///   - if the job fails, the customer gets back what Help24 still holds plus
///     the fee, and the advance itself cannot be pulled back once sent.
class MaterialsAdvanceCopy {
  MaterialsAdvanceCopy._();

  static String _kes(int amount) => formatPriceDisplay(amount.toDouble());

  /// Under the switch on the payment screen.
  static String checkoutLine(int advance) =>
      'Let ${_kes(advance)} (40%) go to your provider when they are ready to '
      'buy materials. You send it from the job; Help24 holds the rest until '
      'you approve the work. Same total, no extra fee.';

  static String releaseButton(int advance) => 'Send materials money · ${_kes(advance)}';

  static String confirmTitle(int advance) => 'Send ${_kes(advance)} to your provider?';

  static String confirmBody(int advance) =>
      'It goes to your provider’s M-Pesa now, for the materials on this job. '
      'Help24 keeps holding the rest until you approve the work. If the job '
      'goes wrong you get back what Help24 still holds, fee included, but '
      'money already sent for materials cannot be pulled back.';

  /// The job's status line, for the customer or the provider.
  static String? status({required String status, required int amount, required bool isClient}) {
    final kes = _kes(amount);
    switch (status) {
      case 'held':
        return isClient
            ? '$kes can go to your provider for materials when they are ready to buy.'
            : '$kes for materials is set aside. Ask the customer to send it when you are ready to buy.';
      case 'sending':
        return isClient
            ? 'Sending $kes to your provider. M-Pesa is confirming.'
            : '$kes for materials is on its way to your M-Pesa.';
      case 'paid_out':
        return isClient
            ? '$kes reached your provider for materials. The rest is held until you approve the work.'
            : '$kes for materials was sent to your M-Pesa. The rest is paid when the customer approves the work.';
      case 'frozen':
        return 'The materials money is held with the rest while the dispute is reviewed.';
      case 'cancelled':
        return 'The materials money was not sent separately; the full amount is paid in one go.';
      default:
        return null;
    }
  }
}
