import { Logger } from '@nestjs/common';
import { EventsService } from '../events/events.service';
import { Call, fakeSupabase, opArgs } from '../moderation/fake-supabase.testspec';
import { NotificationsService } from '../notifications/notifications.service';
import { JobsService, UNASSIGNED_BEFORE_PAYMENT_KEY } from './jobs.service';
import { HIRE_AGAIN_KEY } from './hire-again';

/**
 * Deleting a Hire again request before anyone paid is a withdrawal: the
 * provider comes off the post, so the cancelled post never counts against
 * their completion rate. Found on the S20+ test, 2026-12-05: the delete path
 * left them on it. Other jobs keep today's behaviour.
 */
function build(attributes: Record<string, unknown>) {
  const { supabase, calls } = fakeSupabase((call: Call) => {
    if (call.table === 'posts' && call.ops.some(([op]) => op === 'update')) return { data: null };
    if (call.table === 'posts') {
      return {
        data: { id: 'p1', author_user_id: 'u_client', selected_provider_id: 'u_provider', status: 'assigned', archived_at: null, attributes },
      };
    }
    if (call.table === 'disputes') return { data: [] };
    return { data: null };
  });
  const send = jest.fn().mockResolvedValue(undefined);
  const service = new JobsService(
    supabase,
    { send } as unknown as NotificationsService,
    { emit: jest.fn().mockResolvedValue(undefined) } as unknown as EventsService,
  );
  const update = () =>
    opArgs(calls.find((c) => c.table === 'posts' && c.ops.some(([op]) => op === 'update')), 'update')?.[0] as Record<string, unknown>;
  return { service, update, send };
}

beforeEach(() => {
  jest.spyOn(Logger.prototype, 'log').mockImplementation(() => undefined);
  jest.spyOn(Logger.prototype, 'warn').mockImplementation(() => undefined);
});
afterEach(() => jest.restoreAllMocks());

describe('JobsService.archivePost and Hire again', () => {
  it('takes the provider off a deleted Hire again request and marks it withdrawn', async () => {
    const marker = { provider_id: 'u_provider', from_post_id: 'p0', asked_at: 'x' };
    const { service, update, send } = build({ [HIRE_AGAIN_KEY]: marker });
    await expect(service.archivePost('p1', 'u_client')).resolves.toMatchObject({ status: 'cancelled' });
    expect(update()).toMatchObject({ status: 'cancelled', selected_provider_id: null });
    expect((update().attributes as Record<string, Record<string, unknown>>)[HIRE_AGAIN_KEY]).toMatchObject({ closed: 'withdrawn' });
    // The provider is still told, with a notification that opens the job.
    expect(send).toHaveBeenCalledWith(expect.objectContaining({ userId: 'u_provider', type: 'hire_again_withdrawn' }));
  });

  it('any job deleted before payment takes the provider off too, keeping who it was', async () => {
    // Owner decision 2026-12-05: a customer cancelling is not the provider's
    // doing, so it must not count against their completion rate.
    const { service, update, send } = build({ _when: 'today' });
    await service.archivePost('p1', 'u_client');
    expect(send).toHaveBeenCalledWith(expect.objectContaining({ userId: 'u_provider', type: 'job_cancelled' }));
    expect(update()).toMatchObject({ status: 'cancelled', selected_provider_id: null });
    const attrs = update().attributes as Record<string, Record<string, unknown> | string>;
    expect(attrs._when).toBe('today'); // the post's own answers are kept
    expect(attrs[UNASSIGNED_BEFORE_PAYMENT_KEY]).toMatchObject({ provider_id: 'u_provider' });
  });
});
