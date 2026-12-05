import { ServiceUnavailableException } from '@nestjs/common';
import { SupabaseService } from '../supabase/supabase.service';

/**
 * "Have these two finished a job together on Help24?" One answer, used for two
 * things: the repeat-job fee (fee.ts quoteFee) and who can be hired again
 * (jobs/hire-again.service.ts).
 *
 * A job counts once the customer approved it (or it approved itself) and the
 * money went, or is going, to the provider: the payment is `payout_pending` or
 * `released`. Paid but still held, refunded, failed or disputed jobs do not
 * count. How the job was made does not matter: a public request where the
 * customer picked the same fundi counts the same as a "Hire again".
 *
 * A read failure THROWS (503). Guessing "no" would charge a returning customer
 * the full fee after the screen showed the repeat price; guessing "yes" would
 * undercharge. The payment and the quote both fail instead, and say so.
 */
export const COMPLETED_PAYMENT_STATUSES = ['payout_pending', 'released'] as const;

export interface JobTogether {
  post_id: string;
  title: string;
  description: string | null;
  category: string;
  location: string;
  latitude: number | null;
  longitude: number | null;
  /** What the customer paid for the work last time (the job amount, no fee). */
  amount: number;
  paid_at: string;
}

/** How many of the pair's posts are looked at. A pair with more has plenty of history. */
const POSTS_SCANNED = 50;

export async function lastJobTogether(
  supabase: SupabaseService,
  clientId: string,
  providerId: string,
  opts: { excludePostId?: string } = {},
): Promise<JobTogether | null> {
  if (!clientId || !providerId || clientId === providerId) return null;

  const { data: posts, error: postsErr } = await supabase.client
    .from('posts')
    .select('id, title, description, category, location, latitude, longitude')
    .eq('author_user_id', clientId)
    .eq('selected_provider_id', providerId)
    .order('created_at', { ascending: false })
    .limit(POSTS_SCANNED);
  if (postsErr) throw new ServiceUnavailableException('Could not check your past jobs. Try again shortly.');

  const candidates = (posts ?? []).filter((p) => p.id !== opts.excludePostId);
  if (candidates.length === 0) return null;

  const { data: tx, error: txErr } = await supabase.client
    .from('transactions')
    .select('post_id, amount, created_at')
    .in('post_id', candidates.map((p) => p.id as string))
    .eq('buyer_user_id', clientId)
    .in('status', [...COMPLETED_PAYMENT_STATUSES])
    .order('created_at', { ascending: false })
    .limit(1)
    .maybeSingle();
  if (txErr) throw new ServiceUnavailableException('Could not check your past jobs. Try again shortly.');
  if (!tx) return null;

  const post = candidates.find((p) => p.id === tx.post_id);
  if (!post) return null;
  return {
    post_id: post.id as string,
    title: (post.title as string) ?? '',
    description: (post.description as string | null) ?? null,
    category: (post.category as string) ?? '',
    location: (post.location as string) ?? '',
    latitude: (post.latitude as number | null) ?? null,
    longitude: (post.longitude as number | null) ?? null,
    amount: Number(tx.amount),
    paid_at: tx.created_at as string,
  };
}
