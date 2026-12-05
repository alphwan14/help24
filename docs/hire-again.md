# Hire again, and the repeat-job fee

Built 2026-12-05 on `feat/hire-again`. Owner request, from "Keeping Help24 jobs
on Help24" (2026-11-18): people leave on the second job, so hiring the same
provider again has to be quicker in Help24 than on WhatsApp, and going around
Help24 on a repeat job has to save the customer almost nothing.

## What the customer and provider see

1. A finished job's screen, and the provider's profile, show **Hire again** to a
   customer who has finished a paid job with that provider.
2. The form is filled in from the last job: title, details, place, and last
   price ("Last time you paid KES 2,500"). While the price is typed it shows the
   protection fee as a number and the total.
3. The provider gets a push, "Wanjiku wants to hire you again", and the job
   screen offers **Accept** (at the asked price or their own) or **Decline**.
4. The customer sees "Waiting for Kamau to accept" and can **Withdraw**.
5. After a yes, it is an ordinary job: pay, escrow, completion, review.
6. On the payment screen a repeat job shows
   "Repeat job: you pay only what M-Pesa charges Help24, KES 41."

## My providers (Activity → Providers)

Owner idea 2026-12-05: a place for the people you use, like the fundi's
number saved in a phone. `GET /jobs/my-providers` returns:

- **Hired before**: everyone the customer finished a paid job with (the
  same rule as the repeat fee), most recent first, with how many jobs, the last
  job, its price and date, and any request still waiting. Each row has
  **Hire again**, or **Request sent**, which opens the waiting request.
- **Saved**: providers saved but not hired yet, with Message and unsave.

Saved providers moved here from the Saved tab, so each person has one home.
The Saved tab now holds posts only. A provider who left Help24 is left out.

Not built: a private label for a provider ("Kamau, fundi wa maji, Kilimani").
Owner question 2026-12-05. Recommended as a label beside the real name, never
replacing it, seen only by the customer. It needs a small migration.

## The repeat-job fee (owner decision 2026-12-05)

A job is a **repeat** when the customer already has a job with the same
provider that they approved and that paid out (`payout_pending` or
`released`). How that job was made does not matter.

A repeat job's protection fee is **Help24's M-Pesa cost and nothing more**:

| Job up to KES | Repeat fee | First-job fee for comparison |
|---|---|---|
| 1,000 | 23 | 30 to 50 |
| 2,500 | 41 | up to 125 |
| 5,000 | 62 | up to 250 |
| 10,000 | 104 | up to 500 |
| 20,000 | 158 | up to 1,000 |
| 50,000 | 255 | 1,000 |
| above 50,000 | the normal fee (cost not checked) | 1,000 |

The rows are the owner's tariff table from 2026-11-10, which the 5% rule was
checked against. Each job pays the first row at or above it, so the fee is never
below the cost.

**Before `MPESA_ENV=production`:** replace the rows with the Safaricom tariff on
Help24's own shortcode (Paybill and Till are charged differently). The table
lives in two places that must agree: `MPESA_COST_TABLE` in
`backend/src/mpesa/fee.ts` (charged) and `mpesaCostTable` in
`mobile-app/lib/utils/payment_utils.dart` (form preview only). Both test suites
pin the same repeat table.

## How it is built (no migration)

- **The request is a post.** `POST /jobs/hire-again` creates a `request` post
  already `assigned` to the provider, so it is in no feed anywhere, with
  `attributes._hire_again = { provider_id, from_post_id, asked_at }`. The
  recipient comes from the customer's own earlier job, never from the request
  body.
- **Yes is an application.** `POST /jobs/:id/hire-again/accept` writes the
  provider's application (and the new price, if they gave one). Payment refuses
  a marked post until that exists: `PROVIDER_NOT_ACCEPTED`.
- **No clears the provider.** `POST /jobs/:id/hire-again/close` (provider
  declines, customer withdraws) sets the post `cancelled` and
  `selected_provider_id = null`. A cancelled post with a provider on it counts
  against their completion rate (`fn_recompute_provider_reputation`); a no must
  not.
- **One waiting request per pair.** A second one is refused
  (`HIRE_AGAIN_PENDING`) until the first is answered or withdrawn.
- **Vetting still applies.** A past job together does not stand in for an ID or
  Care check the work needs today.
- **The payment screen shows the server's numbers.** `GET /mpesa/quote/:postId`
  returns job, fee, total and `fee_basis`. Pay stays disabled until the quote
  arrives. The app sends `expected_total`, and the server refuses before any
  M-Pesa prompt if the total has changed (`PRICE_CHANGED`). The "Secure Service"
  button no longer prints a total, because a repeat total is only known to the
  server.
- **State on the job screens.** The lifecycle (`hire_again`) and the service
  history (`hire_again_state`) say `awaiting_provider | accepted | declined |
  withdrawn`.
- **Moderation.** Requesting is `@Restrict('hire')` and accepting is `apply`.
  Close carries no restriction, so nobody is stuck in a request they cannot
  leave.

What the marker is not: a security boundary. The author can edit their own
post's attributes, so stripping it would let them pay before the provider said
yes. That only risks the customer's own money, which is held and refundable.

## Shipped (2026-12-05)

- Backend: PRs #55, #56, #57 live (`71da3f8`). Migration 149
  (`provider_labels`) applied with the owner's approval; baseline refreshed.
- App: Shorebird 1.0.14 Patch 3, verified on the published APK.
- From the S20+ test (#57), two owner decisions that reach beyond Hire again:
  - **A customer deleting ANY job before payment takes the provider off it**
    (`attributes._unassigned_before_payment` keeps who it was), so a
    cancellation never lowers a provider's completion rate. `job_cancelled`
    opens the job in the app.
  - **Payout destinations' "switched off" 503 logs as INFO**
    (`FeatureDisabledException`); a real outage 503 is still an ERROR.
- The test provider's record (`alphlincoln18`) was repaired with one approved
  row update after the test's delete had lowered it (67% again).

## Shipping order

1. **Backend first.** The app's payment screen calls `/mpesa/quote`; an app
   that has it before the backend does cannot show a price.
2. **App:** Dart only (no native change), so it can go as a Shorebird patch on
   1.0.14.
3. **Until phones have the patch:** an old app shows 5% on a repeat job while
   the server charges less (the prompt asks for less than the screen). No
   repeat jobs can exist while M-Pesa is in sandbox. Raise `ops.min_version`
   before production payments.
4. Old apps cannot answer a Hire again request; their push opens the
   notifications list.

## Not built

- Sending a request to a provider you have never finished a job with ("Book
  me", provider-card Phase B). That needs the Phase B blockers cleared.
- Expiry for an unanswered request. It waits until answered or withdrawn.
- A "Hire again" button on My Services rows and on the lifecycle screen they
  open. It is on the job screen (reached from My posts and notifications) and
  on the provider's profile (which Saved providers open).
