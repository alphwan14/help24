import { ConflictException, Injectable, InternalServerErrorException } from '@nestjs/common';
import { SupabaseService } from '../supabase/supabase.service';

export interface Transaction {
  id: string;
  post_id: string;
  buyer_user_id: string;
  phone: string;
  amount: number;
  fee: number;
  total_paid: number;
  status: string;
  checkout_request_id: string | null;
  conversation_id: string | null;
  originator_conversation_id: string | null;
  mpesa_receipt: string | null;
  failure_reason: string | null;
  created_at: string;
}

@Injectable()
export class TransactionsService {
  constructor(private readonly supabase: SupabaseService) {}

  async create(data: {
    postId: string;
    buyerUserId: string;
    phone: string;
    amount: number;
    fee: number;
    totalPaid: number;
  }): Promise<Transaction> {
    const { data: tx, error } = await this.supabase.client
      .from('transactions')
      .insert({
        post_id: data.postId,
        buyer_user_id: data.buyerUserId,
        phone: data.phone,
        amount: data.amount,
        fee: data.fee,
        total_paid: data.totalPaid,
        status: 'pending',
      })
      .select()
      .single();

    // Migration 151: one open (pending/paid) payment per post. Two pay
    // requests racing past initiatePayment's existing check land here; the
    // second is refused exactly as the check would have refused it.
    if (error?.code === '23505') {
      throw new ConflictException('A payment is already in progress for this service.');
    }
    if (error || !tx) {
      throw new InternalServerErrorException(
        `Failed to create transaction: ${error?.message}`,
      );
    }
    return tx as Transaction;
  }

  async findByCheckoutRequestId(checkoutRequestId: string): Promise<Transaction | null> {
    const { data, error } = await this.supabase.client
      .from('transactions')
      .select('*')
      .eq('checkout_request_id', checkoutRequestId)
      .single();

    if (error) return null;
    return data as Transaction;
  }

  async findByConversationId(conversationId: string): Promise<Transaction | null> {
    const { data, error } = await this.supabase.client
      .from('transactions')
      .select('*')
      .eq('conversation_id', conversationId)
      .single();

    if (error) return null;
    return data as Transaction;
  }

  async findByOriginatorConversationId(id: string): Promise<Transaction | null> {
    const { data, error } = await this.supabase.client
      .from('transactions')
      .select('*')
      .eq('originator_conversation_id', id)
      .single();

    if (error) return null;
    return data as Transaction;
  }

  async findLatestByPostId(postId: string): Promise<Transaction | null> {
    const { data, error } = await this.supabase.client
      .from('transactions')
      .select('*')
      .eq('post_id', postId)
      .order('created_at', { ascending: false })
      .limit(1)
      .single();

    if (error) return null;
    return data as Transaction;
  }

  /**
   * Compare-and-set: move transaction [id] to [to] only if its status is still
   * one of [from]. Returns true when THIS caller made the move.
   *
   * The money path's only defence against two writers deciding at once — a
   * payout starting while a dispute freezes the same payment. Read-then-write
   * cannot be that defence: both sides read 'paid', and the later write wins
   * whatever it says. One conditional UPDATE is decided by Postgres, row by row,
   * so exactly one of them gets the row back.
   */
  async claimStatus(
    id: string,
    from: string[],
    to: string,
    extra: Record<string, unknown> = {},
  ): Promise<boolean> {
    const { data, error } = await this.supabase.client
      .from('transactions')
      .update({ ...extra, status: to })
      .eq('id', id)
      .in('status', from)
      .select('id');

    if (error) {
      throw new InternalServerErrorException(
        `Failed to claim transaction ${id} (${from.join('|')} → ${to}): ${error.message}`,
      );
    }
    return (data?.length ?? 0) > 0;
  }

  async update(id: string, data: Record<string, unknown>): Promise<void> {
    const { error } = await this.supabase.client
      .from('transactions')
      .update(data)
      .eq('id', id);

    if (error) {
      throw new InternalServerErrorException(
        `Failed to update transaction ${id}: ${error.message}`,
      );
    }
  }
}
