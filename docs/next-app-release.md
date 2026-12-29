# Next app release — changes waiting on it

The changes below are merged on `main` but are **not on members' phones** yet.
Current release: **v1.0.15** (versionCode 16, release commit `24f95e6`,
Flutter 3.44.9), published 2026-12-14.

A Dart-only change ships as a **patch** to installed phones of the current
release (`scripts/shorebird/patch.sh`, docs/shorebird.md), with no new APK and
no version bump. Patches now target **1.0.15+16**; 1.0.14+15 phones keep
Patches 1 to 9 and get nothing newer until they install 1.0.15 (never patch
1.0.14 from `main`: main has the Sign back in native code, SignBackIn.kt and
androidx.credentials, which the 1.0.14 APK lacks). 1.0.13+14 phones keep
Patches 1 to 7 and get nothing newer until they install 1.0.14 (never patch
1.0.13 from `main`: main declares the notification-action receiver, which the
1.0.13 APK lacks). 1.0.12 phones keep their
Patches 1 and 2 and get nothing newer until they install 1.0.13 (never patch
1.0.12 from `main`: main has the updater's native code and permission, which
the 1.0.12 APK lacks); the same holds for 1.0.11. A full release is needed only
for native code, assets, permissions, plugins or a Flutter upgrade; the next
one must be **≥ 1.0.16+17**. Check `gh release list` first; parallel sessions
have shipped versions before.

Keep this file current: add a row when a change to `mobile-app/` lands, and
clear the table (moving it under "Shipped in …") when a release goes out.

Build in WSL from a commit, never from Windows:
`wsl -d Ubuntu -- bash -lc 'bash ~/h24build/scripts/build-release.sh <commit>'`
(see the wsl-release-build notes). Windows builds are arm64-only test builds.

## Waiting

Nothing since 1.0.15 Patch 1.

Before `MPESA_ENV=production`: raise `ops.min_version` past a build that
carries Patch 4. An unpatched 1.0.14 shows the 5% fee on a repeat job while the
server charges less, and Patch 3 alone labels the repeat fee "only what M-Pesa
charges Help24", which stopped being true on 2026-12-07 (docs/hire-again.md).

## Shipped as 1.0.15+16 Patch 1 (2026-12-29)

| Patch | Shorebird | From | Change | Verified |
|---|---|---|---|---|
| 1 | id 983532, arm64 1,592,817 bytes | main `ed85b5f` (PR #77) | The highlight glides between tabs and filters, and the message menu grows from the message held; releasing money takes two taps in the same place ("Release KES 3,000 to your provider?"); one payment page from the price to the receipt, the amount always on it; loading rings can be seen on a button at work (17 were white on near-white in the light theme) | Full app suite, 1,965 passed. Test builds on the S20+ with pretend jobs: release (double tap never releases), payment that goes through, slow, cancelled and retried, light and dark. Built in WSL first time with the lean recipe. Published APK (`ab4c0c84…`): start 1 downloaded patch 1, start 2 `active path …/patches/1`, still signed in. Not run: a real M-Pesa payment or release through the new pages; the rings were checked in tests and rendered pictures |

Dart only: nothing outside `mobile-app/lib` and `mobile-app/test` since
`24f95e6`. Two icons dropped, none added, so the one asset diff (`iconsax.ttf`)
was safe to allow. The next patch is #2, from a commit containing `ed85b5f`.

## Shipped as 1.0.15+16 (2026-12-14)

Full release for "Sign back in to Help24 with Google" (PR #71: native
Credential Manager code, androidx.credentials 1.6.0 + googleid 1.2.0), which
no patch can ship. Version bump PR #73, merge `24f95e6`. Shorebird release
1.0.15+16 (scripts/shorebird/release.sh + the lean Gradle recipe, scratchpad
release115.sh), Flutter 3.44.9.

- Sign back in with Google: Credential Manager, only accounts that signed in to
  Help24 on the phone, never without a tap; offered only from the sign-in
  screen, not right after sign-out in the same session, one "no" = session, two
  = 7 days (lib/services/sign_back_in.dart).
- One loader while signing in (the sign-in screen's overlay); the Google
  button no longer spins.
- Two-finger pinch zooms photos (PR #72): ZoomableImage stands its parent's
  swipe down when a second finger touches.
- Carries 1.0.14 Patches 1 to 9.

| File | Bytes | SHA-256 | Signer | Verified |
|---|---|---|---|---|
| `app-release.apk` (GitHub v1.0.15, Latest) | 86,219,385 | `ab4c0c8454101eb63fdd8ed0172fdfd67f9c59c63634a6d3df0818a7ffaa5b3c` | `48f1d72b…a6e6` | 3 ABIs with engines; permissions identical to 1.0.14; Credential Manager classes present. S20+ `adb install -r` over 1.0.14: Play Protect ALLOW, stayed signed in, Profile reads "Help24 v1.0.15"; sign out + new session: the sheet offered only the 2 Help24 accounts and signed in. Website help24_website PR #5 (`d121458`) serves it, live in ~75 s; GitHub digest matches |

Not set (owner's call in App controls): `ops.min_version` soft/hard and the
in-app updater fields (`apk_url` = the GitHub asset URL above, `sha256`,
`size_bytes` 86219385). Until then 1.0.14 phones are not prompted.

## Shipped as 1.0.14+15 Patches 1 to 9 (2026-12-04 to 2026-12-14)

| Patch | Shorebird | From | Change | Verified |
|---|---|---|---|---|
| 9 | id 915487, arm64 1,686,809 bytes | main `cb9dd82` (PR #69; backend live first, migration 151 applied) | One tap, one action: `OneAtATime` on every handler that waits on the network before navigating or writing (notifications bell + push, apply, chat job bar, chat creation, posting, type change, delete, payout numbers, saves, payment start); jobs known by id open on the tap via `PostByIdScreen` ("Waiting for network" offline); promotion retries reuse their campaign. Carries Patches 1 to 8 | Test build on the S20+: 6 taps on "View request" with no network open one page at once, it loads when the network returns, one Back → Notifications; 6 rapid taps online → one page. Built in WSL first time. Published APK (`a251e53f…`): patch 9 downloaded, `active path …/patches/9`, 6 taps → one "Laptop Repairs" page, one Back → Notifications |
| 8 | id 890432, arm64 1,651,793 bytes | main `6b15dea` (PR #67 merged: Patch 7 + `fdf9f2f`) | Sponsored cards join Discover only at a feed install (asked in parallel with a filter change); a post opened by id warms its author's record (no grey bar); a declined/withdrawn Hire again request is known from its own marker on the first frame. Carries Patches 1 to 7 | Test build on the S20+: filter change, notification-opened job (author line and "They can't take this one" on the first frame). Built in WSL first time. Published APK (`a251e53f…`): start 1 downloaded patch 8, start 2 `active path …/patches/8`, the declined request from Notifications settles on its final bar at once |
| 7 | id 890251, arm64 1,642,455 bytes | `cae3a84` (PR #67, on main `c00bec1` = Patch 6) | Offline is one quiet line (chat header only; Discover strip yields to its offline view); one "Sign in" on signed-out Profile; phone sign-in off (`config/auth_methods.dart`, "Phone sign-in coming soon"); sign-in primes Profile + applied set (`ProfileWarmup`) and Profile paints once; chat applies hidden/cleared messages before its first frame, writes its header line once, holds the job bar line until known; job status and payment state warmed by My posts; Applied tab refreshes in place. Carries Patches 1 to 6 | Test build on the S20+ (burst screenshots): offline chat, signed-out Profile, sign-in screen, Google sign-in as both test accounts (Profile complete on its first frame, unchanged for 20+ frames), Applied tab, hired job bar, chat from a cold start. Built in WSL first time. Published APK (`a251e53f…`): start 1 downloaded patch 7, start 2 `active path …/patches/7`, Sign-in methods shows "Phone number · Coming soon" |
| 6 | id 887868, arm64 1,556,658 bytes | `fb41f3d` (PR #66, on main `820a9dd` = Patch 5) | The "Pay securely through Help24" card shows only on an open or assigned request (`PaymentCopy.protectionApplies`); a finished job no longer says the money is held until you approve. Carries Patches 1 to 5 | Test build on the S20+: finished "Cake Maker" goes Details → Applicants → "Job completed, payment released", no card; unpaid "Medical Transport Needed" keeps it above "Secure Service". Built in WSL first time (~13 min). Published APK (`a251e53f…`): start 1 downloaded patch 6, start 2 `active path …/patches/6`, card gone on Cake Maker |
| 5 | id 887723, arm64 1,556,622 bytes | `66f605f` (PR #65, on main `96017e6`) | A finished job opens with its final bottom bar: My posts asks in the background whether each finished job's provider can be hired again (`HireAgainCache`), a finished job shows "Payment Secured" without a status request, and an unknown answer holds the bar's space empty. Before: spinner, then "Payment Secured", then "Hire <name> again" (owner report); carries Patches 1 to 4 | Reproduced first on the S20+ with burst screenshots. Test build (Windows arm64, release-signed): first frame of the page transition shows "Hire Alphonse Lincoln again". Built in WSL first time (~14 min, no asset or native warnings). Published APK (`a251e53f…`): start 1 downloaded patch 5, start 2 `active path …/patches/5`, Cake Maker opens straight on "Hire Alphonse Lincoln again" |
| 4 | id 884782, arm64 1,578,937 bytes | main `f92e50f` (PR #59; backend live first) | Repeat jobs: 3%, min KES 30, max KES 500 ("KES 75 instead of KES 125" on the payment screen and the Hire again form); one shared small-avatar decode that the feed warm-up fills, so a post opens with its author's photo already painted; posts opened from a notification warm the face first; carries Patches 1 to 3 | Test build on the S20+: photo painted ~200 ms after tapping "Lash tech" from a cold start; full Hire again flow against the live backend showed protection KES 75, total KES 2,575. Built in WSL first time (same recipe and checks as Patch 3). Published APK (`a251e53f…`): start 1 downloaded patch 4, start 2 `active path …/patches/4`, form shows "KES 75 instead of KES 125" |
| 3 | id 879703, arm64 1,576,576 bytes | main `71da3f8` (PRs #55, #56, #57; backend live first) | Hire again; Activity → Providers (hired before, saved, private names); payment screen shows the server's quote, repeat jobs at Help24's M-Pesa cost; avatars disk-cached and decoded at drawn size; `job_cancelled` and the Hire again notices open the job; carries Patches 1 and 2 | Device-tested first on a Windows arm64 release-signed build (both test accounts on the S20+). Built in WSL first time (lean recipe, `--allow-asset-diffs` after checking no new icons and no native/asset/pubspec change since `d9bd2a7`). S20+, published APK (`a251e53f…`): start 1 downloaded patch 3, start 2 `active path …/patches/3`, Providers tab present |
| 1 | id 877144, 545,790 bytes | `c572bbb` (PR #52) | Sheets: every handle drags its sheet away | S20+, published APK, `patches/1` active (session help24-c8) |
| 2 | 660,706 bytes | main `e10d6da` (PR #51 + #52) | Chat notification Reply / Mark as read go through the NestJS API (`/notifications/chat-read`, `/notifications/chat-reply`, backend `7ff6a82` live first) instead of writing to Supabase; carries Patch 1 | S20+, published APK, `patches/2` active; Mark as read on a test chat answered 404 from the API (fake chat id), i.e. the new route |

All nine Dart only: no native, dependency, icon or asset changes against `d9bd2a7`.

## Shipped as 1.0.14+15 (2026-12-04)

GitHub release `v1.0.14` (Latest), tag at `d9bd2a7` (PR #47, version bump on
top of PR #46 `663b0a4`). APK 85,887,776 bytes, sha256
`a251e53f506144b47037083ba1e8353f7a4039b4bdec47f9c5d364aa81c5a55f`, release
certificate `48f1d72b…`, engines for all three ABIs, permissions identical to
1.0.13. Registered with Shorebird (build log `~/h24build/out/release-1.0.14.log`,
lock in `~/h24build/shorebird/locks/1.0.14+15`). help24.co.ke/download serves
it (help24_website PR #4, `f320ef3`).

Why a full release: the chat notification buttons (Reply, Mark as read,
Mute) need flutter_local_notifications' `ActionBroadcastReceiver` in the
manifest, which no patch can add; the app shows them only from build 15.
Everything else in it reached 1.0.13 phones as Patches 5 to 7.

Verified on the S20+: installed over the published 1.0.13 (Play Protect
ALLOW, still signed in, Discover loads), a test push showed the buttons, and
Mark as read cleared its chat. A successful Reply on a real chat is still to
be checked by the owner.

For 1.0.13 phones to update in one tap, App controls needs `apk_url`,
`sha256` and `size_bytes` for this APK plus a soft (or hard) `min_version` of
1.0.14: the owner's call.

## Shipped as 1.0.13+14 Patches 5 to 7 (2026-11-25 to 2026-12-04)

- Patch 5 (843021): the finding-help card (PR #39, `94738c1`).
- Patch 6: post photos open at once (PR #42, `119f8e8`).
- Patch 7: chat notifications in one bundle, unread only, with photos, cleared
  when the chat opens (PR #46), and the applied-state setup card (PR #43),
  from `663b0a4`.

## Shipped as 1.0.13+14 Patch 4 (2026-11-22)

Shorebird patch #4 (id 831254) on stable, built from main `90eeb67` (merges
of PRs #37, #35, #12, #32; only #37 and #35 touch the app). Dart only, no
icons added, no asset diffs. Built first time with the lean settings in
docs/shorebird.md. Carries Patches 1 to 3.

| Commit | Change | Verified |
|---|---|---|
| `9aece6d` (PR #37) | **Lighter nudge (owner's call: nudges stay light).** The composer suggests the other kind only on clear evidence: one phrase ("I am a", "we offer", "anyone in need of") or two weak words. One weak word alone ("Fundi wa fridge", "Need a plumber") says nothing. "Keep as a request" / "Keep as an offer" is final for that post, whatever is typed after. The same bar (`kNudgeMinimumScore = 2`) gates the author's "This reads like an offer" correction and the admin Wrong type list, whose TypeScript copy reads the minimum from the Dart file in its drift test | 1812 Flutter tests on the combined tree (the 3 known WSL-mirror failures), analyze clean; admin tsc clean, 213 unit, e2e 221/221. S20+ on the published APK, 2026-11-22: start 1 downloaded patch 4 (1.6 MB, signature valid), start 2 ran `active path …/patches/4`. In the request composer "Fundi wa fridge" showed no nudge; "Help24 test I am a plumber please ignore …" showed "This sounds like you're offering a service. Post as an offer?"; after "Keep as a request", adding "we offer plumbing" brought nothing back. Closed without posting |
| `fae163c`, `8090485` (PR #35) | The title field grows to 4 lines as it fills. First-launch terms: a numbered card with a reading line under the header; "I have read and understood" unlocks at the end, and I agree only once it is ticked. `8090485` took out two hairlines and a hand-set radius the design gate refused | Same test run. S20+: a long title wrapped to 4 lines with the field growing. The terms screen was **not** seen on the phone: `TermsAcceptance.currentVersion` is still `2026-11-10`, so installs that accepted already never see it again; only new installs do |

## Shipped as 1.0.13+14 Patch 3 (2026-11-17)

Shorebird patch #3 (id 816502) on stable, built from main `c78fd4b` (PR #33
merge). Dart only, no icons added, no asset diffs. Same lean settings, built
first time (peak 4.8 GB in the VM).

| Commit | Change | Verified |
|---|---|---|
| `502a00c` (PR #33) | **Finding help follows the work** (owner's spec, docs/post-type-clarity.md): it starts on the tap on Post inside the composer with real "Uploading photo k of n", turns to "Your request is live." the moment the server confirms (1.2 s floor, nothing added after), the pill settles once with a light haptic, and it closes 3 s later; a failure brings the form back. Fixed-height words, bars slide in from the sides, a softer halo clear of the bars, "Finding {category} help near {place}…". The intent check reads the whole title and description; "iam a" added. Admin Marketplace > Wrong type lists live listings whose words read the other kind | Flutter suite (3 known WSL-mirror failures); admin e2e incl. the Wrong type list. S20+ on the published APK, 2026-11-22: `active path …/patches/3` on the first start of the day, before patch 4 arrived. The post flow itself is the owner's own phone test (not recorded here) |

## Shipped as 1.0.13+14 Patch 2 (2026-11-17)

Shorebird patch #2 (id 816101) on stable, built from main `144244a` (PR #31
merge). Dart only; no icons added since `339749d`, no asset diffs. Built
first time with the lean settings in docs/shorebird.md (peak 4.75 GB in the
VM). Carries Patch 1's changes too.

| Commit | Change | Verified |
|---|---|---|
| `bd1bd35` (PR #31) | Follow-ups from the owner's phone check of Patch 1. **The author's type switch is a correction, not a free choice**: shown only when the listing's own words read as the other kind ("This reads like an offer. Change to an offer"); Patch 1 let the owner turn "Am an experienced welder based in Mombasa" into a request, and it was switched back the same day. **Finding help paces itself and closes**: the H forms over 1.6 s, "Finding…" until about 3.8 s, "Your request is live." for 3 s, then it closes back to Discover. **Keyboard**: every composer step change puts it away (it stayed up after "Post as an offer"). "am an" added to the offer phrases | 1793 Flutter tests (the 3 known WSL-mirror failures). S20+ on the published APK with `patches/2`, 2026-11-17: the welder offer shows no switch; the keyboard is down right after "Post as an offer" (`mInputShown=false`); a test request "Help24 test I am a plumber please ignore" (kept as a request through the nudge) took about 3.4 s to post, then the H formed over about 1.5 s, "Finding Plumbing near Adams Arcade, Nairobi…" held about 4 s, "Your request is live." showed and the screen closed by itself onto Discover with the request at the top; its post screen showed "This reads like an offer. Change to an offer" (not tapped); deleted at once, archived in production, no `post_type_changes` row |

## Shipped as 1.0.13+14 Patch 1 (2026-11-17)

Shorebird patch #1 (id 815916) on stable, built from `670e9b8` (PR #28, which
carries main to `5d0f172`; merged as `8be4b31`). Dart only; no icons added or
removed, no asset diffs. Build notes in docs/shorebird.md.

| Commit | Change | Verified |
|---|---|---|
| `da43477`, `5240086` (PR #28) | Post types people can't get wrong (docs/post-type-clarity.md): step 0 asks "What are you posting?" with "I need help" / "I offer a service" and a quieter "Hiring for a job", preselected from the account; a nudge when the words sound like the other kind, with a one-tap switch; the author can switch an open request and offer nobody has responded to; cards say "Needs help" / "Offering" / "Hiring"; a "Finding Plumbing near …" moment after a request is posted. Needs migration 145, live since 2026-11-17 | 1782 Flutter tests (the 3 known WSL-mirror failures); migration 145 as each real role, 17/17, rolled back, before and after applying; admin e2e 204/204 including the listing-type section. S20+ on the published APK with `patches/1`, 2026-11-17: Needs help / Offering labels on Discover and My posts; step 0 preselects "I offer a service" for a provider account; the nudge on "Edger here anyone in need of plumber" and its one-tap switch (title carried over); the owner's switch and its dialog; a test request ("Test request from Help24 please ignore", Plumbing, Adams Arcade) showed "Finding Plumbing near Adams Arcade, Nairobi…", then "Your request is live.", and was deleted about 75 s later |
| `e3cb1c8`, `1a2d514` (PR #26) | Public photos (post photos, thumbnails, avatars) load through img.help24.co.ke, the help24-img Worker that caches them at Cloudflare's edge; App controls switch "Photos through Cloudflare" (`ops.kill_switches.image_cdn`, default on) sends phones back to the stored Supabase URLs | Worker 31/31, Flutter 1723 (3 known WSL-mirror failures), backend app-config 37/37, admin 191/191. S20+ on the published 1.0.13+14 APK with `patches/1`, 2026-11-17: the app's photo requests go to img.help24.co.ke; MISS, then HIT at the same Cloudflare location (EBB); avatars revalidated by etag after 5 minutes |

## Shipped in 1.0.13 (2026-11-16)

Release commit `339749d` (merge of PR #22), tag `v1.0.13` (Latest):
85,281,532 bytes, sha256 `09dbde98…ceaa7` (matches GitHub's digest), cert
`48f1d72b…`, all three ABIs with the engine. Permissions as 1.0.12 plus
`REQUEST_INSTALL_PACKAGES`; manifest has `UpdateFileProvider`
(`com.help24.help24.updates`). Built with `scripts/shorebird/release.sh`
(Flutter 3.44.9); Shorebird lists 1.0.13+14 active. On the S20+, `adb install
-r` over the 1.0.14 test build: Play Protect verdict 0, ALLOW; still signed in,
Discover on cold start, Shorebird "release_version changed 1.0.12+13 ->
1.0.13+14", successful launch reported, patch check "No update". Backend
(Render) and admin (`vercel --prod` from a clean `339749d` worktree) deployed
the same day. Website `help24_website@eec9f93` serves it. The APK is kept at
`C:\Users\840 g8\Documents\Help24 releases\help24-1.0.13+14.apk` and in WSL at
`~/h24build/out/help24-1.0.13+14-shorebird.apk`. Carries Patches 1 and 2 of
1.0.12 (PRs #15 and #20).

| Commit | Change | Verified |
|---|---|---|
| `4b39d3d` | In-app updater for sideloaded builds: "Update, 85 MB" on the banner and the blocking screen downloads the APK into the app's cache, checks its SHA-256 against `ops.min_version.sha256`, asks once for "Install unknown apps" and opens Android's install prompt. Config gains `apk_url`, `sha256`, `size_bytes` (backend validation, App controls form). A Play build (`HELP24_STORE=play`) turns it off and drops `REQUEST_INSTALL_PACKAGES` | 1696 Flutter tests (the 3 known WSL-mirror failures), backend app-config 37/37, admin app-controls 10/10, both `tsc` clean. S20+ (Android 13, One UI 5.1), 2026-11-16, release-key Windows arm64 test builds: A = 1.0.13+14 with a baked `min_version` of 1.0.14 (`HELP24_TEST_MIN_VERSION`), B = 1.0.14 (versionCode 14), served over `adb reverse` with HTTP Range. Wrong file (same size) refused and deleted, nothing installed; progress, Cancel, "Continue update" resumed with `Range` at the exact byte; a dropped connection resumed too, and the file stitched from three pieces still matched; permission asked once, then the prompt opened by itself on return; backing out of the prompt and tapping "Install update" reopened it; installed in place, still signed in, no blocking screen on 1.0.14; start-up cleanup removed the old file. Notes below |

Notes from the phone test:
- Samsung's Settings opens the whole "Install unknown apps" list, not Help24's
  own page (it does the same for an adb intent naming the package), so the
  member has to find Help24 in the list and switch it on.
- Google Play Protect showed "App scan recommended" before installing each
  test APK ("hasn't seen this app before"). Members will see it for an APK
  Google has not scanned; the test builds were installed with "Install without
  scanning" so they were never sent to Google.

## Patches on 1.0.12 (stable)

**No Patch 3: the photo change was deliberately not patched onto 1.0.12**
(owner's decision, 2026-11-17). It was built and tested for 1.0.12 on branch
`patch/photo-cdn-1.0.12` (`1a2d514`, the PR #26 work without PR #22's native
code). The same day the owner raised `ops.min_version` hard to 1.0.13, so every
1.0.12 phone gets the blocking update screen at its next start and never shows
a photo again. A patch there would only spend Shorebird patch installs (5,000 a
month on the free plan) on phones that cannot use it. 1.0.12 phones get the
photo change by installing 1.0.13, which carries it in 1.0.13 Patch 1. The
branch stays on GitHub; patch it only if the hard gate is ever lowered below
1.0.13.

Checked on the S20+ running the published v1.0.12 APK (sha `eae85178…`).

| Patch | Commit | Change | Verified |
|---|---|---|---|
| 1 | `d81a691` (PR #15) | Message Help24 photos edge to edge with the time on the photo; Profile shows "Get ready to work" and the Business rows on its first frame (ProfileSnapshotCache) | 1680 tests (3 known WSL-mirror failures); release-signed test build checked on the S20+ first. Published 2026-11-14; icons 0 added vs `af8ae1c`, no asset diffs. On the published APK: start 1 downloaded it, start 2 ran `patches/1` |
| 2 | `191e585` (PR #20) | Message Help24 photos kept in their own cache, keyed by message, so they download once instead of on every open | 1682 tests; after a cold restart the photos show 0.2 s after the thread (were several seconds of grey). Published 2026-11-14; no icons, no asset diffs; `patches/2` active on the published APK |

## Shipped in 1.0.12 (2026-11-14)

Release commit `af8ae1c` (PR #13), tag `v1.0.12` (Latest): 84,986,212 bytes,
sha256 `eae85178…cdf9f` (matches GitHub's digest and a fresh download), cert
`48f1d72b…`, all three ABIs with the engine, permissions identical to 1.0.11.
Built with `scripts/shorebird/release.sh` (Flutter 3.44.9). New: the light
launcher icon with an Android 13+ themed-icon layer, the amber notification
silhouette (`ic_stat_help24`), a splash that follows the phone's theme, and the
pill in-app banner; it also carries `main`'s en.json sentence-case labels.
Checked on the S20+ before merging (icon, themed icon, status-bar and shade
icon, light and dark cold starts recorded frame by frame, banner drop/open/fold,
swipe and tap). Website `help24_website@60c67e1` serves it with new release
notes; the download link returned the same size and sha256. The APK is kept at
`C:\Users\840 g8\Documents\Help24 releases\help24-1.0.12+13.apk` and in WSL at
`~/h24build/out/help24-1.0.12+13-shorebird.apk`.

## Patches 6 and 7 on 1.0.11 (superseded by 1.0.12, which carries both)

**Patch 6 (`44bc9a6`, published to stable 2026-11-11): Message Help24**
(docs/support-inbox.md § Phase 2): Profile → Support opens an in-app
conversation with Help24 instead of the website; `support_reply` notifications
open it. Copy in Dart, 0 icons added (`AppIcons.support` and `AppIcons.send`
were both used in `1b473b7`). Migration 142 and the backend were live first.
Published with `--allow-asset-diffs` (the usual en.json and tree-shaken
iconsax.ttf diffs; `scripts/shorebird/patch.sh` does not pass that flag, so
its first run ended "Not publishing"). Log `~/h24build/out/patch-1.0.11-p6.log`,
ends "Published Patch 6!". Phone check on the published APK still owed.

**Patch 7 (`bea0fe5`, published to stable 2026-11-11): photos in Message
Help24** (docs/support-inbox.md § Phase 2). Copy in Dart; icons `attachment`,
`camera`, `gallery`, `close` were all used in `1b473b7`; `image_picker` is
already in the release. Migration 143 and the backend were live first.
`--allow-asset-diffs` (the usual en.json and iconsax.ttf diffs). Log
`~/h24build/out/patch-1.0.11-p7.log`, ends "Published Patch 7!". Phone check
on the published APK still owed (Patches 6 and 7 together).

## Patches on 1.0.11 (stable)

Checked on the S20+ running the published v1.0.11 APK (sha `84c88140…`).

| Patch | Commit | Change | Verified |
|---|---|---|---|
| 1 | `6bc76f5` (`a25e7b4` + label casing) | Profile redesign: "Complete your profile" setup row (4 steps, payout step left out while payout numbers are off), Payments screen merging Payment number and Payout destinations, Business rows by provider state, stats only after a completed job, account status banner, text footer, 52 px rows, sentence case, em dashes removed from touched copy | 1627 tests. Published 2026-11-08 17:05 (about 1.3 MB per ABI). On the S20+ running the published APK: start 1 downloaded and installed patch 1, start 2 verified its signature and ran it (`active path …/patches/1`); Profile shows "2 of 3", Payments, the text footer, sentence-case labels despite the old en.json, and "Help24 v1.0.11". First attempt was refused by Shorebird for asset diffs (en.json, tree-shaken iconsax.ttf); republished with `--allow-asset-diffs` after checking the patch adds no icons (docs/shorebird.md). A second attempt died when WSL ran out of memory (idle Gradle daemons); `prepare.sh` now turns the daemon off |
| 2 | `0c46e15` (PR #8, merged as `7e5518b`) | Picture-first Discover: a photo only on posts that have one, rows without a hairline; the Post button and the search row hide on scroll down and return on scroll up. Also carries the never-published `78ac4f8` fixes (no em dashes in the UI, Payments without the flicker, one Promote button, Sign out hugs its word, "Get ready to work") | 1634 tests (3 known WSL-mirror failures). Checked on the S20+ as a release-signed test build first. Published 2026-11-09 with `--allow-asset-diffs` (only en.json from Patch 1 differs; 0 icons added vs `1b473b7`), log ends "Published Patch 2!" with no "Not publishing". On the published APK: signature valid, `active path …/patches/2`, Discover shows the new rows |
| 3 | `a4681c3` (local `git am` of PR #9, same tree as `5b9a3c9`; merged as `398d58e`) | A hairline between Discover rows (the one allowed exception to the no-divider gate, scoped to `listing_card.dart`), and on the author's own post the My Offer / Manage / Applications button becomes a quiet chip: "Your offer", "Your request" or "N offers" | Published 2026-11-09 to stable. Checked 2026-11-10 on the S20+ running the published APK (sha `84c88140…`): `active path …/patches/3` on two starts, no newer patch offered; Discover shows the hairline between rows, and Activity's own-post rows show "Your request" / "Your offer" chips with no button |
| 4 | `896dafc` (PR #10) | Payment protection fee: 5% of the job, minimum KES 30, maximum KES 1,000, shown before payment (`payment_utils.dart`, the same golden table as `backend/src/mpesa/fee.ts`). The fee row is renamed "Payment protection" on the payment screen and the receipt | App fee and plain-copy tests pass; `flutter analyze` clean. Published 2026-11-10 to stable with `--allow-asset-diffs` (the same en.json and tree-shaken iconsax.ttf diffs as Patches 1 to 3; 0 icons added). Log ends "Published Patch 4!". Running on the S20+ (published APK, sha `84c88140…`) on 2026-11-11: `active path …/patches/4` at the first start of the Patch 5 check below |
| 5 | `18547e6` (PR #11) | First-launch terms screen every install accepts once (versioned `TermsAcceptance`, between Home and the splash; startup prompts wait for it). Materials Advance switch on the payment screen and "Send materials money" on the job screen (hidden while the backend switch is off). Providers read "Only jobs paid through Help24 earn reviews" | Targeted app suites pass; full suite only the 3 known WSL-mirror failures. Published 2026-11-11 to stable with `--allow-asset-diffs` (same en.json and iconsax.ttf diffs as before; 0 icons added). Log ends "Published Patch 5!". Checked 2026-11-11 on the S20+ running the published APK (sha `84c88140…`): start 1 ran patches/4 and downloaded patch 5 (signature valid), start 2 `active path …/patches/5` showed "Before you start"; I agree opened Discover with the feed already loaded; start 3 went straight to Discover (handover at feed ready, +1649 ms), updater "No update". The payment screen's "Payment protection" row was not opened on the device |

## Shipped in 1.0.11 (2026-11-08)

Release commit `1b473b7`, tag `v1.0.11`: 84,776,447 bytes, sha256
`84c88140…9714` (matches GitHub), cert `48f1d72b…`, all three ABIs with the
engine, permissions identical to 1.0.10, `shorebird.yaml` bundled. Built with
`scripts/shorebird/release.sh` (Shorebird 1.6.138, **Flutter 3.44.9**, up from
3.44.4). Website `help24_website@eaf7b90` serves it. App code is the same as
1.0.10 with Patches 1 to 3. On the S20+ it installed over a test build as
1.0.11 (versionCode 12), stayed signed in, loaded Discover, Messages and
Profile, and the updater reported `release_version changed 1.0.10+11 ->
1.0.11+12` and checked the stable channel. Right after upload, GitHub's public
asset link answered 504 for several minutes while the API served the file;
it then redirected normally.

## Patches on 1.0.10 (all on stable)

A phone gets the latest patch at its first start after it is published, and
runs it from the next start. Checked on the S20+ running the published
v1.0.10 APK (sha `915baef5…`). A Windows arm64 test build has no Shorebird
engine and never receives patches, so never check a patch on one.

| Patch | Commit | Change | Verified |
|---|---|---|---|
| 1 | `9d6e1f9` | Discover pages 30 at a time; feed thumbnails decode at 384 px | Downloaded on one start, booted on the next; ranked `n=30` |
| 2 | `4f1e3d8` | Minimal UI: no divider lines; post detail reworked as type (from another session) | 1614 tests on a clean copy; on the phone, active path `patches/2`, and the post detail shows the redesign |
| 3 | `84f582a` | Feed cards load a small JPEG made at upload (`posts/<id>.thumb.jpg`, about 37 KB instead of about 190 KB) | 1622 tests; Shorebird reported no native or asset diffs; the phone check was pending when this was written |

The 49 photos from before Patch 3 were given thumbnails on 2026-11-08, with
the owner's approval (`mobile-app/tool/backfill_post_thumbnails.dart`: 9.3 MB
of photos, 1.8 MB of thumbnails, 0 failed). A re-run found nothing to do.

## Shipped in 1.0.10 (2026-11-07)

Release commit `fae8c20`, tag `v1.0.10`: 81,407,359 bytes, sha256
`915baef5…3edc` (matches GitHub), cert `48f1d72b…`, all three ABIs with the
engine, permissions identical to 1.0.9, `shorebird.yaml` bundled. Built with
`scripts/shorebird/release.sh` (Shorebird 1.6.138, Flutter 3.44.4). Website
`327f56d` serves it. `ops.min_version` not changed (owner's call).

On the S20+ it installed over the published 1.0.9 (Play Protect ALLOW) and
stayed signed in. The Shorebird updater checks app `e8c759a0…`, release
`1.0.10+11`, stable channel. Checks passed: Verify your identity opens (live
status); Offer → Babysitting shows "Care check needed" before the form;
Discover → All includes a job; Messages loads.

| Commit | Change | Why members need it | Verified |
|---|---|---|---|
| `9418f8e` | The approve screen says when an unanswered job **approves automatically** (`auto_approve_at`, migration 134) | Before, the client learned of the 48 h window only from the pushes | Unit and widget test (`test/auto_approve_test.dart`) |
| `46e0322` `a2e1d46` `441f77b` | **Verify your identity** (Profile → Business), the ID and Care check upload flow, a sheet as soon as a vetted category is picked, listing labels, verification notifications, plain copy (docs/provider-vetting.md) | Without it a provider in a vetted category is refused by the database with no way to verify | `flutter analyze` clean in branch code; `flutter test` 1609 passed (3 environmental); on the S20+ (provider-vetting.md § Rollout log). No document upload was exercised in production |
| `8f49bd8` | Shorebird app id | Patches without reinstalling | — |

### Patch 1 (stable, 2026-11-07)

`9d6e1f9`, the first patch: Discover pages 30 at a time, and feed thumbnails
decode at 384 px instead of the 1200 px upload (about 0.5 MB of memory each
instead of 5.8 MB). It was staged, then promoted to stable with the owner's
approval while the test phone was the only 1.0.10 install.

On the S20+: start 1 ran the release code, found Patch 1 and downloaded
617 KB. Start 2 verified its signature and booted it. The feed then
installed `posts=30` from a ranked `n=30` request, plus the patch's new
one-line fallback log. Every phone that installs 1.0.10 gets Patch 1 at its
first start and runs it from the second.

## Shipped in 1.0.9 (2026-11-04)

Release commit `367c367`, tag `v1.0.9`: 74,582,185 bytes, sha256
`47a1c71f…32ad` (matches GitHub), cert `48f1d72b…`, all three ABIs,
permissions identical to 1.0.8. On the S20+ it installed over 1.0.8 (Play
Protect ALLOW, still signed in); website `68b242e` serves it. `ops.min_version`
not changed.

| Commit | Change | Why members need it | Verified |
|---|---|---|---|
| `fbdb8d6` | Request alerts get their own icon and a **Send an offer** action | The alert says what to do | Before this audit |
| `68ec4eb` | Chat photos are typed by their bytes, not their file name | **Ordinary PNG photos (and HEIC) can never be sent in chat on 1.0.8** — permanent 415 `CONTENT_MISMATCH`, "Not sent" forever | Unit tests red→green; on a phone the stuck photo sent itself after the update |
| `d87dfc2` | An offer with no price reads "sent an offer", not "offered KES <budget>" | The job bar quoted a price the provider never named | Unit test red→green; on a phone |
| `2299157` | A message deleted for everyone leaves the conversation list preview | The deleted text stayed visible in both people's lists | On a phone (server preview + receiver's list) |
| `c40314c` | Back / Save / Delete on the post screen and the photo composer's Send are named for screen readers | TalkBack announced only "Button", including on Delete | Widget test red→green; content-desc on a phone |
| `5ba11f5` | A tap on a chat push that **starts** the app opens that chat | **On 1.0.8 every such tap — after a reboot, a swipe-away, or Android reclaiming the app — lands on Discover** | Contract test red→green; on a phone after a reboot/kill (see the audit report) |
| `6e901e6` | Discover **All** includes **jobs** (`FeedScope.all`) | Owner decision 2026-10-29: "All" should mean all; a search for "cleaner" missed a cleaning job | Unit tests; backend half already live — see below |
| `1268007` | **My Help24 card** (Profile → Business): card + QR + share; `help24.co.ke/p/<id>` opens the provider's profile (docs/provider-card.md) | Providers bring their own customers; 1.0.8 does not claim `/p/` links | Unit + widget tests; S20+ on the release APK: card renders, QR decodes from a screenshot to the right link, share sheet carries the PNG, warm and cold App Link open the profile after the launch hold, agent links still route |
| | Discover **All** (row above) | | Also seen on the S20+ release APK: the open Mtwapa Gardens job is in All |

### The one change with a server half

"Jobs in All" has two halves. The **backend** half (`typesForScope('all')`
includes `job`) deploys with the backend and is harmless to 1.0.8: that app
filters "All" to requests and offers on its own side, so it simply keeps
showing what it showed. Jobs appear under "All" only once the app half ships.
Never ship the app half against a backend without the server half — the
ranked feed and the fallback would then disagree, which is exactly what
`mobile-app/lib/utils/feed_scope.dart` exists to prevent.

## Before building the release

1. Re-run the full suite in WSL (`~/h24build/scripts/wsl-test.sh`). Known
   environmental failures: design_tokens_export ×2, trust_safety_test load.
2. On both test phones after installing over 1.0.8: send a PNG photo in a chat
   (it must deliver), open a chat whose offer has no price (no amount quoted),
   delete a message for everyone (the list shows "This message was deleted"),
   open Discover → All (jobs appear), TalkBack on a post screen (Back/Delete
   are named).
3. Decide whether to raise `ops.min_version` (App controls). The PNG fix is the
   strongest reason: on 1.0.8 those photos fail permanently.

## Open findings to consider for the same release

These are not fixed yet — each is in `docs/prelaunch-audit-2026-10-29.md`:

- **Single-device push purge** (`user_profile_service.dart`, "Step 2"): after
  every registration the app deletes the member's other Android tokens, so
  someone signed in on two phones gets pushes only on the last one to
  register. The backend already prunes dead tokens on send failure; removing
  Step 2 restores multi-device delivery.
- The live journey is not scoped to an account and survives sign-out.
- "Delete post?" promises the photos are deleted; the post is archived and its
  photo stays publicly served.
- The conversation list calls a queued message "Not sent".
- Accept (select provider) and Delete for everyone have no confirmation.
- Release builds log every feed post (`📦 Post:`).
