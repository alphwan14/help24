import { Logger } from '@nestjs/common';
import { Call, fakeSupabase, opArgs } from '../moderation/fake-supabase.testspec';
import { NotificationsService } from '../notifications/notifications.service';
import { JobsService } from './jobs.service';
import { HireAgainService } from './hire-again.service';
import { HIRE_AGAIN_KEY } from './hire-again';

/**
 * Hire again: a new job straight to a provider the customer finished a paid
 * job with. The provider must say yes before it is payable, a "no" never
 * counts against them, and the recipient always comes from the customer's own
 * past job, never from what the caller typed.
 */

const CLIENT = 'u_client';
const PROVIDER = 'u_provider';
const FROM = '11111111-1111-4111-8111-111111111111';
const NEW_POST = '22222222-2222-4222-8222-222222222222';

interface World {
  /** The pair has a finished, paid job together. */
  finished?: boolean;
  /** A request from this customer to this provider is still waiting. */
  pending?: boolean;
  /** The request being accepted or closed. */
  request?: Record<string, unknown> | null;
  /** The provider already applied (said yes) on the request. */
  accepted?: boolean;
  /** A payment exists on the request. */
  paid?: boolean;
}

const has = (call: Call, op: string, ...args: unknown[]) =>
  call.ops.some(([o, a]) => o === op && args.every((x, i) => a[i] === x));

function build(world: World) {
  const { supabase, calls } = fakeSupabase((call: Call) => {
    const writes = call.ops.some(([op]) => op === 'insert' || op === 'update');
    if (call.table === 'posts') {
      if (writes && call.ops.some(([op]) => op === 'insert')) return { data: { id: NEW_POST } };
      if (writes) return { data: [{ id: (world.request?.id as string) ?? NEW_POST }] };
      // The pending-request lookup: assigned posts carrying the marker.
      if (has(call, 'eq', 'status', 'assigned') && has(call, 'eq', 'author_user_id', CLIENT)) {
        return {
          data: world.pending
            ? [{ id: 'pending-1', attributes: { [HIRE_AGAIN_KEY]: { provider_id: PROVIDER, from_post_id: FROM, asked_at: 'x' } } }]
            : [],
        };
      }
      // lastJobTogether: the pair's posts.
      if (has(call, 'eq', 'selected_provider_id', PROVIDER) && has(call, 'eq', 'author_user_id', CLIENT)) {
        return { data: [{ id: FROM, title: 'Fix the sink', description: 'Kitchen', category: 'Plumbing', location: 'Kilimani', latitude: null, longitude: null }] };
      }
      // A single post by id.
      if (has(call, 'eq', 'id', FROM)) {
        return { data: { id: FROM, author_user_id: CLIENT, selected_provider_id: PROVIDER, category: 'Plumbing', location: 'Kilimani', latitude: -1.29, longitude: 36.78 } };
      }
      return { data: world.request ?? null };
    }
    if (call.table === 'transactions') {
      if (has(call, 'eq', 'buyer_user_id', CLIENT)) {
        return { data: world.finished ? { post_id: FROM, amount: 2500, created_at: '2026-11-20T10:00:00Z' } : null };
      }
      return { data: world.paid ? { id: 'tx-1' } : null };
    }
    if (call.table === 'applications') {
      if (writes) return { data: null };
      return { data: world.accepted ? { id: 'app-1' } : null };
    }
    if (call.table === 'users') return { data: { name: has(call, 'eq', 'id', CLIENT) ? 'Wanjiku' : 'Kamau' } };
    if (call.table === 'chats') return { data: writes ? { id: 'chat-1' } : null };
    if (call.rpc === 'vetting_tier_for_category') return { data: null };
    return { data: null };
  });
  const send = jest.fn().mockResolvedValue(undefined);
  const jobs = { requireVettedProvider: jest.fn().mockResolvedValue(undefined) } as unknown as JobsService;
  const service = new HireAgainService(supabase, { send } as unknown as NotificationsService, jobs);
  const writesTo = (table: string, op: 'insert' | 'update') =>
    calls.filter((c) => c.table === table && c.ops.some(([o]) => o === op));
  return { service, send, jobs, writesTo };
}

const request = {
  client_user_id: CLIENT,
  from_post_id: FROM,
  title: 'Fix the bathroom tap',
  description: 'Same house as last time',
  price: 2500,
  urgency: 'soon' as const,
};

function waitingRequest(extra: Record<string, unknown> = {}) {
  return {
    id: NEW_POST,
    title: 'Fix the bathroom tap',
    price: 2500,
    category: 'Plumbing',
    status: 'assigned',
    author_user_id: CLIENT,
    selected_provider_id: PROVIDER,
    attributes: { [HIRE_AGAIN_KEY]: { provider_id: PROVIDER, from_post_id: FROM, asked_at: '2026-12-05T08:00:00Z' } },
    ...extra,
  };
}

beforeEach(() => {
  jest.spyOn(Logger.prototype, 'log').mockImplementation(() => undefined);
  jest.spyOn(Logger.prototype, 'warn').mockImplementation(() => undefined);
  jest.spyOn(Logger.prototype, 'error').mockImplementation(() => undefined);
});
afterEach(() => jest.restoreAllMocks());

describe('HireAgainService.request', () => {
  it('sends the job to the provider of the customer\'s own past job, already assigned, out of every feed', async () => {
    const { service, send, writesTo } = build({ finished: true });
    await expect(service.request(request)).resolves.toEqual({ post_id: NEW_POST, chat_id: 'chat-1' });

    const insert = opArgs(writesTo('posts', 'insert')[0], 'insert')?.[0] as Record<string, unknown>;
    expect(insert).toMatchObject({
      type: 'request',
      status: 'assigned',
      selected_provider_id: PROVIDER,
      author_user_id: CLIENT,
      category: 'Plumbing',
      location: 'Kilimani',
      price: 2500,
    });
    expect((insert.attributes as Record<string, Record<string, unknown>>)[HIRE_AGAIN_KEY]).toMatchObject({
      provider_id: PROVIDER,
      from_post_id: FROM,
    });
    expect(send).toHaveBeenCalledWith(
      expect.objectContaining({ userId: PROVIDER, type: 'hire_again_requested', data: { post_id: NEW_POST, chat_id: 'chat-1' } }),
    );
  });

  it('refuses until a job together is finished and paid, and writes nothing', async () => {
    const { service, send, writesTo } = build({ finished: false });
    await expect(service.request(request)).rejects.toThrow(/HIRE_AGAIN_NOT_YET/);
    expect(writesTo('posts', 'insert')).toHaveLength(0);
    expect(send).not.toHaveBeenCalled();
  });

  it('refuses a second request while one is still waiting for an answer', async () => {
    const { service, writesTo } = build({ finished: true, pending: true, accepted: false });
    await expect(service.request(request)).rejects.toThrow(/HIRE_AGAIN_PENDING/);
    expect(writesTo('posts', 'insert')).toHaveLength(0);
  });

  it('still checks the provider holds any verification the work needs today', async () => {
    const { service, jobs } = build({ finished: true });
    await service.request(request);
    expect(jobs.requireVettedProvider).toHaveBeenCalledWith(PROVIDER, 'Plumbing');
  });
});

describe('HireAgainService.accept', () => {
  it('records the provider\'s yes as their application, which makes the job payable', async () => {
    const { service, send, writesTo } = build({ request: waitingRequest(), accepted: false });
    await expect(service.accept(NEW_POST, PROVIDER)).resolves.toEqual({ accepted: true, price: 2500 });
    const app = opArgs(writesTo('applications', 'insert')[0], 'insert')?.[0];
    expect(app).toMatchObject({ post_id: NEW_POST, applicant_user_id: PROVIDER, proposed_price: 2500 });
    expect(send).toHaveBeenCalledWith(expect.objectContaining({ userId: CLIENT, type: 'hire_again_accepted' }));
  });

  it('takes the provider\'s own price when they give one', async () => {
    const { service, writesTo } = build({ request: waitingRequest(), accepted: false });
    await expect(service.accept(NEW_POST, PROVIDER, 3000)).resolves.toEqual({ accepted: true, price: 3000 });
    expect(opArgs(writesTo('posts', 'update')[0], 'update')?.[0]).toEqual({ price: 3000 });
  });

  it('is idempotent: a second tap writes nothing more', async () => {
    const { service, writesTo, send } = build({ request: waitingRequest(), accepted: true });
    await expect(service.accept(NEW_POST, PROVIDER)).resolves.toEqual({ accepted: true, price: 2500 });
    expect(writesTo('applications', 'insert')).toHaveLength(0);
    expect(send).not.toHaveBeenCalled();
  });

  it('only the provider it was sent to can accept', async () => {
    const { service, writesTo } = build({ request: waitingRequest() });
    await expect(service.accept(NEW_POST, 'u_someone_else')).rejects.toMatchObject({ status: 403 });
    expect(writesTo('applications', 'insert')).toHaveLength(0);
  });

  it('cannot accept a request that was withdrawn', async () => {
    const withdrawn = waitingRequest({
      status: 'cancelled',
      selected_provider_id: null,
      attributes: { [HIRE_AGAIN_KEY]: { provider_id: PROVIDER, from_post_id: FROM, asked_at: 'x', closed: 'withdrawn' } },
    });
    const { service } = build({ request: withdrawn });
    await expect(service.accept(NEW_POST, PROVIDER)).rejects.toMatchObject({ status: 409 });
    await expect(service.accept(NEW_POST, PROVIDER)).rejects.toThrow(/withdrew/);
  });
});

describe('HireAgainService.close', () => {
  it('a provider\'s decline cancels the job and takes them off it, so it never counts against them', async () => {
    const { service, send, writesTo } = build({ request: waitingRequest() });
    await expect(service.close(NEW_POST, PROVIDER)).resolves.toEqual({ closed: 'declined' });
    const update = opArgs(writesTo('posts', 'update')[0], 'update')?.[0] as Record<string, unknown>;
    expect(update).toMatchObject({ status: 'cancelled', selected_provider_id: null });
    expect((update.attributes as Record<string, Record<string, unknown>>)[HIRE_AGAIN_KEY]).toMatchObject({ closed: 'declined' });
    expect(send).toHaveBeenCalledWith(expect.objectContaining({ userId: CLIENT, type: 'hire_again_declined' }));
  });

  it('the customer can withdraw, and the provider is told', async () => {
    const { service, send } = build({ request: waitingRequest() });
    await expect(service.close(NEW_POST, CLIENT)).resolves.toEqual({ closed: 'withdrawn' });
    expect(send).toHaveBeenCalledWith(expect.objectContaining({ userId: PROVIDER, type: 'hire_again_withdrawn' }));
  });

  it('refuses once the job has been paid for', async () => {
    const { service, writesTo } = build({ request: waitingRequest(), paid: true });
    await expect(service.close(NEW_POST, CLIENT)).rejects.toThrow(/HIRE_AGAIN_PAID/);
    expect(writesTo('posts', 'update')).toHaveLength(0);
  });

  it('nobody else can close it', async () => {
    const { service } = build({ request: waitingRequest() });
    await expect(service.close(NEW_POST, 'u_stranger')).rejects.toMatchObject({ status: 403 });
  });
});

describe('HireAgainService.options', () => {
  it('offers the last finished job and its price to fill the form', async () => {
    const { service } = build({ finished: true });
    const out = await service.options(CLIENT, PROVIDER);
    expect(out.available).toBe(true);
    expect(out.last_job).toMatchObject({ post_id: FROM, title: 'Fix the sink', amount: 2500, provider_name: 'Kamau' });
    expect(out.pending_post_id).toBeNull();
  });

  it('offers nothing to a pair with no finished job', async () => {
    const { service } = build({ finished: false });
    await expect(service.options(CLIENT, PROVIDER)).resolves.toEqual({ available: false, last_job: null, pending_post_id: null });
  });
});
