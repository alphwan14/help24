import {
  BadRequestException,
  ConflictException,
  ForbiddenException,
  Injectable,
  InternalServerErrorException,
  Logger,
  NotFoundException,
  ServiceUnavailableException,
} from '@nestjs/common';
import { SupabaseService } from '../supabase/supabase.service';
import { NotificationsService } from '../notifications/notifications.service';
import { JobsService } from './jobs.service';
import { COMPLETED_PAYMENT_STATUSES, JobTogether, lastJobTogether } from '../mpesa/repeat-hire';
import { isMissingTable } from '../mpesa/advance';
import {
  HIRE_AGAIN_KEY,
  HIRE_AGAIN_LIMITS,
  HIRE_AGAIN_URGENCIES,
  HireAgainClosed,
  HireAgainMarker,
  HireAgainState,
  HireAgainUrgency,
  PROVIDER_LABEL_MAX,
  hireAgainState,
  readHireAgainMarker,
} from './hire-again';

/** How many of a customer's jobs My providers looks through. */
const MY_PROVIDERS_POSTS_SCANNED = 300;

export interface MyProvider {
  provider_id: string;
  name: string | null;
  avatar_url: string | null;
  profession: string | null;
  /** The customer's own private label (migration 149); shown beside name, never instead. */
  label?: string | null;
}

/** Transaction states that mean money is on its way in or already held. */
const LIVE_PAYMENT_STATUSES = ['pending', 'paid', 'payout_pending', 'released', 'disputed'];

export interface HireAgainRequestInput {
  client_user_id: string;
  from_post_id: string;
  title: string;
  description?: string;
  price: number;
  urgency: HireAgainUrgency;
}

/**
 * Hire again, one tap from a finished job: a new job sent straight to the same
 * provider, who accepts or declines; then the normal escrow flow. See
 * hire-again.ts for the shape and why it needs no new table.
 *
 * Only pairs who already FINISHED a paid job together (repeat-hire.ts) can use
 * it. That keeps it what it says, and stops it becoming a way to drop jobs
 * into strangers' work lists.
 */
@Injectable()
export class HireAgainService {
  private readonly logger = new Logger(HireAgainService.name);

  constructor(
    private readonly supabase: SupabaseService,
    private readonly notifications: NotificationsService,
    private readonly jobs: JobsService,
  ) {}

  // ── Can I hire them again? ─────────────────────────────────────────────────

  /**
   * What the app needs to show "Hire again" for a provider: the last finished
   * job together (title, place and last price, to fill the form), and any
   * request already waiting for their answer.
   */
  async options(clientId: string, providerId: string): Promise<{
    available: boolean;
    last_job: (Omit<JobTogether, 'latitude' | 'longitude'> & { provider_name: string | null }) | null;
    pending_post_id: string | null;
  }> {
    if (!clientId || !providerId) throw new BadRequestException('user_id and provider_id are required.');
    if (clientId === providerId) return { available: false, last_job: null, pending_post_id: null };

    const last = await lastJobTogether(this.supabase, clientId, providerId);
    if (!last) return { available: false, last_job: null, pending_post_id: null };

    const [providerName, pending] = await Promise.all([
      this.nameOf(providerId),
      this.pendingRequest(clientId, providerId),
    ]);
    // Gone from Help24: nobody to send it to.
    if (providerName === undefined) return { available: false, last_job: null, pending_post_id: null };
    const { latitude: _lat, longitude: _lng, ...shown } = last;
    return {
      available: true,
      last_job: { ...shown, provider_name: providerName || null },
      pending_post_id: pending,
    };
  }

  // ── My providers ───────────────────────────────────────────────────────────

  /**
   * The customer's people: every provider they finished a paid job with
   * (most recent first, with how many jobs, the last one and its price, and
   * any request still waiting), then the providers they saved but have not
   * hired yet. The in-app version of the fundi's number saved in a phone.
   *
   * "Finished" is the same rule as the repeat fee (repeat-hire.ts): a
   * `payout_pending` or `released` payment by this customer.
   */
  async myProviders(clientId: string): Promise<{
    hired: Array<MyProvider & {
      jobs_together: number;
      last_job: { post_id: string; title: string; amount: number; paid_at: string };
      pending_post_id: string | null;
    }>;
    saved: MyProvider[];
  }> {
    if (!clientId) throw new BadRequestException('user_id is required.');

    const { data: posts, error: postsErr } = await this.supabase.client
      .from('posts')
      .select('id, title, selected_provider_id')
      .eq('author_user_id', clientId)
      .not('selected_provider_id', 'is', null)
      .order('created_at', { ascending: false })
      .limit(MY_PROVIDERS_POSTS_SCANNED);
    if (postsErr) throw new ServiceUnavailableException('Could not load your providers. Try again shortly.');
    const postById = new Map((posts ?? []).map((p) => [p.id as string, p]));

    // Finished jobs, newest first, grouped by provider.
    const hiredById = new Map<string, { count: number; last: { post_id: string; title: string; amount: number; paid_at: string } }>();
    if (postById.size > 0) {
      const { data: txs, error: txErr } = await this.supabase.client
        .from('transactions')
        .select('post_id, amount, created_at')
        .in('post_id', [...postById.keys()])
        .eq('buyer_user_id', clientId)
        .in('status', [...COMPLETED_PAYMENT_STATUSES])
        .order('created_at', { ascending: false });
      if (txErr) throw new ServiceUnavailableException('Could not load your providers. Try again shortly.');
      for (const tx of txs ?? []) {
        const post = postById.get(tx.post_id as string);
        const providerId = (post?.selected_provider_id as string | null) ?? '';
        if (!post || !providerId || providerId === clientId) continue;
        const seen = hiredById.get(providerId);
        if (seen) {
          seen.count += 1;
        } else {
          hiredById.set(providerId, {
            count: 1,
            last: { post_id: post.id as string, title: (post.title as string) ?? '', amount: Number(tx.amount), paid_at: tx.created_at as string },
          });
        }
      }
    }

    // Requests still waiting for an answer, per provider.
    const pendingByProvider = new Map<string, string>();
    const { data: open, error: openErr } = await this.supabase.client
      .from('posts')
      .select('id, attributes, selected_provider_id')
      .eq('author_user_id', clientId)
      .eq('status', 'assigned')
      .not(`attributes->${HIRE_AGAIN_KEY}`, 'is', null)
      .limit(50);
    if (openErr) throw new ServiceUnavailableException('Could not load your providers. Try again shortly.');
    const waiting = (open ?? []).filter((p) => {
      const m = readHireAgainMarker(p.attributes);
      return m && !m.closed;
    });
    if (waiting.length > 0) {
      const { data: apps, error: appsErr } = await this.supabase.client
        .from('applications')
        .select('post_id, applicant_user_id')
        .in('post_id', waiting.map((p) => p.id as string));
      if (appsErr) throw new ServiceUnavailableException('Could not load your providers. Try again shortly.');
      const answered = new Set((apps ?? []).map((a) => `${a.post_id as string}|${a.applicant_user_id as string}`));
      for (const p of waiting) {
        const providerId = p.selected_provider_id as string;
        if (!answered.has(`${p.id as string}|${providerId}`) && !pendingByProvider.has(providerId)) {
          pendingByProvider.set(providerId, p.id as string);
        }
      }
    }

    // Saved providers (the shortlist), newest first.
    const { data: savedRows, error: savedErr } = await this.supabase.client
      .from('saved_items')
      .select('item_id')
      .eq('user_id', clientId)
      .eq('item_type', 'provider')
      .order('created_at', { ascending: false });
    if (savedErr) this.logger.warn(`[MY_PROVIDERS] saved_items unreadable: ${savedErr.message}`);
    const savedIds = [...new Set((savedRows ?? []).map((r) => r.item_id as string).filter((id) => !!id && id !== clientId))];

    const ids = [...new Set([...hiredById.keys(), ...savedIds])];
    const [profiles, labels] = await Promise.all([this.profilesOf(ids), this.labelsOf(clientId)]);
    for (const [id, label] of labels) {
      const p = profiles.get(id);
      if (p) p.label = label;
    }

    const hired = [...hiredById.entries()]
      .filter(([id]) => profiles.has(id)) // gone from Help24: nobody to hire
      .sort(([, a], [, b]) => b.last.paid_at.localeCompare(a.last.paid_at))
      .map(([id, h]) => ({
        ...profiles.get(id)!,
        jobs_together: h.count,
        last_job: h.last,
        pending_post_id: pendingByProvider.get(id) ?? null,
      }));
    const saved = savedIds.filter((id) => !hiredById.has(id) && profiles.has(id)).map((id) => profiles.get(id)!);
    return { hired, saved };
  }

  /**
   * The customer's private label for a provider (migration 149), shown beside
   * the real name on My providers and nowhere else. An empty label clears it.
   * Only ever read back to the customer who wrote it.
   */
  async setLabel(clientId: string, providerId: string, label: string | null | undefined): Promise<{ label: string | null }> {
    if (!clientId || !providerId) throw new BadRequestException('user_id and provider_id are required.');
    if (clientId === providerId) throw new BadRequestException('You cannot label yourself.');
    const text = (label ?? '').trim().replace(/\s+/g, ' ');
    if (text.length > PROVIDER_LABEL_MAX) {
      throw new BadRequestException(`Keep the name under ${PROVIDER_LABEL_MAX} characters.`);
    }
    if (!text) {
      const { error } = await this.supabase.client
        .from('provider_labels')
        .delete()
        .eq('user_id', clientId)
        .eq('provider_id', providerId);
      if (error) throw new ServiceUnavailableException('Could not save the name. Try again.');
      return { label: null };
    }
    const { error } = await this.supabase.client
      .from('provider_labels')
      .upsert(
        { user_id: clientId, provider_id: providerId, label: text, updated_at: new Date().toISOString() },
        { onConflict: 'user_id,provider_id' },
      );
    if (error) {
      this.logger.warn(`[PROVIDER_LABEL] save failed: ${error.message}`);
      // 23503: the provider is not a member (foreign key).
      if (error.code === '23503') throw new NotFoundException('This provider is no longer on Help24.');
      throw new ServiceUnavailableException('Could not save the name. Try again.');
    }
    return { label: text };
  }

  /** provider_id → label, for this customer only. No table yet: no labels. */
  private async labelsOf(clientId: string): Promise<Map<string, string>> {
    const out = new Map<string, string>();
    const { data, error } = await this.supabase.client
      .from('provider_labels')
      .select('provider_id, label')
      .eq('user_id', clientId);
    if (error) {
      if (!isMissingTable(error)) this.logger.warn(`[MY_PROVIDERS] provider_labels unreadable: ${error.message}`);
      return out;
    }
    for (const row of data ?? []) out.set(row.provider_id as string, row.label as string);
    return out;
  }

  private async profilesOf(ids: string[]): Promise<Map<string, MyProvider>> {
    const out = new Map<string, MyProvider>();
    if (ids.length === 0) return out;
    const { data, error } = await this.supabase.client
      .from('public_profiles')
      .select('id, name, avatar_url, profession')
      .in('id', ids);
    if (error) throw new ServiceUnavailableException('Could not load your providers. Try again shortly.');
    for (const row of data ?? []) {
      const name = ((row.name as string | null) ?? '').trim();
      out.set(row.id as string, {
        provider_id: row.id as string,
        name: name || null,
        avatar_url: (row.avatar_url as string | null) || null,
        profession: ((row.profession as string | null) ?? '').trim() || null,
      });
    }
    return out;
  }

  // ── Customer: send the request ─────────────────────────────────────────────

  async request(input: HireAgainRequestInput): Promise<{ post_id: string; chat_id: string | null }> {
    const clientId = input.client_user_id;
    const fields = this.validate(input);

    const { data: from } = await this.supabase.client
      .from('posts')
      .select('id, author_user_id, selected_provider_id, category, location, latitude, longitude')
      .eq('id', input.from_post_id)
      .maybeSingle();
    if (!from) throw new NotFoundException('That job was not found.');
    if (from.author_user_id !== clientId) {
      throw new ForbiddenException('You can only hire again from your own jobs.');
    }
    const providerId = (from.selected_provider_id as string | null) ?? '';
    if (!providerId || providerId === clientId) {
      throw new BadRequestException('That job has no provider to hire again.');
    }

    if (!(await lastJobTogether(this.supabase, clientId, providerId))) {
      throw new ConflictException(
        'HIRE_AGAIN_NOT_YET: You can hire someone again once a job with them is finished and paid through Help24.',
      );
    }
    if (await this.pendingRequest(clientId, providerId)) {
      throw new ConflictException(
        'HIRE_AGAIN_PENDING: You already sent this provider a request. Wait for their answer, or withdraw it first.',
      );
    }

    const [clientName, providerName] = await Promise.all([this.nameOf(clientId), this.nameOf(providerId)]);
    if (providerName === undefined) throw new NotFoundException('This provider is no longer on Help24.');

    // A finished job together does not stand in for a check the work needs today.
    await this.jobs.requireVettedProvider(providerId, from.category as string);

    const marker: HireAgainMarker = {
      provider_id: providerId,
      from_post_id: from.id as string,
      asked_at: new Date().toISOString(),
    };
    const { data: created, error: insertErr } = await this.supabase.client
      .from('posts')
      .insert({
        type: 'request',
        title: fields.title,
        description: fields.description,
        category: from.category,
        location: from.location,
        latitude: from.latitude ?? null,
        longitude: from.longitude ?? null,
        urgency: fields.urgency,
        price: fields.price,
        pricing_type: 'task',
        author_user_id: clientId,
        author_temp_id: '',
        author_name: clientName ?? '',
        // Assigned from the start: in no feed, and only this provider can answer.
        status: 'assigned',
        selected_provider_id: providerId,
        attributes: { [HIRE_AGAIN_KEY]: marker },
      })
      .select('id')
      .single();
    if (insertErr || !created) {
      this.logger.error(`[HIRE_AGAIN] insert failed client=${clientId} provider=${providerId}: ${insertErr?.message ?? 'no row'}`);
      throw new InternalServerErrorException('Could not send your request. Nothing was sent; try again.');
    }
    const postId = created.id as string;

    // Their conversation for this job, so "Message" and the push both land somewhere real.
    const chatId = await this.ensureChat(postId, clientId, providerId);

    await this.notifications.send({
      userId: providerId,
      type: 'hire_again_requested',
      title: `${clientName || 'A past customer'} wants to hire you again`,
      body: `"${fields.title}" for KES ${fields.price.toLocaleString('en-KE')}. Accept or decline in Help24.`,
      data: { post_id: postId, ...(chatId ? { chat_id: chatId } : {}) },
    });
    this.logger.log(`[HIRE_AGAIN][REQUESTED] post=${postId} client=${clientId} provider=${providerId}`);
    return { post_id: postId, chat_id: chatId };
  }

  // ── Provider: accept ───────────────────────────────────────────────────────

  /**
   * The provider says yes, at the asked price or their own. Writes their
   * application, which is what makes the job payable (mpesa.service.ts).
   */
  async accept(postId: string, providerId: string, price?: number): Promise<{ accepted: true; price: number }> {
    const post = await this.loadRequest(postId);
    const marker = post.marker;
    if (marker.provider_id !== providerId) {
      throw new ForbiddenException('Only the provider this request was sent to can accept it.');
    }
    if (marker.closed) throw new ConflictException(this.closedMessage(marker.closed));
    if (post.status !== 'assigned' || post.selected_provider_id !== providerId) {
      throw new ConflictException('This request can no longer be accepted.');
    }

    if (await this.providerAccepted(postId, providerId)) {
      return { accepted: true, price: Math.round(Number(post.price)) };
    }

    await this.jobs.requireVettedProvider(providerId, post.category);

    let agreed = Math.round(Number(post.price));
    if (price !== undefined && price !== agreed) {
      agreed = this.checkPrice(price);
      const { error } = await this.supabase.client
        .from('posts')
        .update({ price: agreed })
        .eq('id', postId)
        .eq('status', 'assigned');
      if (error) throw new InternalServerErrorException('Could not save your price. Try again.');
    }

    const providerName = (await this.nameOf(providerId)) ?? '';
    const { error: appErr } = await this.supabase.client.from('applications').insert({
      post_id: postId,
      applicant_user_id: providerId,
      applicant_temp_id: '',
      applicant_name: providerName,
      message: 'Accepted your request to hire again.',
      proposed_price: agreed,
    });
    if (appErr) {
      this.logger.error(`[HIRE_AGAIN] accept insert failed post=${postId}: ${appErr.message}`);
      throw new InternalServerErrorException('Could not accept the request. Try again.');
    }

    const chatId = await this.ensureChat(postId, post.author_user_id, providerId);
    await this.notifications.send({
      userId: post.author_user_id,
      type: 'hire_again_accepted',
      title: `${providerName || 'Your provider'} accepted`,
      body: `"${post.title}" for KES ${agreed.toLocaleString('en-KE')}. Pay to start; Help24 holds the money until you approve the work.`,
      data: { post_id: postId, ...(chatId ? { chat_id: chatId } : {}) },
    });
    this.logger.log(`[HIRE_AGAIN][ACCEPTED] post=${postId} provider=${providerId} price=${agreed}`);
    return { accepted: true, price: agreed };
  }

  // ── Either side: decline (provider) or withdraw (customer) ─────────────────

  /**
   * Before anyone has paid, either side can back out. The post is cancelled and
   * the provider taken off it, so a "no" never counts against their record.
   */
  async close(postId: string, userId: string): Promise<{ closed: HireAgainClosed }> {
    const post = await this.loadRequest(postId);
    const marker = post.marker;
    const isClient = userId === post.author_user_id;
    const isProvider = userId === marker.provider_id;
    if (!isClient && !isProvider) throw new ForbiddenException('This request is not yours.');
    if (marker.closed) return { closed: marker.closed };
    if (post.status !== 'assigned') throw new ConflictException('This request can no longer be changed.');

    const { data: payment, error: txErr } = await this.supabase.client
      .from('transactions')
      .select('id')
      .eq('post_id', postId)
      .in('status', LIVE_PAYMENT_STATUSES)
      .limit(1)
      .maybeSingle();
    if (txErr) throw new ServiceUnavailableException('Could not check this job. Try again shortly.');
    if (payment) {
      throw new ConflictException(
        'HIRE_AGAIN_PAID: This job has been paid for, so it can no longer be withdrawn here. Open the job to sort it out.',
      );
    }

    const closed: HireAgainClosed = isProvider ? 'declined' : 'withdrawn';
    const attributes = {
      ...post.attributes,
      [HIRE_AGAIN_KEY]: { ...marker, closed, closed_at: new Date().toISOString() },
    };
    const { data: updated, error } = await this.supabase.client
      .from('posts')
      .update({ status: 'cancelled', selected_provider_id: null, attributes })
      .eq('id', postId)
      .eq('status', 'assigned')
      .select('id');
    if (error) throw new InternalServerErrorException('Could not update the request. Try again.');
    if (!updated || updated.length === 0) throw new ConflictException('This request was changed just now. Refresh and try again.');

    const chatId = await this.findChat(postId, post.author_user_id, marker.provider_id);
    const name = (await this.nameOf(userId)) || (isProvider ? 'Your provider' : 'The customer');
    await this.notifications.send(
      isProvider
        ? {
            userId: post.author_user_id,
            type: 'hire_again_declined',
            title: `${name} can't take this one`,
            body: `"${post.title}". You can post it as a request so other providers can offer.`,
            data: { post_id: postId, ...(chatId ? { chat_id: chatId } : {}) },
          }
        : {
            // Not job_cancelled: that opens the job's lifecycle, which the
            // provider can no longer read once they are off the post.
            userId: marker.provider_id,
            type: 'hire_again_withdrawn',
            title: 'Request withdrawn',
            body: `${name} withdrew "${post.title}".`,
            data: { post_id: postId, ...(chatId ? { chat_id: chatId } : {}) },
          },
    );
    this.logger.log(`[HIRE_AGAIN][${closed.toUpperCase()}] post=${postId} by=${userId}`);
    return { closed };
  }

  // ── Read side, for the job screens ─────────────────────────────────────────

  /** The request's state for one post, or null when it is not a Hire again request. */
  async stateFor(post: { id: string; attributes: unknown; selected_provider_id: string | null }): Promise<
    { state: HireAgainState; provider_id: string; from_post_id: string; asked_at: string } | null
  > {
    const marker = readHireAgainMarker(post.attributes);
    if (!marker) return null;
    const accepted = marker.closed ? false : await this.providerAccepted(post.id, marker.provider_id);
    return {
      state: hireAgainState({ marker, providerAccepted: accepted }),
      provider_id: marker.provider_id,
      from_post_id: marker.from_post_id,
      asked_at: marker.asked_at,
    };
  }

  // ── Internals ──────────────────────────────────────────────────────────────

  private validate(input: HireAgainRequestInput) {
    const title = (input.title ?? '').trim();
    const description = (input.description ?? '').trim();
    if (title.length < HIRE_AGAIN_LIMITS.titleMin || title.length > HIRE_AGAIN_LIMITS.titleMax) {
      throw new BadRequestException(`Give the job a title of ${HIRE_AGAIN_LIMITS.titleMin} to ${HIRE_AGAIN_LIMITS.titleMax} characters.`);
    }
    if (description.length > HIRE_AGAIN_LIMITS.descriptionMax) {
      throw new BadRequestException(`Keep the details under ${HIRE_AGAIN_LIMITS.descriptionMax} characters.`);
    }
    if (!(HIRE_AGAIN_URGENCIES as readonly string[]).includes(input.urgency)) {
      throw new BadRequestException('Choose when you need it.');
    }
    return { title, description: description || title, price: this.checkPrice(input.price), urgency: input.urgency };
  }

  private checkPrice(price: number): number {
    const p = Math.round(Number(price));
    if (!Number.isFinite(p) || p < HIRE_AGAIN_LIMITS.minPrice || p > HIRE_AGAIN_LIMITS.maxPrice) {
      throw new BadRequestException(`The price must be between KES ${HIRE_AGAIN_LIMITS.minPrice} and KES ${HIRE_AGAIN_LIMITS.maxPrice.toLocaleString('en-KE')}.`);
    }
    return p;
  }

  private async loadRequest(postId: string): Promise<{
    id: string;
    title: string;
    price: number;
    category: string;
    status: string;
    author_user_id: string;
    selected_provider_id: string | null;
    attributes: Record<string, unknown>;
    marker: HireAgainMarker;
  }> {
    const { data: post } = await this.supabase.client
      .from('posts')
      .select('id, title, price, category, status, author_user_id, selected_provider_id, attributes')
      .eq('id', postId)
      .maybeSingle();
    if (!post) throw new NotFoundException('Request not found.');
    const marker = readHireAgainMarker(post.attributes);
    if (!marker) throw new BadRequestException('This job is not a Hire again request.');
    return {
      id: post.id as string,
      title: (post.title as string) ?? '',
      price: Number(post.price),
      category: post.category as string,
      status: post.status as string,
      author_user_id: post.author_user_id as string,
      selected_provider_id: (post.selected_provider_id as string | null) ?? null,
      attributes: (post.attributes as Record<string, unknown>) ?? {},
      marker,
    };
  }

  private async providerAccepted(postId: string, providerId: string): Promise<boolean> {
    const { data, error } = await this.supabase.client
      .from('applications')
      .select('id')
      .eq('post_id', postId)
      .eq('applicant_user_id', providerId)
      .limit(1)
      .maybeSingle();
    if (error) throw new ServiceUnavailableException('Could not check this request. Try again shortly.');
    return data != null;
  }

  /** A request from this customer to this provider that is still waiting for an answer. */
  private async pendingRequest(clientId: string, providerId: string): Promise<string | null> {
    const { data, error } = await this.supabase.client
      .from('posts')
      .select('id, attributes')
      .eq('author_user_id', clientId)
      .eq('selected_provider_id', providerId)
      .eq('status', 'assigned')
      .not(`attributes->${HIRE_AGAIN_KEY}`, 'is', null)
      .order('created_at', { ascending: false })
      .limit(10);
    if (error) throw new ServiceUnavailableException('Could not check your requests. Try again shortly.');
    for (const row of data ?? []) {
      const marker = readHireAgainMarker(row.attributes);
      if (!marker || marker.closed) continue;
      if (!(await this.providerAccepted(row.id as string, providerId))) return row.id as string;
    }
    return null;
  }

  private async findChat(postId: string, a: string, b: string): Promise<string | null> {
    const { data } = await this.supabase.client
      .from('chats')
      .select('id')
      .eq('post_id', postId)
      .or(`and(user1.eq.${a},user2.eq.${b}),and(user1.eq.${b},user2.eq.${a})`)
      .maybeSingle();
    return (data?.id as string | undefined) ?? null;
  }

  /** Same as selectProvider: the job's conversation exists before anyone is told about it. */
  private async ensureChat(postId: string, clientId: string, providerId: string): Promise<string | null> {
    const existing = await this.findChat(postId, clientId, providerId);
    if (existing) return existing;
    const { data, error } = await this.supabase.client
      .from('chats')
      .insert({ post_id: postId, user1: clientId, user2: providerId })
      .select('id')
      .maybeSingle();
    if (error) {
      this.logger.warn(`[HIRE_AGAIN] chat create failed post=${postId}: ${error.message}; notifying without chat_id`);
      return null;
    }
    return (data?.id as string | undefined) ?? null;
  }

  /** The member's name; '' when they have none; undefined when there is no such member. */
  private async nameOf(userId: string): Promise<string | undefined> {
    const { data } = await this.supabase.client.from('users').select('name').eq('id', userId).maybeSingle();
    if (!data) return undefined;
    return ((data.name as string | null) ?? '').trim();
  }

  private closedMessage(closed: HireAgainClosed): string {
    return closed === 'declined' ? 'This request was declined.' : 'The customer withdrew this request.';
  }
}
