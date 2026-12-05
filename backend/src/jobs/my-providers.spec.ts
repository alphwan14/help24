import { Logger } from '@nestjs/common';
import { Call, fakeSupabase } from '../moderation/fake-supabase.testspec';
import { NotificationsService } from '../notifications/notifications.service';
import { JobsService } from './jobs.service';
import { HireAgainService } from './hire-again.service';
import { HIRE_AGAIN_KEY } from './hire-again';

/**
 * My providers: people the customer finished paid jobs with (recent first,
 * counted, last job and price, a waiting request), then saved providers not
 * yet hired. Same "finished" rule as the repeat fee.
 */

const ME = 'u_me';
const KAMAU = 'u_kamau'; // hired twice, last in December
const ACHIENG = 'u_achieng'; // hired once, in November; also saved
const OTIENO = 'u_otieno'; // saved only
const GONE = 'u_gone'; // hired, account deleted

function build(opts: { labelsMissing?: boolean } = {}) {
  const { supabase, calls } = fakeSupabase((call: Call) => {
    const eq = (k: string, v: unknown) => call.ops.some(([op, a]) => op === 'eq' && a[0] === k && a[1] === v);
    if (call.table === 'posts' && eq('status', 'assigned')) {
      return {
        data: [
          // Waiting for Kamau: no application.
          { id: 'req-k', selected_provider_id: KAMAU, attributes: { [HIRE_AGAIN_KEY]: { provider_id: KAMAU, from_post_id: 'p1', asked_at: 'x' } } },
          // Achieng already said yes: not waiting.
          { id: 'req-a', selected_provider_id: ACHIENG, attributes: { [HIRE_AGAIN_KEY]: { provider_id: ACHIENG, from_post_id: 'p3', asked_at: 'x' } } },
        ],
      };
    }
    if (call.table === 'posts') {
      return {
        data: [
          { id: 'p1', title: 'Fix the sink', selected_provider_id: KAMAU },
          { id: 'p2', title: 'Fix the tap', selected_provider_id: KAMAU },
          { id: 'p3', title: 'Clean the house', selected_provider_id: ACHIENG },
          { id: 'p4', title: 'Paint', selected_provider_id: GONE },
          { id: 'p5', title: 'Refunded job', selected_provider_id: OTIENO },
        ],
      };
    }
    if (call.table === 'transactions') {
      // Only finished payments come back (the query filters by status); p5 was refunded.
      return {
        data: [
          { post_id: 'p2', amount: 1500, created_at: '2026-12-02T10:00:00Z' },
          { post_id: 'p1', amount: 1200, created_at: '2026-11-20T10:00:00Z' },
          { post_id: 'p3', amount: 2000, created_at: '2026-11-25T10:00:00Z' },
          { post_id: 'p4', amount: 800, created_at: '2026-11-01T10:00:00Z' },
        ],
      };
    }
    if (call.table === 'applications') return { data: [{ post_id: 'req-a', applicant_user_id: ACHIENG }] };
    if (call.table === 'saved_items') return { data: [{ item_id: OTIENO }, { item_id: ACHIENG }] };
    if (call.table === 'provider_labels') {
      if (opts.labelsMissing) return { error: { code: 'PGRST205', message: 'Could not find the table' } };
      if (call.ops.some(([op]) => op === 'upsert' || op === 'delete')) return { data: null };
      return { data: [{ provider_id: KAMAU, label: 'Kamau fundi wa maji' }] };
    }
    if (call.table === 'public_profiles') {
      return {
        data: [
          { id: KAMAU, name: 'Kamau', avatar_url: '', profession: 'Plumber' },
          { id: ACHIENG, name: 'Achieng', avatar_url: 'https://x/a.jpg', profession: 'Cleaner' },
          { id: OTIENO, name: 'Otieno', avatar_url: null, profession: null },
        ],
      };
    }
    return { data: null };
  });
  const service = new HireAgainService(
    supabase,
    { send: jest.fn() } as unknown as NotificationsService,
    { requireVettedProvider: jest.fn() } as unknown as JobsService,
  );
  return Object.assign(service, { calls });
}

beforeEach(() => {
  jest.spyOn(Logger.prototype, 'warn').mockImplementation(() => undefined);
});
afterEach(() => jest.restoreAllMocks());

describe('HireAgainService.myProviders', () => {
  it('lists hired providers most recent first, counted, with the last job and any waiting request', async () => {
    const out = await build().myProviders(ME);
    expect(out.hired.map((h) => h.provider_id)).toEqual([KAMAU, ACHIENG]);
    expect(out.hired[0]).toMatchObject({
      name: 'Kamau',
      profession: 'Plumber',
      avatar_url: null,
      jobs_together: 2,
      last_job: { post_id: 'p2', title: 'Fix the tap', amount: 1500 },
      pending_post_id: 'req-k',
    });
    // Achieng accepted her request, so nothing is waiting on her.
    expect(out.hired[1]).toMatchObject({ jobs_together: 1, pending_post_id: null });
  });

  it('leaves out a provider who is no longer on Help24', async () => {
    const out = await build().myProviders(ME);
    expect(out.hired.some((h) => h.provider_id === GONE)).toBe(false);
  });

  it('lists saved providers not already hired, and only once', async () => {
    const out = await build().myProviders(ME);
    expect(out.saved).toEqual([{ provider_id: OTIENO, name: 'Otieno', avatar_url: null, profession: null }]);
  });

  it('returns the customer\'s private label beside the real name', async () => {
    const out = await build().myProviders(ME);
    expect(out.hired[0]).toMatchObject({ name: 'Kamau', label: 'Kamau fundi wa maji' });
    expect(out.hired[1].label).toBeUndefined();
  });

  it('still lists everyone before migration 149 is applied', async () => {
    const out = await build({ labelsMissing: true }).myProviders(ME);
    expect(out.hired).toHaveLength(2);
    expect(out.hired[0].label).toBeUndefined();
  });
});

describe('HireAgainService.setLabel', () => {
  const writes = (s: ReturnType<typeof build>, op: string) =>
    s.calls.filter((c) => c.table === 'provider_labels' && c.ops.some(([o]) => o === op));

  it('saves a tidied label for the caller only', async () => {
    const s = build();
    await expect(s.setLabel(ME, KAMAU, '  Kamau   fundi wa maji ')).resolves.toEqual({ label: 'Kamau fundi wa maji' });
    const row = writes(s, 'upsert')[0].ops.find(([o]) => o === 'upsert')![1][0];
    expect(row).toMatchObject({ user_id: ME, provider_id: KAMAU, label: 'Kamau fundi wa maji' });
  });

  it('an empty label clears it', async () => {
    const s = build();
    await expect(s.setLabel(ME, KAMAU, '   ')).resolves.toEqual({ label: null });
    expect(writes(s, 'delete')).toHaveLength(1);
    expect(writes(s, 'upsert')).toHaveLength(0);
  });

  it('refuses a label that is too long, or for yourself', async () => {
    await expect(build().setLabel(ME, KAMAU, 'x'.repeat(61))).rejects.toMatchObject({ status: 400 });
    await expect(build().setLabel(ME, ME, 'me')).rejects.toMatchObject({ status: 400 });
  });
});
