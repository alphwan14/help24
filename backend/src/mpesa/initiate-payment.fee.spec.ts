import { Logger } from '@nestjs/common';
import { Call, fakeSupabase } from '../moderation/fake-supabase.testspec';
import { MpesaService } from './mpesa.service';
import { HIRE_AGAIN_KEY } from '../jobs/hire-again';

/**
 * What initiatePayment charges, and when it refuses before any M-Pesa prompt:
 * - a repeat job with the same provider pays the repeat fee (3%, max 500), not 5%;
 * - a Hire again request is not payable until the provider says yes;
 * - a total that no longer matches what the screen showed stops the payment.
 * The quote endpoint answers with the same numbers.
 */

const CLIENT = 'u_client';
const PROVIDER = 'u_provider';
const POST = 'post-new';

function build(world: { price?: number; repeat?: boolean; hireAgain?: boolean; accepted?: boolean }) {
  const { supabase } = fakeSupabase((call: Call) => {
    const eq = (k: string, v: unknown) => call.ops.some(([op, a]) => op === 'eq' && a[0] === k && a[1] === v);
    if (call.table === 'posts') {
      if (eq('author_user_id', CLIENT)) {
        // lastJobTogether: the pair's posts.
        return { data: world.repeat ? [{ id: 'post-old', title: 'Old', category: 'Plumbing', location: 'X' }] : [] };
      }
      return {
        data: {
          id: POST,
          price: world.price ?? 2_500,
          author_user_id: CLIENT,
          selected_provider_id: PROVIDER,
          status: 'assigned',
          attributes: world.hireAgain
            ? { [HIRE_AGAIN_KEY]: { provider_id: PROVIDER, from_post_id: 'post-old', asked_at: 'x' } }
            : {},
        },
      };
    }
    if (call.table === 'applications') return { data: world.accepted ? { id: 'app-1' } : null };
    if (call.table === 'transactions') {
      if (eq('buyer_user_id', CLIENT)) {
        return { data: world.repeat ? { post_id: 'post-old', amount: 2_000, created_at: '2026-11-01T00:00:00Z' } : null };
      }
      return { data: null }; // no payment in progress on this post
    }
    if (call.table === 'users') return { data: { phone_number: '0712345678' } };
    return { data: null };
  });
  const created: Array<Record<string, unknown>> = [];
  const transactions = {
    create: jest.fn(async (row: Record<string, unknown>) => {
      created.push(row);
      return { id: 'tx-1' };
    }),
    update: jest.fn(async () => undefined),
  };
  const daraja = { stkPush: jest.fn(async () => ({ checkoutRequestId: 'ws_CO_1', customerMessage: 'ok' })) };
  const service = new MpesaService(
    daraja as any,
    transactions as any,
    supabase,
    {} as any,
    { emit: jest.fn(async () => undefined), emitOrThrow: jest.fn(async () => undefined) } as any,
    { buildSnapshot: jest.fn(async () => null) } as any,
    {} as any,
    { assertEligible: jest.fn(), createForTransaction: jest.fn() } as any,
  );
  return { service, created, daraja };
}

beforeEach(() => {
  jest.spyOn(Logger.prototype, 'log').mockImplementation(() => undefined);
  jest.spyOn(Logger.prototype, 'warn').mockImplementation(() => undefined);
  jest.spyOn(Logger.prototype, 'error').mockImplementation(() => undefined);
});
afterEach(() => jest.restoreAllMocks());

const pay = (extra: Record<string, unknown> = {}) => ({ post_id: POST, buyer_user_id: CLIENT, ...extra });

describe('initiatePayment: the fee', () => {
  it('a first job with this provider pays 5%', async () => {
    const { service, created, daraja } = build({ repeat: false });
    await service.initiatePayment(pay()).catch(() => undefined);
    expect(created[0]).toMatchObject({ amount: 2_500, fee: 125, totalPaid: 2_625 });
    expect(daraja.stkPush).toHaveBeenCalledWith(expect.objectContaining({ amount: 2_625 }));
  });

  it('a repeat job pays the lower repeat fee (3%, max KES 500)', async () => {
    const { service, created, daraja } = build({ repeat: true });
    await service.initiatePayment(pay()).catch(() => undefined);
    expect(created[0]).toMatchObject({ amount: 2_500, fee: 75, totalPaid: 2_575 });
    expect(daraja.stkPush).toHaveBeenCalledWith(expect.objectContaining({ amount: 2_575 }));
  });

  it('the quote shows exactly what will be charged', async () => {
    await expect(build({ repeat: true }).service.quote(POST, CLIENT)).resolves.toEqual({
      job_amount: 2_500, fee: 75, total: 2_575, fee_basis: 'repeat', standard_fee: 125, awaiting_provider: false,
    });
    await expect(build({ repeat: false }).service.quote(POST, CLIENT)).resolves.toMatchObject({
      fee: 125, total: 2_625, fee_basis: 'standard',
    });
  });

  it('only the customer who posted the job gets a quote', async () => {
    await expect(build({}).service.quote(POST, 'u_stranger')).rejects.toMatchObject({ status: 403 });
  });

  it('stops before any prompt when the total is not what the screen showed', async () => {
    const { service, created, daraja } = build({ repeat: true });
    await expect(service.initiatePayment(pay({ expected_total: 2_625 }))).rejects.toThrow(/PRICE_CHANGED/);
    expect(created).toHaveLength(0);
    expect(daraja.stkPush).not.toHaveBeenCalled();
  });

  it('goes ahead when the total matches', async () => {
    const { service, daraja } = build({ repeat: true });
    await service.initiatePayment(pay({ expected_total: 2_575 })).catch(() => undefined);
    expect(daraja.stkPush).toHaveBeenCalled();
  });
});

describe('initiatePayment: Hire again', () => {
  it('refuses until the provider has accepted, and sends no prompt', async () => {
    const { service, created, daraja } = build({ hireAgain: true, accepted: false, repeat: true });
    await expect(service.initiatePayment(pay())).rejects.toThrow(/PROVIDER_NOT_ACCEPTED/);
    expect(created).toHaveLength(0);
    expect(daraja.stkPush).not.toHaveBeenCalled();
    await expect(build({ hireAgain: true, accepted: false }).service.quote(POST, CLIENT)).resolves.toMatchObject({
      awaiting_provider: true,
    });
  });

  it('is payable once they have, at the repeat fee', async () => {
    const { service, created } = build({ hireAgain: true, accepted: true, repeat: true });
    await service.initiatePayment(pay()).catch(() => undefined);
    expect(created[0]).toMatchObject({ fee: 75, totalPaid: 2_575 });
  });
});
