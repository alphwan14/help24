import { ConflictException, InternalServerErrorException } from '@nestjs/common';
import { fakeSupabase } from '../moderation/fake-supabase.testspec';
import { TransactionsService } from './transactions.service';

/**
 * Migration 151: one open (pending/paid) payment per post. Two pay requests
 * that race past initiatePayment's own check (a button tapped several times
 * on a slow network) must not become two M-Pesa prompts: the database refuses
 * the second insert, and the service answers it as the check would have.
 */
const input = { postId: 'p1', buyerUserId: 'u1', phone: '254700000000', amount: 1000, fee: 50, totalPaid: 1050 };

describe('TransactionsService.create', () => {
  it('maps the unique-index refusal to "a payment is already in progress"', async () => {
    const { supabase } = fakeSupabase(() => ({
      data: null,
      error: { code: '23505', message: 'duplicate key value violates unique constraint "transactions_one_open_per_post"' },
    }));
    const service = new TransactionsService(supabase as never);
    await expect(service.create(input)).rejects.toBeInstanceOf(ConflictException);
    await expect(service.create(input)).rejects.toThrow('A payment is already in progress for this service.');
  });

  it('any other failure is still a server error', async () => {
    const { supabase } = fakeSupabase(() => ({ data: null, error: { code: '08006', message: 'connection failure' } }));
    const service = new TransactionsService(supabase as never);
    await expect(service.create(input)).rejects.toBeInstanceOf(InternalServerErrorException);
  });

  it('returns the new row', async () => {
    const { supabase } = fakeSupabase(() => ({ data: { id: 'tx1', post_id: 'p1', status: 'pending' } }));
    const service = new TransactionsService(supabase as never);
    await expect(service.create(input)).resolves.toMatchObject({ id: 'tx1', status: 'pending' });
  });
});
