import {
  BadRequestException,
  ConflictException,
  ForbiddenException,
  Injectable,
  Logger,
  NotFoundException,
  ServiceUnavailableException,
} from '@nestjs/common';
import { SupabaseService } from '../supabase/supabase.service';
import { NotificationsService } from '../notifications/notifications.service';
import { EventsService } from '../events/events.service';
import { EVENT_TYPES } from '../events/event.types';
import { MarkCompleteDto } from './dto/mark-complete.dto';
import { ApproveDto } from './dto/client-decision.dto';
import { SelectProviderDto } from './dto/select-provider.dto';
import { deriveSettlementState } from './settlement-state';
import { AdvanceRow, advancePaidOut, canRelease, isMissingTable } from '../mpesa/advance';
import { autoApproveDeadline, autoApproveHours } from './auto-approval';
import { POST_IMAGES_BUCKET, postPhotoPaths } from './post-photos';
import { HIRE_AGAIN_KEY, HireAgainState, hireAgainState, readHireAgainMarker } from './hire-again';

/**
 * Reserved post attribute (leading `_`, ignored by the app's attribute
 * display): the provider a job was assigned to when its customer deleted it
 * before payment. They come off selected_provider_id so the cancellation is
 * not counted against them; this keeps who it was for history and support.
 */
export const UNASSIGNED_BEFORE_PAYMENT_KEY = '_unassigned_before_payment';

@Injectable()
export class JobsService {
  private readonly logger = new Logger(JobsService.name);

  constructor(
    private readonly supabase: SupabaseService,
    private readonly notifications: NotificationsService,
    private readonly events: EventsService,
  ) {}

  // ── Client: select a provider ─────────────────────────────────────────────

  /**
   * Refuses to hire a provider who lacks the check the post's category needs
   * (categories.vetting_tier, migration 135). Fails CLOSED: if the check
   * cannot be read, nobody is hired for vetted work rather than anybody.
   * Hire again (hire-again.service.ts) uses it too: a past job together does
   * not stand in for a check the work needs now.
   */
  async requireVettedProvider(providerId: string, category: string | null): Promise<void> {
    if (!category) return;
    const { data: tier, error: tierErr } = await this.supabase.client.rpc('vetting_tier_for_category', {
      p_category: category,
    });
    if (tierErr) {
      this.logger.error(`[JOBS][SELECT_PROVIDER] vetting tier lookup failed: ${tierErr.message}`);
      throw new ServiceUnavailableException('Could not confirm this provider\'s verification. Try again shortly.');
    }
    if (!tier) return;

    const { data: ok, error } = await this.supabase.client.rpc('provider_meets_vetting', {
      p_user_id: providerId,
      p_tier: tier,
      p_allow_pending: false,
    });
    if (error) {
      this.logger.error(`[JOBS][SELECT_PROVIDER] vetting check failed: ${error.message}`);
      throw new ServiceUnavailableException('Could not confirm this provider\'s verification. Try again shortly.');
    }
    if (ok !== true) {
      this.logger.warn(`[JOBS][SELECT_PROVIDER] provider ${providerId} lacks the ${String(tier)} check for "${category}"`);
      throw new ConflictException(
        tier === 'care'
          ? 'This provider has not completed the Care check (ID and Certificate of Good Conduct) needed for care work, so they cannot be hired for it yet.'
          : 'This provider has not verified their ID, which this kind of work needs, so they cannot be hired for it yet.',
      );
    }
  }

  async selectProvider(dto: SelectProviderDto): Promise<{ post_id: string; provider_id: string }> {
    this.logger.log(
      `[JOBS][SELECT_PROVIDER] postId=${dto.post_id} providerId=${dto.provider_id} clientUserId=${dto.client_user_id}`,
    );

    // 1. Validate post exists and caller is the owner.
    const { data: post, error: postErr } = await this.supabase.client
      .from('posts')
      .select('id, title, category, author_user_id, selected_provider_id, status, archived_by')
      .eq('id', dto.post_id)
      .single();

    if (postErr || !post) {
      this.logger.warn(`[JOBS][SELECT_PROVIDER] Post not found: ${dto.post_id}`);
      throw new NotFoundException(`Post ${dto.post_id} not found.`);
    }

    if (post.author_user_id !== dto.client_user_id) {
      this.logger.warn(
        `[JOBS][SELECT_PROVIDER] Forbidden: caller ${dto.client_user_id} is not author ${post.author_user_id as string}`,
      );
      throw new ForbiddenException('Only the post author can select a provider.');
    }

    if (post.status !== 'open') {
      this.logger.warn(
        `[JOBS][SELECT_PROVIDER] Post ${dto.post_id} is not open (status=${post.status as string})`,
      );
      throw new ConflictException(`Cannot select a provider — post status is '${post.status as string}'.`);
    }

    // A listing Help24 hid is closed to new bookings, whoever still holds a link
    // to it. (The database guard stops direct writes; this path is service-role.)
    if (post.archived_by === 'moderation') {
      this.logger.warn(`[JOBS][SELECT_PROVIDER] Post ${dto.post_id} is hidden by moderation`);
      throw new ConflictException('This listing was hidden by Help24 and can no longer be booked.');
    }

    // 2. Validate the provider has actually applied to this post.
    const { data: application } = await this.supabase.client
      .from('applications')
      .select('id')
      .eq('post_id', dto.post_id)
      .eq('applicant_user_id', dto.provider_id)
      .maybeSingle();

    if (!application) {
      this.logger.warn(
        `[JOBS][SELECT_PROVIDER] Provider ${dto.provider_id} has no application on post ${dto.post_id}`,
      );
      throw new BadRequestException('The selected provider has not applied to this post.');
    }

    // 2b. Work that needs an ID check or a Care check (migration 135) can only
    //     go to a provider who holds the FULL check now. A Care check on a
    //     pending certificate is not enough to be hired, and a check can lapse
    //     between applying and being selected.
    await this.requireVettedProvider(dto.provider_id, post.category as string | null);

    // 3. Update post: assign provider and mark as assigned.
    const { error: updateErr } = await this.supabase.client
      .from('posts')
      .update({ selected_provider_id: dto.provider_id, status: 'assigned' })
      .eq('id', dto.post_id);

    if (updateErr) {
      this.logger.error(`[JOBS][SELECT_PROVIDER] Failed to update post: ${updateErr.message}`);
      throw new BadRequestException('Failed to assign provider to post.');
    }

    // 4. Emit event — EventProcessorService handles downstream side effects.
    void this.events.emit({
      type: EVENT_TYPES.POST_PROVIDER_SELECTED,
      actorUserId: dto.client_user_id,
      entityType: 'post',
      entityId: dto.post_id,
      payload: {
        post_id:    dto.post_id,
        post_title: post.title as string,
        provider_id: dto.provider_id,
        client_user_id: dto.client_user_id,
      },
    });

    // 5. Notify the provider immediately.
    this.logger.log(`[PROVIDER_SELECTED][START] postId=${dto.post_id} providerId=${dto.provider_id}`);

    // Ensure a chat exists between client and provider for deep-link routing.
    // A chat may not yet exist if the client selected the provider without chatting first.
    let { data: selChatRow } = await this.supabase.client
      .from('chats')
      .select('id')
      .eq('post_id', dto.post_id)
      .or(`user1.eq.${dto.provider_id},user2.eq.${dto.provider_id}`)
      .maybeSingle();

    if (!selChatRow) {
      // Create chat so the "you've been selected" tap always lands in a real conversation.
      this.logger.log(`[PROVIDER_SELECTED][CHAT_CREATE] no existing chat — creating post=${dto.post_id}`);
      const { data: newChat, error: chatErr } = await this.supabase.client
        .from('chats')
        .insert({ post_id: dto.post_id, user1: dto.client_user_id, user2: dto.provider_id })
        .select('id')
        .maybeSingle();
      if (chatErr) {
        this.logger.warn(`[PROVIDER_SELECTED][CHAT_CREATE] failed: ${chatErr.message} — notification sent without chat_id`);
      } else {
        selChatRow = newChat;
        this.logger.log(`[PROVIDER_SELECTED][CHAT_CREATE] created chatId=${newChat?.id as string}`);
      }
    }

    const selChatId = (selChatRow?.id as string | null) ?? '';
    this.logger.log(`[PROVIDER_SELECTED][DB_INSERT] chatId=${selChatId || 'none'} providerId=${dto.provider_id}`);
    await this.notifications.send({
      userId: dto.provider_id,
      type: 'provider_selected',
      title: 'You\'ve been selected!',
      body: `The client selected you for "${post.title as string}". They will now secure payment to begin the job.`,
      data: { post_id: dto.post_id, ...(selChatId ? { chat_id: selChatId } : {}) },
    });
    this.logger.log(`[PROVIDER_SELECTED][PUSH_SENT] provider=${dto.provider_id} chatId=${selChatId || 'none'}`);
    this.logger.log(`[PROVIDER_SELECTED][SUCCESS] post=${dto.post_id}`);

    this.logger.log(
      `[JOBS][SELECT_PROVIDER] SUCCESS postId=${dto.post_id} providerId=${dto.provider_id}`,
    );
    return { post_id: dto.post_id, provider_id: dto.provider_id };
  }

  // ── Provider: mark job as done ─────────────────────────────────────────────

  async markComplete(dto: MarkCompleteDto): Promise<{ completion_id: string }> {
    this.logger.log(`[JOBS] markComplete post=${dto.post_id} provider=${dto.provider_user_id}`);

    const { data: post, error: postErr } = await this.supabase.client
      .from('posts')
      .select('id, title, author_user_id, selected_provider_id, status')
      .eq('id', dto.post_id)
      .single();

    if (postErr || !post) throw new NotFoundException(`Post ${dto.post_id} not found.`);

    if (post.selected_provider_id !== dto.provider_user_id) {
      throw new ForbiddenException('Only the selected provider can mark this job as done.');
    }

    if (post.status === 'completed' || post.status === 'disputed') {
      throw new ConflictException(`Post is already in status '${post.status as string}'.`);
    }

    const { data: tx } = await this.supabase.client
      .from('transactions')
      .select('id, amount, status')
      .eq('post_id', dto.post_id)
      .eq('status', 'paid')
      .maybeSingle();

    if (!tx) {
      throw new BadRequestException('Payment has not been confirmed for this job yet.');
    }

    const { data: existing } = await this.supabase.client
      .from('job_completions')
      .select('id, status')
      .eq('post_id', dto.post_id)
      .eq('status', 'pending_approval')
      .maybeSingle();

    if (existing) {
      throw new ConflictException('A completion request is already pending client approval.');
    }

    const { data: completion, error: compErr } = await this.supabase.client
      .from('job_completions')
      .insert({
        post_id: dto.post_id,
        transaction_id: tx.id,
        provider_user_id: dto.provider_user_id,
        client_user_id: post.author_user_id as string,
        provider_note: dto.provider_note ?? null,
        status: 'pending_approval',
        // The client's window to approve or dispute; past it the completion
        // approves itself (CompletionAutoApprovalService, migration 134).
        auto_approve_at: autoApproveDeadline(new Date()).toISOString(),
      })
      .select('id')
      .single();

    if (compErr || !completion) {
      this.logger.error(`[JOBS] Failed to create completion: ${compErr?.message ?? 'null'}`);
      throw new BadRequestException('Failed to submit completion request.');
    }

    const completionId = completion.id as string;

    // Emit event — EventProcessorService notifies the client (retryable).
    void this.events.emit({
      type: EVENT_TYPES.JOB_COMPLETION_REQUESTED,
      actorUserId: dto.provider_user_id,
      entityType: 'job_completion',
      entityId: completionId,
      payload: {
        post_id:        dto.post_id,
        completion_id:  completionId,
        post_title:     post.title as string,
        client_user_id: post.author_user_id as string,
        provider_id:    dto.provider_user_id,
      },
    });

    // Also notify inline as fast path.
    const { data: cmpChatRow } = await this.supabase.client
      .from('chats')
      .select('id')
      .eq('post_id', dto.post_id)
      .or(`user1.eq.${dto.provider_user_id},user2.eq.${dto.provider_user_id}`)
      .maybeSingle();
    const cmpChatId = (cmpChatRow?.id as string | null) ?? '';
    this.logger.log(`[JOB_COMPLETE][NOTIFY] notifying client=${post.author_user_id as string} post=${dto.post_id} chatId=${cmpChatId || 'none'}`);
    await this.notifications.send({
      userId: post.author_user_id as string,
      type: 'completion_requested',
      title: 'Job Marked as Done',
      body: `Your provider has marked "${post.title as string}" as complete. Review and approve or dispute within ${autoApproveHours()} hours.`,
      data: { post_id: dto.post_id, completion_id: completionId, ...(cmpChatId ? { chat_id: cmpChatId } : {}) },
    });
    this.logger.log(`[JOB_COMPLETE][PUSH] sent to client=${post.author_user_id as string}`);

    this.logger.log(`[JOBS] Completion ${completionId} created for post ${dto.post_id}`);
    return { completion_id: completionId };
  }

  // ── Client: approve completion → trigger payout ────────────────────────────
  //
  // KEY CHANGE from previous version:
  // Previously: approve() called mpesa.releasePayout() synchronously → blocked the HTTP
  //             request and threw 400 to the client if Daraja B2C timed out.
  // Now:        approve() emits payment.payout_requested → EventProcessorService
  //             calls releasePayout() in the background → retries if Daraja is slow.
  //             The client immediately gets a 200 response.

  async approve(dto: ApproveDto): Promise<{ message: string }> {
    this.logger.log(`[JOBS] approve post=${dto.post_id} client=${dto.client_user_id}`);

    const { data: post } = await this.supabase.client
      .from('posts')
      .select('id, title, author_user_id, selected_provider_id')
      .eq('id', dto.post_id)
      .single();

    if (!post) throw new NotFoundException(`Post ${dto.post_id} not found.`);

    if (post.author_user_id !== dto.client_user_id) {
      throw new ForbiddenException('Only the post author can approve completion.');
    }

    const completion = await this.getPendingCompletion(dto.post_id);

    const won = await this.approveCompletion({
      completionId: completion.id as string,
      postId: dto.post_id,
      postTitle: post.title as string,
      providerId: post.selected_provider_id as string,
      clientUserId: dto.client_user_id,
      by: 'client',
    });
    if (!won) {
      throw new ConflictException('This job was disputed or already approved a moment ago.');
    }

    // Notify both parties inline for speed.
    const { data: apvChatRow } = await this.supabase.client
      .from('chats')
      .select('id')
      .eq('post_id', dto.post_id)
      .or(`user1.eq.${post.selected_provider_id as string},user2.eq.${post.selected_provider_id as string}`)
      .maybeSingle();
    const apvChatId = (apvChatRow?.id as string | null) ?? '';
    this.logger.log(`[PAYOUT_RELEASED][NOTIFY] notifying provider=${post.selected_provider_id as string} post=${dto.post_id} chatId=${apvChatId || 'none'}`);
    await this.notifications.sendMany([
      {
        userId: post.selected_provider_id as string,
        type: 'payout_released',
        title: 'Payout Initiated!',
        body: `The client approved "${post.title as string}". Your M-Pesa payout is being processed.`,
        data: { post_id: dto.post_id, ...(apvChatId ? { chat_id: apvChatId } : {}) },
      },
      {
        userId: dto.client_user_id,
        type: 'job_approved',
        title: 'Job Approved',
        body: `You approved "${post.title as string}". The provider's payout has been initiated.`,
        data: { post_id: dto.post_id, ...(apvChatId ? { chat_id: apvChatId } : {}) },
      },
      // Review prompt to the client — one of three review entry points (the
      // others are the approval success screen + the lifecycle "Leave Review"
      // button). Routed to the review submission screen by post_id.
      {
        userId: dto.client_user_id,
        type: 'review_requested',
        title: 'Rate your experience',
        body: `How was "${post.title as string}"? Leave a review for the provider.`,
        data: { post_id: dto.post_id },
      },
    ]);
    this.logger.log(`[PAYOUT_RELEASED][PUSH] sent to provider=${post.selected_provider_id as string} and client=${dto.client_user_id}`);

    this.logger.log(`[JOBS] Post ${dto.post_id} approved — payout queued via event.`);
    return { message: 'Job approved. Payout is being processed.' };
  }

  // ── Client: open dispute → REMOVED (Sprint 1, Phase 1.5) ───────────────────
  //
  // The legacy jobs.service.dispute() was a second writer of the 'disputed'
  // lifecycle state (posts/transactions/escrow/job_completions + a thin disputes
  // row), parallel to the canonical DisputesService.createDispute(). It bypassed
  // dedupe, anti-spam, post-payout guards, auto-priority and the court thread.
  // It has been deleted so the 'disputed' state has exactly one authoritative
  // writer. The legacy POST /jobs/dispute route now returns 410 Gone (see
  // jobs.controller.ts); clients raise disputes via POST /disputes/create.

  // ── Notify post author when a provider applies ─────────────────────────────

  async notifyApplication(dto: { post_id: string; applicant_user_id: string }): Promise<void> {
    this.logger.log(
      `[APPLICATION_NOTIFY][START] postId=${dto.post_id} applicantId=${dto.applicant_user_id}`,
    );

    const { data: post } = await this.supabase.client
      .from('posts')
      .select('id, title, author_user_id')
      .eq('id', dto.post_id)
      .maybeSingle();

    if (!post) {
      this.logger.warn(`[APPLICATION_NOTIFY][START] post not found postId=${dto.post_id}`);
      return;
    }

    const authorId = post.author_user_id as string;
    if (!authorId || authorId === dto.applicant_user_id) {
      this.logger.warn(
        `[APPLICATION_NOTIFY][START] skipping — authorId=${authorId} applicantId=${dto.applicant_user_id}`,
      );
      return;
    }

    const { data: applicant } = await this.supabase.client
      .from('users')
      .select('name')
      .eq('id', dto.applicant_user_id)
      .maybeSingle();

    const applicantName = (applicant?.name as string | null) ?? 'Someone';

    this.logger.log(`[APPLICATION_NOTIFY][DB_INSERT] authorId=${authorId} applicantName=${applicantName}`);
    await this.notifications.send({
      userId: authorId,
      type: 'provider_applied',
      title: 'New Application',
      body: `${applicantName} applied to "${post.title as string}". Review their application.`,
      data: { post_id: dto.post_id, applicant_user_id: dto.applicant_user_id },
    });
    this.logger.log(
      `[APPLICATION_NOTIFY][PUSH_SENT] authorId=${authorId} postId=${dto.post_id}`,
    );
    this.logger.log(`[APPLICATION_NOTIFY][REALTIME] notification persisted + push fired for authorId=${authorId}`);
  }

  // ── Status: get job completion state for a post ────────────────────────────

  async getJobStatus(postId: string) {
    const { data } = await this.supabase.client
      .from('job_completions')
      .select('id, status, provider_note, created_at, reviewed_at, auto_approve_at, approved_by')
      .eq('post_id', postId)
      .order('created_at', { ascending: false })
      .limit(1)
      .maybeSingle();

    return data ?? null;
  }

  // ── Lifecycle: participant-scoped aggregate (Job Lifecycle Detail screen) ───
  //
  // Single source of truth for the mobile lifecycle view. Reads the post,
  // payment/escrow, completion and dispute (+ immutable decision ledger) live
  // from the canonical tables and derives a chronological timeline from their
  // timestamps. No lifecycle state is duplicated. Only a participant — the post
  // author (client) or the selected provider — may read it.
  async getLifecycle(postId: string, userId: string) {
    if (!userId) throw new BadRequestException('user_id is required.');

    const { data: post } = await this.supabase.client
      .from('posts')
      .select('id, title, price, status, author_user_id, selected_provider_id, created_at, attributes')
      .eq('id', postId)
      .single();
    if (!post) throw new NotFoundException(`Post ${postId} not found.`);

    const authorId = post.author_user_id as string;
    const providerId = (post.selected_provider_id as string | null) ?? '';
    const isClient = userId === authorId;
    const isProvider = providerId !== '' && userId === providerId;
    if (!isClient && !isProvider) {
      throw new ForbiddenException('Only the client or selected provider can view this job lifecycle.');
    }

    // Hire again (hire-again.ts): has the provider said yes yet? Their
    // application is the yes. Null for every other job.
    const hireMarker = readHireAgainMarker(post.attributes);
    let hireAgain: { state: HireAgainState; provider_id: string; from_post_id: string; asked_at: string } | null = null;
    if (hireMarker) {
      let accepted = false;
      if (!hireMarker.closed) {
        const { data: app, error: appErr } = await this.supabase.client
          .from('applications')
          .select('id')
          .eq('post_id', postId)
          .eq('applicant_user_id', hireMarker.provider_id)
          .limit(1)
          .maybeSingle();
        if (appErr) throw new ServiceUnavailableException('Could not load this job. Try again shortly.');
        accepted = app != null;
      }
      hireAgain = {
        state: hireAgainState({ marker: hireMarker, providerAccepted: accepted }),
        provider_id: hireMarker.provider_id,
        from_post_id: hireMarker.from_post_id,
        asked_at: hireMarker.asked_at,
      };
    }

    // Latest transaction + its escrow row.
    const { data: tx } = await this.supabase.client
      .from('transactions')
      .select('id, status, amount, fee, total_paid, mpesa_receipt, failure_reason, created_at')
      .eq('post_id', postId)
      .order('created_at', { ascending: false })
      .limit(1)
      .maybeSingle();

    let escrow: Record<string, unknown> | null = null;
    if (tx) {
      const { data: esc } = await this.supabase.client
        .from('escrow')
        .select('status, released_at, created_at')
        .eq('transaction_id', tx.id as string)
        .maybeSingle();
      escrow = esc ?? null;
    }

    // Materials Advance on this payment, if it was paid that way (migration 139).
    // Display only: a read failure shows no advance block rather than failing
    // the screen; nothing here moves money.
    let advance: Pick<AdvanceRow, 'status' | 'amount' | 'failure_reason' | 'release_requested_at' | 'paid_out_at'> | null = null;
    if (tx) {
      const { data: adv, error: advError } = await this.supabase.client
        .from('materials_advances')
        .select('status, amount, failure_reason, release_requested_at, paid_out_at')
        .eq('transaction_id', tx.id as string)
        .maybeSingle();
      if (advError && !isMissingTable(advError)) {
        this.logger.warn(`[LIFECYCLE] materials advance unreadable for tx=${tx.id as string}: ${advError.message}`);
      }
      advance = (adv as typeof advance) ?? null;
    }

    // Latest completion request.
    const { data: completion } = await this.supabase.client
      .from('job_completions')
      .select('id, status, provider_note, created_at, reviewed_at, auto_approve_at, approved_by')
      .eq('post_id', postId)
      .order('created_at', { ascending: false })
      .limit(1)
      .maybeSingle();

    // Latest dispute + its immutable decision ledger.
    const { data: disputeRow } = await this.supabase.client
      .from('disputes')
      .select(
        'id, status, priority, reason, raised_by_role, provider_amount, buyer_refund, ' +
          'created_at, first_response_at, escalated_at, resolved_at',
      )
      .eq('post_id', postId)
      .order('created_at', { ascending: false })
      .limit(1)
      .maybeSingle();
    const dispute = (disputeRow as unknown as Record<string, unknown> | null) ?? null;

    let decisions: Array<Record<string, unknown>> = [];
    let disputeMessages: Array<Record<string, unknown>> = [];
    if (dispute) {
      const { data: decs } = await this.supabase.client
        .from('dispute_decisions')
        .select('decision_type, reasoning, provider_amount, client_refund_amount, decided_by_system, created_at')
        .eq('dispute_id', dispute.id as string)
        .order('created_at', { ascending: true });
      decisions = decs ?? [];

      // Dispute communication events (Phase 3.3) feed the SAME unified timeline.
      // Internal admin notes and soft-hidden rows are excluded — this is the
      // participant-facing record. kind classifies each entry for labelling.
      const { data: msgs } = await this.supabase.client
        .from('dispute_messages')
        .select('sender_type, kind, created_at')
        .eq('dispute_id', dispute.id as string)
        .eq('internal', false)
        .is('hidden_at', null)
        .order('created_at', { ascending: true });
      disputeMessages = (msgs ?? []) as unknown as Array<Record<string, unknown>>;
    }

    // Derive a chronological timeline from canonical timestamps.
    const timeline: Array<{ type: string; label: string; at: string }> = [];
    const add = (type: string, label: string, at: unknown): void => {
      if (at) timeline.push({ type, label, at: at as string });
    };
    add('post_created', 'Request posted', post.created_at);
    if (tx && tx.status !== 'pending' && tx.status !== 'failed') {
      add('payment_secured', 'Payment secured — money safely held', tx.created_at);
    }
    if (completion) {
      add('completion_requested', 'Provider marked the job as done', completion.created_at);
      if (completion.status === 'approved') {
        add(
          'completion_approved',
          completion.approved_by === 'system'
            ? 'Approved automatically when the review time ended'
            : isClient ? 'You approved the completion' : 'The client approved the completion',
          completion.reviewed_at,
        );
      }
      if (completion.status === 'disputed') add('completion_disputed', 'Completion disputed', completion.reviewed_at);
    }
    if (dispute) {
      add('dispute_opened', 'Dispute opened — funds frozen', dispute.created_at);
      add('dispute_reviewing', 'Admin started reviewing', dispute.first_response_at);
      // Communication events — merged chronologically by the sort below.
      for (const m of disputeMessages) {
        const kind = m.kind as string;
        const sender = m.sender_type as string;
        if (kind === 'evidence_request') {
          add('dispute_evidence_requested', 'Admin requested additional evidence', m.created_at);
        } else if (kind === 'evidence_submitted') {
          add('dispute_evidence_uploaded', 'Evidence submitted', m.created_at);
        } else if (kind === 'text' && sender === 'admin') {
          add('dispute_admin_reply', 'Support replied', m.created_at);
        } else if (kind === 'text' && (sender === 'client' || sender === 'provider')) {
          add('dispute_participant_reply', `${sender === 'client' ? 'Client' : 'Provider'} replied`, m.created_at);
        }
      }
      add('dispute_escalated', 'Escalated to senior admin', dispute.escalated_at);
      for (const d of decisions) {
        add('dispute_decision', `Decision: ${this.decisionLabel(d.decision_type as string)}`, d.created_at);
      }
      add('dispute_resolved', 'Dispute resolved', dispute.resolved_at);
    }
    if (escrow && escrow.status === 'released') add('payout_released', 'Payout released to provider', escrow.released_at);
    timeline.sort((a, b) => new Date(a.at).getTime() - new Date(b.at).getTime());

    // ── Canonical derived settlement state (Phase 3.4A) — read-only ─────────────
    // The single money-truth the UI consumes instead of inferring from four
    // statuses. activeDispute uses the SAME terminal set as archivePost so
    // settlement.can_archive stays in exact parity with the enforcement gate.
    const disputeTerminal = ['resolved', 'resolved_release', 'resolved_refund', 'resolved_partial', 'merged'];
    const activeDispute = dispute != null && !disputeTerminal.includes(dispute.status as string);
    const latestDecision = decisions.length > 0 ? decisions[decisions.length - 1] : null;
    const settlement = deriveSettlementState({
      txStatus: (tx?.status as string | null) ?? null,
      escrowStatus: (escrow?.status as string | null) ?? null,
      failureReason: (tx?.failure_reason as string | null) ?? null,
      activeDispute,
      latestDecisionType: (latestDecision?.decision_type as string | null) ?? null,
      amount: (tx?.amount as number | null) ?? null,
      fee: (tx?.fee as number | null) ?? null,
      totalPaid: (tx?.total_paid as number | null) ?? null,
      providerAmount:
        (latestDecision?.provider_amount as number | null) ?? (dispute?.provider_amount as number | null) ?? null,
      clientRefund:
        (latestDecision?.client_refund_amount as number | null) ?? (dispute?.buyer_refund as number | null) ?? null,
      advancePaid: advancePaidOut(advance),
      paidAt: (tx?.created_at as string | null) ?? null,
      releasedAt: (escrow?.released_at as string | null) ?? null,
      disputedAt: (dispute?.created_at as string | null) ?? null,
      resolvedAt: (dispute?.resolved_at as string | null) ?? null,
    });

    const materialsAdvance = advance
      ? {
          status: advance.status,
          amount: advance.amount,
          // Only the customer can send it, and only while it is releasable.
          can_release:
            isClient && canRelease({ row: advance, txStatus: (tx?.status as string | null) ?? null, activeDispute }).ok,
          failure_reason: isClient ? advance.failure_reason : null,
          release_requested_at: advance.release_requested_at,
          paid_out_at: advance.paid_out_at,
        }
      : null;

    return {
      post: {
        id: post.id,
        title: post.title,
        price: post.price,
        status: post.status,
        author_user_id: authorId,
        selected_provider_id: providerId || null,
      },
      viewer_role: isClient ? 'client' : 'provider',
      hire_again: hireAgain,
      settlement,
      payment: tx
        ? {
            transaction_id: tx.id,
            status: tx.status,
            amount: tx.amount,
            fee: tx.fee,
            total_paid: tx.total_paid,
            mpesa_receipt: isClient ? tx.mpesa_receipt : null,
            created_at: tx.created_at,
          }
        : null,
      escrow: escrow ? { status: escrow.status, released_at: escrow.released_at } : null,
      materials_advance: materialsAdvance,
      completion: completion ?? null,
      dispute: dispute ? { ...dispute, decisions } : null,
      timeline,
    };
  }

  private decisionLabel(type: string): string {
    switch (type) {
      case 'FULL_RELEASE': return 'Full payment released to provider';
      case 'FULL_REFUND': return 'Full refund to client';
      case 'PARTIAL_SPLIT': return 'Payment split between both parties';
      case 'ESCALATE': return 'Escalated to senior admin';
      default: return type;
    }
  }

  // ── Archive (soft delete) ───────────────────────────────────────────────────
  //
  // Never hard-deletes (that SET-NULLs chats.post_id and collides with
  // idx_chats_unique_null, and is blocked by RESTRICT on transactions/escrow).
  // Sets posts.archived_at so the post leaves feeds but all history is kept.
  // Enforces the deletion policy matrix server-side.
  async archivePost(postId: string, userId: string): Promise<{ archived: true; status: string }> {
    if (!userId) throw new BadRequestException('user_id is required.');

    const { data: post } = await this.supabase.client
      .from('posts')
      .select('id, author_user_id, selected_provider_id, status, archived_at, attributes')
      .eq('id', postId)
      .single();
    if (!post) throw new NotFoundException(`Post ${postId} not found.`);

    if (post.author_user_id !== userId) {
      throw new ForbiddenException('Only the author can remove this post.');
    }
    // Idempotent: already archived.
    if (post.archived_at) return { archived: true, status: post.status as string };

    // ── Policy: block on active dispute ─────────────────────────────────────
    const { data: disputeRows } = await this.supabase.client
      .from('disputes')
      .select('status')
      .eq('post_id', postId);
    const terminal = ['resolved', 'resolved_release', 'resolved_refund', 'resolved_partial', 'merged'];
    const activeDispute = (disputeRows ?? []).some((d) => !terminal.includes((d as { status: string }).status));

    // ── Enforcement gate (UNCHANGED): block while funds are held in escrow ──
    // Existence-based over ALL rows for the post, so multi-transaction edge cases
    // stay strictly blocked. Never loosened — a payout_pending tx or escrow always
    // blocks archival.
    const { data: heldTx } = await this.supabase.client
      .from('transactions')
      .select('id')
      .eq('post_id', postId)
      .in('status', ['paid', 'payout_pending'])
      .limit(1)
      .maybeSingle();
    const { data: heldEscrow } = await this.supabase.client
      .from('escrow')
      .select('id')
      .eq('post_id', postId)
      .in('status', ['locked', 'payout_pending'])
      .limit(1)
      .maybeSingle();
    const fundsHeld = !!(heldTx || heldEscrow);

    // ── Canonical settlement state for the block message (single source) ─────
    // Reads the latest transaction + its escrow. The enforcement DECISION stays
    // the existence gate above (never loosened); this only drives the message,
    // so display (lifecycle) and enforcement share ONE derivation (Phase C P4).
    const { data: latestTx } = await this.supabase.client
      .from('transactions')
      .select('id, status, failure_reason')
      .eq('post_id', postId)
      .order('created_at', { ascending: false })
      .limit(1)
      .maybeSingle();

    let escrowRow: { status: string } | null = null;
    if (latestTx) {
      const { data: esc } = await this.supabase.client
        .from('escrow')
        .select('status')
        .eq('transaction_id', latestTx.id as string)
        .maybeSingle();
      escrowRow = (esc as { status: string } | null) ?? null;
    }

    const settlement = deriveSettlementState({
      txStatus: (latestTx?.status as string | null) ?? null,
      escrowStatus: escrowRow?.status ?? null,
      failureReason: (latestTx?.failure_reason as string | null) ?? null,
      activeDispute,
      latestDecisionType: null,
      amount: null, fee: null, totalPaid: null, providerAmount: null, clientRefund: null,
      paidAt: null, releasedAt: null, disputedAt: null, resolvedAt: null,
    });

    // ── Enforce (decision = existence gate, UNCHANGED; message = canonical) ──
    if (activeDispute) {
      throw new ConflictException('This job has an active dispute and cannot be removed until resolution.');
    }
    if (fundsHeld) {
      // Truthful, state-specific message from the ONE canonical function. Fallback
      // covers the rare multi-transaction case where the latest tx reads terminal
      // while an older row is still held.
      throw new ConflictException(
        settlement.can_archive
          ? 'Funds are currently held. Resolve or complete the job before removing it.'
          : settlement.explanation,
      );
    }

    // ── Archive ─────────────────────────────────────────────────────────────
    const providerId = post.selected_provider_id as string | null;
    const now = new Date().toISOString();
    const update: Record<string, unknown> = { archived_at: now, archived_by: userId };

    // Provider was selected but the job never reached escrow → cancel the workflow.
    const cancelWorkflow = post.status === 'assigned' && !!providerId;
    if (cancelWorkflow) update.status = 'cancelled';

    // The customer cancelling before anyone paid is not the provider's doing,
    // so the provider comes off the post. A cancelled post that still names
    // them counts as a concluded job they did not complete
    // (fn_recompute_provider_reputation) and lowered their completion rate.
    // Owner decision 2026-12-05, after the S20+ test showed it.
    // Who it was is kept on the post (attributes) for history and support.
    // Hire again requests end exactly like Withdraw (hire-again.ts).
    const hireMarker = readHireAgainMarker(post.attributes);
    if (cancelWorkflow && providerId) {
      update.selected_provider_id = null;
      const attributes = { ...((post.attributes as Record<string, unknown>) ?? {}) };
      if (hireMarker && !hireMarker.closed) {
        attributes[HIRE_AGAIN_KEY] = { ...hireMarker, closed: 'withdrawn', closed_at: now };
      } else {
        attributes[UNASSIGNED_BEFORE_PAYMENT_KEY] = { provider_id: providerId, at: now };
      }
      update.attributes = attributes;
    }

    await this.supabase.client.from('posts').update(update).eq('id', postId);

    if (cancelWorkflow && providerId) {
      await this.notifications.send(
        hireMarker && !hireMarker.closed
          ? {
              // The provider is off the post now, so this opens the job
              // itself, not its lifecycle (which they can no longer read).
              userId: providerId,
              type: 'hire_again_withdrawn',
              title: 'Request withdrawn',
              body: 'The customer withdrew a job they sent you directly.',
              data: { post_id: postId },
            }
          : {
              userId: providerId,
              type: 'job_cancelled',
              title: 'Job Cancelled',
              body: 'A client removed a job you were selected for before payment was made.',
              data: { post_id: postId },
            },
      );
    }

    this.logger.log(`[ARCHIVE] post=${postId} by=${userId} status=${update.status ?? post.status}`);
    await this.removePostPhotos(postId);
    return { archived: true, status: (update.status as string) ?? (post.status as string) };
  }

  /**
   * After the author deletes a post, remove its photos and their feed
   * thumbnails from the public bucket. The archive keeps the post row for
   * reviews, disputes and history; the images were still served to anyone
   * with the link (audit 2026-10-29, D20), although "Delete post?" promises
   * they are deleted.
   *
   * Kept, not removed:
   *   - while the post has an OPEN report: reviewers look at the photos;
   *   - a photo another live post also shows;
   *   - anything outside `posts/` in this project's post-images bucket.
   * Any doubt (a read fails) keeps the files. Best effort: the archive has
   * already happened, so a storage failure is logged and never undoes it or
   * fails the request.
   */
  private async removePostPhotos(postId: string): Promise<void> {
    try {
      const { data: openReports, error: reportsError } = await this.supabase.client
        .from('user_reports')
        .select('id')
        .eq('post_id', postId)
        .in('status', ['new', 'under_review', 'action_required'])
        .limit(1);
      if (reportsError) {
        this.logger.warn(`[ARCHIVE][PHOTOS] post=${postId} kept: could not read reports (${reportsError.message})`);
        return;
      }
      if ((openReports ?? []).length > 0) {
        this.logger.log(`[ARCHIVE][PHOTOS] post=${postId} kept: the post has an open report`);
        return;
      }

      const { data: images, error: imagesError } = await this.supabase.client
        .from('post_images')
        .select('image_url')
        .eq('post_id', postId);
      if (imagesError) {
        this.logger.warn(`[ARCHIVE][PHOTOS] post=${postId} kept: could not read photos (${imagesError.message})`);
        return;
      }
      const urls = (images ?? [])
        .map((r) => (r as { image_url: string | null }).image_url)
        .filter((u): u is string => !!u);
      if (urls.length === 0) return;

      const { data: shared, error: sharedError } = await this.supabase.client
        .from('post_images')
        .select('image_url, posts!inner(archived_at)')
        .in('image_url', urls)
        .neq('post_id', postId)
        .is('posts.archived_at', null);
      if (sharedError) {
        this.logger.warn(`[ARCHIVE][PHOTOS] post=${postId} kept: could not check other posts (${sharedError.message})`);
        return;
      }
      const inUse = new Set((shared ?? []).map((r) => (r as { image_url: string }).image_url));
      const paths = postPhotoPaths(urls.filter((u) => !inUse.has(u)), this.supabase.url);
      if (paths.length === 0) return;

      const { error } = await this.supabase.client.storage.from(POST_IMAGES_BUCKET).remove(paths);
      if (error) {
        this.logger.warn(`[ARCHIVE][PHOTOS] post=${postId} not removed: ${error.message}`);
        return;
      }
      this.logger.log(`[ARCHIVE][PHOTOS] post=${postId} removed ${paths.length} file(s)`);
    } catch (e) {
      this.logger.warn(`[ARCHIVE][PHOTOS] post=${postId} not removed: ${(e as Error).message}`);
    }
  }

  // ── Private helpers ────────────────────────────────────────────────────────

  /**
   * THE approval transition — the client's Approve and the auto-approval sweep
   * both come through here, so an automatic approval pays out by exactly the
   * same route as a tapped one: job.approved → EventProcessorService →
   * releasePayout, with its retries, dead letter and payout audit.
   *
   * Returns false when the completion is no longer pending — a dispute or
   * another approval got there first. The completion is moved with ONE
   * conditional update, so of a dispute and an approval racing on the same
   * row exactly one wins; the old update-by-id let an approval overwrite a
   * dispute that had landed a moment before it. Nothing else is written, and
   * no event is emitted, by the loser.
   */
  async approveCompletion(input: {
    completionId: string;
    postId: string;
    postTitle: string;
    providerId: string;
    clientUserId: string;
    /** 'admin': Help24 staff approved it from the dashboard (migration 144). */
    by: 'client' | 'system' | 'admin';
  }): Promise<boolean> {
    const { data: moved, error } = await this.supabase.client
      .from('job_completions')
      .update({ status: 'approved', reviewed_at: new Date().toISOString(), approved_by: input.by })
      .eq('id', input.completionId)
      .eq('status', 'pending_approval')
      .select('id');
    if (error) {
      this.logger.error(`[JOBS] approve completion=${input.completionId} failed: ${error.message}`);
      throw new BadRequestException('Could not approve this job just now.');
    }
    if (!moved || moved.length === 0) {
      this.logger.warn(`[JOBS] approve completion=${input.completionId} lost — no longer pending (by=${input.by})`);
      return false;
    }

    // A dispute that lands after the completion moved still owns the post's
    // status; never paint 'completed' over it.
    await this.supabase.client
      .from('posts')
      .update({ status: 'completed' })
      .eq('id', input.postId)
      .neq('status', 'disputed');

    // job.approved → EventProcessorService calls releasePayout() in the
    // background; if the payout fails the event retries every 60 s.
    void this.events.emit({
      type: EVENT_TYPES.JOB_APPROVED,
      actorUserId: input.by === 'client' ? input.clientUserId : undefined,
      entityType: 'job_completion',
      entityId: input.completionId,
      payload: {
        post_id:     input.postId,
        post_title:  input.postTitle,
        provider_id: input.providerId,
        buyer_id:    input.clientUserId,
        approved_by: input.by,
      },
    });
    this.logger.log(`[JOBS] completion=${input.completionId} approved by=${input.by} post=${input.postId}`);
    return true;
  }

  private async getPendingCompletion(postId: string) {
    const { data } = await this.supabase.client
      .from('job_completions')
      .select('id')
      .eq('post_id', postId)
      .eq('status', 'pending_approval')
      .maybeSingle();

    if (!data) {
      throw new BadRequestException('No pending completion request found for this job.');
    }
    return data;
  }
}
