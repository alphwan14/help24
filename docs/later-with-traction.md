# Later, once Help24 has traction

Features the owner wants but has parked until there is enough traffic for
them to mean something. Each entry says what it is, why it waits, and what
"enough traffic" looks like. Move an item out of here when work starts.

## Reply rate on provider profiles

Parked 2026-11-08 by the owner.

**What:** how responsive a provider is, shown to clients, for example
"Replies to 9 in 10 messages, usually within an hour". On a marketplace it is
one of the strongest reasons to pick one provider over another.

**Why it waits:** with only a handful of conversations, the number is noise.
One unanswered message reads "50% reply rate", the same trap the dispute-rate
rule exists to avoid (counts always, percentages only above a sample).

**What it needs:**

- A backend metric per provider: the share of client-started conversations
  that got a reply within 24 hours, and the median time to first reply. The
  raw data exists (every message has a timestamp); nothing computes it yet.
  This is a backend change, so it needs a named driver under the freeze.
- Add it to the reputation response, then to the Profile stats row (Jobs,
  Rating, Reply rate) and the provider's public profile.
- Show it only above a minimum sample (for example 10 conversations), like
  the percentage rule in `ReputationProfileSection`.

**Start when:** providers routinely have 10+ client conversations each.

## Materials Advance: the parts not built yet

Parked 2026-11-11 by the owner. The feature itself is built and switched off
(`MATERIALS_ADVANCE_ENABLED`, docs/materials-advance.md). These pieces wait
until advances actually happen, because until then there is nothing for them
to show or settle.

**What:**

- **Admin payment and dispute pages show the advance.** Today only the stuck
  alert lists one. Finance and the dispute team should see "KES 4,000 sent for
  materials on 12 Nov, KES 6,000 held" on the job, the payment and the dispute
  page, so a manual refund is never sized from the full job by mistake. Until
  this exists, check `materials_advances` before any manual refund.
- **A "Materials advance" line on the receipt** (amount, date, M-Pesa
  reference), for both the customer's and the provider's copy. The totals on
  today's receipt are already correct.
- **A reconcile button for a stuck advance.** The Transaction Status Query
  answer is already routed to the advance; what is missing is the admin action
  that asks M-Pesa for it, the way the escrow page does for final payouts.
- **SMS for the advance messages** ("Materials money sent", "not sent, try
  again"), once Africa's Talking is wired. Push and in-app only today.
- **A server record of terms acceptance** (who accepted which version, when),
  for proof if a refund or advance is ever contested. Today it is stored on
  the phone only. Needs a small migration and one endpoint.
- **Recovering a misused advance.** The terms say Help24 pursues the fundi;
  the tool for it (hold the fundi's next payouts until the amount is repaid,
  record it on the dispute) does not exist.

**Why it waits:** no provider is verified yet, so no job can use an advance.
The first real advances will show which of these finance needs first.

**Start when:** the switch is on and the first few advances have gone out, or
at the first dispute on a job with an advance, whichever comes first.

## "Sent to N providers nearby" after a request

Parked 2026-11-17, recommended by the post-type session
(docs/post-type-clarity.md).

**What:** when a request goes up, push it to the providers who could take it
and tell the client how many were told, for example "Sent to 12 providers
nearby" on the finding-help screen.

**Why it waits:** nothing is sent anywhere when a request is posted today, so
the screen shows no number (an invented one is the thing a trust product
cannot show). With 9 confirmed professions on the platform the honest number
would usually be 0 to 2, which reads worse than saying nothing.

**What it needs:**

- Automatic fan-out at post time with the Request rescue limits (never the
  author, once per request, at most 3 a day per provider), using the
  matching the console already has (`admin-dashboard/lib/provider-matching.ts`).
- A home for it: posts are inserted from the app, so a backend endpoint the
  app calls after the insert, or a trigger plus a worker, writing a record of
  who was told per request. A backend change, so it needs a named driver
  under the freeze.
- The finding-help screen reading that count back, shown only when it is
  real.

**Start when:** most categories have several providers in each big town, so
the count is usually worth saying.

## Weekly and monthly payments for recurring work

Parked 2026-12-16 by the owner, after an evaluation in the website redesign
session.

**What:** paying through Help24 for work that repeats on a schedule: a driver
paid monthly, a cleaner every Saturday, a gardener two days a week, a tutor
per term. Today each of these is either one long job or a string of jobs
the customer has to set up by hand.

**What already exists:**

- Posts quote a price per task, hour, day, week or month (`pricing_type`,
  enforced by a CHECK constraint). "KES 30,000/mo" for a driver is a real
  card in the app today; the website now shows it in its demo.
- Hire again (docs/hire-again.md) books the same provider for another job
  in two taps, at the repeat fee (3%, minimum KES 30, maximum KES 500).
- Payment is one escrowed payment per post (migration 151), released on
  approval or after 48 hours.

**The first version, when it is time.** Recurring work as a schedule of
ordinary protected jobs, not a new kind of payment:

- The customer turns on "Repeat every week" or "every month" after a job
  with a provider. Each period, Help24 creates the Hire again request for
  the same provider, price and place, and reminds the customer to pay.
- Each period is its own post and its own escrowed payment, approved or
  disputed on its own, at the repeat fee. Nothing new in the money path,
  nothing charged without the customer entering their PIN.
- Either side can stop the schedule at any time. A missed or disputed
  period does not touch the others.

This reuses Hire again, escrow, receipts and disputes as they are. It needs
a schedule record and a daily job that creates the period's request, which
is a backend change and so needs a named driver under the freeze.

**Later, only with evidence it is wanted:**

- Paying a month up front and releasing it in weekly parts as each week is
  approved. This is the "pay the driver at the start" idea. It is the
  Materials Advance shape (part of the held money released early), and
  carries the same risk: once a part is released it cannot be held back.
- Automatic collection through M-Pesa standing orders (Safaricom's Ratiba),
  if the API is available to Help24's shortcode. Check before designing.

**Why it waits:**

- Supply. A schedule needs a provider who reliably shows up every week, and
  there are very few providers yet. A recurring feature with no recurring
  providers shows an empty promise.
- No one has asked for it. There is no repeat pair today with a weekly or
  monthly rhythm in Hire again.
- Holding wages is a different business. A driver or house help paid a
  monthly wage is usually an employee under the Employment Act, and NSSF,
  SHIF and the housing levy are the employer's obligations. If Help24 holds
  and pays monthly wages it starts to look like a payroll agent. Holding
  customer money for a month instead of days also needs checking against
  Help24's payment arrangements with a payments lawyer before it is built.
  Per-job schedules (above) avoid most of this; salary escrow does not.
- Leakage. The second job is where people leave the platform. A schedule
  only keeps them if Help24 adds something they cannot get by paying
  directly: protection on every period, receipts, a reminder. The repeat
  fee has to stay low enough that it is worth keeping.

**Start when:** Hire again shows real rhythm, for example 10 or more
customer and provider pairs with three or more jobs each at a roughly weekly
or monthly interval, or providers start saying customers want to book them
regularly. Re-run the supply counts first (see the marketplace supply note).
