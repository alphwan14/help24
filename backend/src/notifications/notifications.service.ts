import { ForbiddenException, Injectable, InternalServerErrorException, Logger, NotFoundException } from '@nestjs/common';
import { randomUUID } from 'crypto';
import { MulticastMessage } from 'firebase-admin/messaging';
import { SupabaseService } from '../supabase/supabase.service';
import { FirebaseAdminService } from './firebase-admin.service';

/**
 * Canonical notification type strings.
 * These MUST match the lifecycle routing set in mobile-app/lib/main.dart
 * (_onForegroundMessage / _onNotificationTap lifecycleTypes sets).
 */
export type NotificationType =
  | 'provider_applied'           // post author notified when someone applies
  | 'provider_selected'
  | 'payment_secured'
  | 'chat_message'               // new message in a chat conversation
  | 'completion_requested'
  | 'job_approved'
  | 'payout_released'
  | 'dispute_opened'
  | 'dispute_resolved_release'
  | 'dispute_resolved_refund'
  | 'dispute_resolved_partial'
  | 'dispute_message'             // participant/admin posted to the dispute thread
  | 'dispute_evidence_requested'  // admin asked a party for more evidence
  | 'dispute_evidence_uploaded'   // a party submitted evidence (notifies the other side + admin)
  | 'escrow_released'
  | 'materials_advance_failed'   // M-Pesa could not deliver a Materials Advance; it is still held
  | 'review_requested'           // client prompted to review after approval
  | 'review_received'            // provider notified a review arrived
  | 'job_cancelled'              // selected provider notified the client removed the job
  // Hire again (jobs/hire-again.service.ts). data = { post_id, chat_id? }.
  | 'hire_again_requested'       // provider: a past customer sent them a job
  | 'hire_again_accepted'        // customer: the provider said yes; pay to start
  | 'hire_again_declined'        // customer: the provider said no
  | 'hire_again_withdrawn'       // provider: the customer withdrew (or deleted) the request
  | 'promotion_payment_received' // promotion paid; campaign queued for review
  | 'promotion_live'             // campaign approved and now serving
  | 'promotion_rejected'         // moderation rejected the campaign
  | 'promotion_completed'        // campaign finished its purchased window
  // Request rescue (admin/marketplace): an admin told a matching provider about
  // an open request. data = { listing_id, sent_by } — deliberately not post_id
  // (see RequestRescueService). 1.0.7+ open the request; older apps open the
  // notifications list.
  | 'request_match'
  // Trust & Safety. Deliberately generic copy and EMPTY data: the reason lives
  // on the in-app account-status screen, and a report confirmation never
  // names what was reported. See moderation.service.ts.
  | 'report_received'            // reporter: we have your report
  | 'account_warning'            // a policy warning was issued
  | 'account_suspended'          // temporary suspension
  | 'account_banned'             // permanent ban
  | 'account_restricted'         // messaging or marketplace restriction
  | 'account_restored'           // a restriction was lifted
  | 'content_removed'            // one of the user's listings was hidden
  // Provider vetting (migration 135). data = { screen: 'verification', kind, status }.
  | 'verification_approved'      // ID / receipt / certificate accepted
  | 'verification_rejected'      // a submission was turned down, with the reason
  // Message Help24 (migration 142): staff answered the member's in-app support
  // thread. data = { conversation_id, screen: 'support' }; the app opens the thread.
  | 'support_reply';

export interface NotificationPayload {
  userId: string;
  type: NotificationType;
  title: string;
  body: string;
  data?: Record<string, string>;
  /** Android notification tag — messages with the same tag replace the existing
   *  notification instead of stacking (use chatId to group per conversation). */
  androidTag?: string;
}

@Injectable()
export class NotificationsService {
  private readonly logger = new Logger(NotificationsService.name);

  constructor(
    private readonly supabase: SupabaseService,
    private readonly firebaseAdmin: FirebaseAdminService,
  ) {}

  /**
   * Persist an in-app notification and fire a FCM push.
   * Both are best-effort — failures are logged but never bubble up.
   */
  async send(payload: NotificationPayload): Promise<void> {
    this.logger.log(`[NOTIFY][EVENT_RECEIVED] type=${payload.type} userId=${payload.userId}`);
    await Promise.all([
      this.persistInApp(payload),
      this.sendFcm(payload),
    ]);
  }

  /** Send to multiple users in parallel. */
  async sendMany(payloads: NotificationPayload[]): Promise<void> {
    await Promise.all(payloads.map((p) => this.send(p)));
  }

  // ── Internal ──────────────────────────────────────────────────────────────

  private async persistInApp(payload: NotificationPayload): Promise<void> {
    this.logger.log(`[NOTIFY][DB_INSERT] type=${payload.type} userId=${payload.userId}`);
    const { error } = await this.supabase.client
      .from('notifications')
      .insert({
        user_id: payload.userId,
        type:    payload.type,
        title:   payload.title,
        body:    payload.body,
        data:    payload.data ?? {},
      });

    if (error) {
      this.logger.error(
        `[NOTIFY][DB_ERROR] type=${payload.type} userId=${payload.userId} — ${error.message}`,
      );
    } else {
      this.logger.log(`[NOTIFY][DB_SUCCESS] type=${payload.type} userId=${payload.userId}`);
    }
  }

  private async sendFcm(payload: NotificationPayload): Promise<void> {
    if (!this.firebaseAdmin.isReady) {
      this.logger.warn('[FCM][SKIP] Firebase Admin not initialized — push skipped');
      return;
    }

    const messaging = this.firebaseAdmin.getMessaging();
    if (!messaging) {
      this.logger.warn('[FCM][SKIP] getMessaging() returned null');
      return;
    }

    // 1. Read tokens from the dedicated fcm_tokens table.
    const { data: tokenRows, error: tokenErr } = await this.supabase.client
      .from('fcm_tokens')
      .select('token')
      .eq('user_id', payload.userId);

    if (tokenErr) {
      this.logger.error(
        `[FCM][TOKEN_QUERY_ERROR] fcm_tokens query failed for userId=${payload.userId} — ${tokenErr.message} (code=${tokenErr.code})`,
      );
    }

    // Dedupe: a device that re-registered can leave duplicate token rows, which
    // would send the same push twice. Set() collapses them to one delivery.
    let tokens: string[] = [
      ...new Set(
        (tokenRows ?? []).map((r: { token: string }) => r.token).filter(Boolean),
      ),
    ];

    // Which store these tokens came from decides where stale ones get pruned.
    // Deleting a legacy token from `fcm_tokens` is a no-op, which is how nine
    // dead tokens survived on one account (§L4).
    let tokenSource: 'table' | 'legacy' = 'table';

    this.logger.log(
      `[FCM][TOKENS_TABLE] userId=${payload.userId} rows=${tokenRows?.length ?? 0} valid=${tokens.length}`,
    );

    // 2. Fallback: legacy users.fcm_tokens JSONB (for devices that haven't updated yet).
    if (tokens.length === 0) {
      const { data: user, error: legacyErr } = await this.supabase.client
        .from('users')
        .select('fcm_tokens')
        .eq('id', payload.userId)
        .single();
      if (legacyErr) {
        this.logger.warn(
          `[FCM][LEGACY_QUERY_ERROR] users.fcm_tokens query failed for userId=${payload.userId} — ${legacyErr.message}`,
        );
      }
      const legacy = Array.isArray(user?.fcm_tokens) ? (user.fcm_tokens as string[]) : [];
      tokens = [...new Set(legacy.filter(Boolean))];
      tokenSource = 'legacy';
      this.logger.log(
        `[FCM][LEGACY_TOKENS] userId=${payload.userId} legacy_count=${legacy.length} valid=${tokens.length}`,
      );
    }

    this.logger.log(
      `[FCM][TOKEN_COUNT] userId=${payload.userId} type=${payload.type} tokens=${tokens.length}`,
    );

    if (tokens.length === 0) {
      this.logger.log(`[FCM][SKIP] no registered tokens for userId=${payload.userId}`);
      return;
    }

    try {
      // Chat messages use data-only on Android so the Flutter background isolate
      // can display MessagingStyle (accumulated thread).  If we include an
      // android.notification field, the FCM SDK auto-displays using `tag`
      // replacement — each new message wipes the previous one from the tray.
      // Data-only messages trigger onBackgroundMessage() where Flutter builds
      // the full MessagingStyle notification from its persistent cache.
      //
      // iOS still needs a visible push; we supply it via apns.payload.aps.alert
      // so the user receives a banner regardless of app state.
      const isChatMessage = payload.type === 'chat_message';

      const message: MulticastMessage = {
        tokens,

        // Top-level notification: used by iOS and as fallback for non-chat events.
        // Omitted for chat on Android (handled by background isolate instead).
        ...(!isChatMessage
          ? { notification: { title: payload.title, body: payload.body } }
          : {}),

        data: {
          type: payload.type,
          // Embed human-readable fields in data so the background isolate can
          // read them without a separate DB query.
          ...(isChatMessage
            ? { sender_name: payload.title, message_preview: payload.body }
            : {}),
          ...(payload.data ?? {}),
        },

        android: {
          priority: 'high',
          // Chat: no android.notification → no auto-display → background isolate takes over.
          // Other events: standard channel + optional tag-based replacement.
          ...(!isChatMessage
            ? {
                notification: {
                  channelId: 'help24_high_importance',
                  sound: 'default',
                  ...(payload.androidTag ? { tag: payload.androidTag } : {}),
                },
              }
            : {}),
        },

        apns: {
          payload: {
            aps: {
              // iOS banner for all notification types including chat.
              alert: { title: payload.title, body: payload.body },
              sound: 'default',
              badge: 1,
              // content-available lets iOS wake the app for background processing.
              ...(isChatMessage ? { 'content-available': 1 } : {}),
            },
          },
        },
      };

      // For chat, assert the payload carries NO notification block on any layer —
      // Android must never auto-display; the Flutter background isolate is the
      // sole renderer. This log makes a regression here obvious in production.
      if (isChatMessage) {
        this.logger.log(
          `[FCM][CHAT_DATA_ONLY] userId=${payload.userId} ` +
          `topLevelNotification=${'notification' in message} ` +
          `androidNotification=${!!(message.android && 'notification' in message.android)} ` +
          `emitter=nestjs`,
        );
      }

      this.logger.log(
        `[FCM][SEND] type=${payload.type} userId=${payload.userId} tokens=${tokens.length}`,
      );

      const response = await messaging.sendEachForMulticast(message);

      this.logger.log(
        `[FCM][SUCCESS] type=${payload.type} successCount=${response.successCount} failureCount=${response.failureCount}`,
      );

      // Identify and remove invalid tokens so they don't clog future sends.
      const invalidTokens: string[] = [];
      response.responses.forEach((r, idx) => {
        if (!r.success) {
          const code = r.error?.code ?? 'unknown';
          this.logger.warn(
            `[FCM][FAILURE] token[${idx}] code=${code} msg=${r.error?.message ?? ''} userId=${payload.userId}`,
          );
          if (
            code === 'messaging/registration-token-not-registered' ||
            code === 'messaging/invalid-registration-token'
          ) {
            invalidTokens.push(tokens[idx]);
          }
        }
      });

      if (invalidTokens.length > 0) {
        this.logger.log(
          `[FCM][CLEANUP] removing ${invalidTokens.length} stale token(s) for ` +
            `userId=${payload.userId} source=${tokenSource}`,
        );
        if (tokenSource === 'table') {
          await this.supabase.client
            .from('fcm_tokens')
            .delete()
            .eq('user_id', payload.userId)
            .in('token', invalidTokens);
        } else {
          // Legacy JSONB: rewrite the array without the dead entries. Re-read
          // rather than reuse `tokens`, so a token registered between the send
          // and this write is not dropped.
          const dead = new Set(invalidTokens);
          const { data: fresh } = await this.supabase.client
            .from('users')
            .select('fcm_tokens')
            .eq('id', payload.userId)
            .single();
          const current = Array.isArray(fresh?.fcm_tokens)
            ? (fresh.fcm_tokens as string[])
            : [];
          const surviving = [...new Set(current.filter((t) => t && !dead.has(t)))];
          const { error: pruneErr } = await this.supabase.client
            .from('users')
            .update({ fcm_tokens: surviving })
            .eq('id', payload.userId);
          if (pruneErr) {
            this.logger.warn(
              `[FCM][CLEANUP_LEGACY_FAILED] userId=${payload.userId} — ${pruneErr.message}`,
            );
          } else {
            this.logger.log(
              `[FCM][CLEANUP_LEGACY] userId=${payload.userId} ` +
                `${current.length} → ${surviving.length} token(s)`,
            );
          }
        }
      }
    } catch (err) {
      this.logger.error(
        `[FCM][ERROR] type=${payload.type} userId=${payload.userId} — ${err instanceof Error ? err.message : String(err)}`,
      );
    }
  }

  // ── Chat notification actions (Reply, Mark as read) ────────────────────────

  /**
   * The chat's two participants, or null when the chat does not exist or
   * [userId] is not one of them. This client bypasses RLS, so this is the
   * check the chat_messages_participant policy (migration 061) made when the
   * app wrote directly.
   */
  private async chatFor(chatId: string, userId: string): Promise<{ user1: string; user2: string } | null> {
    const { data: chat, error } = await this.supabase.client
      .from('chats')
      .select('user1, user2')
      .eq('id', chatId)
      .maybeSingle();
    if (error || !chat) return null;
    const user1 = chat.user1 as string;
    const user2 = chat.user2 as string;
    return userId === user1 || userId === user2 ? { user1, user2 } : null;
  }

  /** Mark [userId]'s incoming messages in [chatId] seen and zero their count,
   *  as ChatServiceSupabase.markMessagesSeen does when the chat is opened. */
  async markChatRead(params: { chatId: string; userId: string }): Promise<{ ok: boolean }> {
    const chat = await this.chatFor(params.chatId, params.userId);
    if (!chat) throw new NotFoundException('Chat not found');
    const { error } = await this.supabase.client
      .from('chat_messages')
      .update({ status: 'seen', seen_at: new Date().toISOString() })
      .eq('chat_id', params.chatId)
      .neq('sender_id', params.userId)
      .neq('status', 'seen');
    if (error) {
      this.logger.warn(`[NOTIFY][CHAT_READ] chatId=${params.chatId} failed: ${error.message}`);
      throw new InternalServerErrorException('Could not mark the chat read');
    }
    const countCol = chat.user1 === params.userId ? 'user1_unread_count' : 'user2_unread_count';
    const { error: countErr } = await this.supabase.client
      .from('chats')
      .update({ [countCol]: 0 })
      .eq('id', params.chatId);
    if (countErr) this.logger.warn(`[NOTIFY][CHAT_READ] unread count not reset: ${countErr.message}`);
    return { ok: true };
  }

  /** One text reply from the notification: stored, previewed, pushed, read. */
  async replyToChat(params: {
    chatId: string;
    senderId: string;
    content: string;
    messageId?: string;
  }): Promise<{ ok: boolean; id: string }> {
    const chat = await this.chatFor(params.chatId, params.senderId);
    if (!chat) throw new NotFoundException('Chat not found');
    const id = params.messageId ?? randomUUID();
    const { error } = await this.supabase.client.from('chat_messages').insert({
      id,
      chat_id: params.chatId,
      sender_id: params.senderId,
      content: params.content,
      type: 'text',
    });
    // 23505: this id is already stored, i.e. a retry of a reply that went.
    if (error && error.code !== '23505') {
      this.logger.warn(`[NOTIFY][CHAT_REPLY] chatId=${params.chatId} refused: ${error.code} ${error.message}`);
      // The moderation trigger (migration 116) refuses a restricted sender.
      if (error.code === '42501' || error.code === 'P0001') throw new ForbiddenException('You cannot send messages right now');
      throw new InternalServerErrorException('Could not send the reply');
    }
    const preview = params.content.length > 100 ? `${params.content.slice(0, 100)}…` : params.content;
    const { error: chatErr } = await this.supabase.client
      .from('chats')
      .update({ last_message: preview, updated_at: new Date().toISOString() })
      .eq('id', params.chatId);
    if (chatErr) this.logger.warn(`[NOTIFY][CHAT_REPLY] preview not updated: ${chatErr.message}`);
    if (!error) {
      await this.sendChatNotification({ chatId: params.chatId, senderId: params.senderId, messagePreview: params.content })
        .catch((e) => this.logger.warn(`[NOTIFY][CHAT_REPLY] push failed: ${e?.message ?? e}`));
    }
    await this.markChatRead({ chatId: params.chatId, userId: params.senderId })
      .catch((e) => this.logger.warn(`[NOTIFY][CHAT_REPLY] read not marked: ${e?.message ?? e}`));
    return { ok: true, id };
  }

  // ── Chat message notifications ─────────────────────────────────────────────

  /**
   * Called by NotificationsController POST /notifications/chat-message.
   * Looks up the chat's participants, resolves the recipient, inserts a bell
   * notification, and fires an FCM push tagged with chatId (Android groups all
   * messages from the same conversation into a single notification slot).
   */
  async sendChatNotification(params: {
    chatId: string;
    senderId: string;
    messagePreview: string;
  }): Promise<{ ok: boolean; message: string }> {
    this.logger.log(
      `[NOTIFY][CHAT_DB_INSERT] chatId=${params.chatId} senderId=${params.senderId}`,
    );

    // 1. Resolve recipient from chat participants.
    const { data: chat, error: chatErr } = await this.supabase.client
      .from('chats')
      .select('user1, user2, post_id')
      .eq('id', params.chatId)
      .single();

    if (chatErr || !chat) {
      this.logger.warn(`[NOTIFY][CHAT_DB_INSERT] chat not found chatId=${params.chatId} — ${chatErr?.message ?? 'null row'}`);
      return { ok: false, message: 'Chat not found' };
    }

    const user1 = chat.user1 as string;
    const user2 = chat.user2 as string;

    if (params.senderId !== user1 && params.senderId !== user2) {
      this.logger.warn(
        `[NOTIFY][CHAT_DB_INSERT] sender=${params.senderId} is not a participant of chat=${params.chatId}`,
      );
      return { ok: false, message: 'Sender is not a participant of this chat' };
    }

    const recipientId = params.senderId === user1 ? user2 : user1;
    const postId      = chat.post_id as string | null;

    // 2. Resolve BOTH participant display names in one query so we can label
    //    every message in the thread (not just the latest sender).
    const { data: participants } = await this.supabase.client
      .from('users')
      .select('id, name, avatar_url, profile_image')
      .in('id', [user1, user2]);

    const nameById: Record<string, string> = {};
    let senderAvatar = '';
    for (const p of participants ?? []) {
      nameById[p.id as string] = ((p.name as string | null) ?? '').trim() || 'Someone';
      if (p.id === params.senderId) {
        senderAvatar = ((p.avatar_url as string | null) || (p.profile_image as string | null) || '').trim();
      }
    }
    const senderName = nameById[params.senderId] ?? 'Someone';

    // 3. Build the recent thread server-side and ship it in the payload.
    //    This makes Android MessagingStyle threading DETERMINISTIC — the
    //    background isolate renders the thread straight from this array
    //    instead of an unreliable cross-isolate SharedPreferences cache
    //    (which silently fails to accumulate on many devices, causing each
    //    new push to replace the previous one instead of expanding it).
    const previewFor = (content: unknown, mtype: unknown): string => {
      const c = typeof content === 'string' ? content.trim() : '';
      if (c) return c.slice(0, 100);
      switch (mtype) {
        case 'image':    return '📷 Photo';
        case 'file':     return '📎 File';
        case 'location': return '📍 Location';
        default:         return 'Message';
      }
    };

    // The recipient's UNREAD messages from the sender, as WhatsApp shows them:
    // not the last N lines of the conversation, which brought back messages
    // already read and the recipient's own replies under their own name.
    // Opening the chat stamps seen_at (markMessagesSeen), so the next push
    // starts a fresh list. The 10 newest at most.
    const { data: unread } = await this.supabase.client
      .from('chat_messages')
      .select('sender_id, content, type, created_at, deleted_for_everyone')
      .eq('chat_id', params.chatId)
      .eq('sender_id', params.senderId)
      .is('seen_at', null)
      .order('created_at', { ascending: false })
      .limit(10);
    // Never empty: a read stamped in the same instant still shows this message.
    const recent = unread && unread.length > 0
      ? unread
      : [{ sender_id: params.senderId, content: params.messagePreview, type: 'text', created_at: new Date().toISOString(), deleted_for_everyone: false }];

    // Oldest→newest, skip soft-deleted, denormalise sender name + epoch ms.
    const thread = recent
      .filter((m) => m.deleted_for_everyone !== true)
      .reverse()
      .map((m) => ({
        s:  nameById[m.sender_id as string] ?? 'Someone',
        t:  previewFor(m.content, m.type),
        ts: new Date(m.created_at as string).getTime(),
      }));

    // 4. Send bell notification + FCM push to recipient.
    const preview = params.messagePreview.slice(0, 100);

    this.logger.log(
      `[NOTIFY][CHAT_BELL_CREATED] recipientId=${recipientId} senderName=${senderName} chatId=${params.chatId} threadLen=${thread.length}`,
    );

    await this.send({
      userId: recipientId,
      type:   'chat_message',
      title:  senderName,
      body:   preview,
      data: {
        chat_id:   params.chatId,
        sender_id: params.senderId,
        // Full recent thread for MessagingStyle (JSON, ~1KB — well under FCM's 4KB).
        thread:    JSON.stringify(thread),
        // The sender's photo, for the notification's avatar (the app loads it
        // through its photo CDN). Absent when they have none.
        ...(senderAvatar ? { sender_avatar: senderAvatar } : {}),
        // Emitter fingerprint: lets the Flutter client tell a legitimate push
        // (this backend, current build) apart from any push emitted by STALE
        // code — e.g. a Render deployment still running the pre-data-only build,
        // which sends a notification block and no emitter. A chat push missing
        // these fields is logged client-side as [FCM][FOREIGN_EMITTER].
        emitter:         'nestjs',
        emitter_version: 'v2',
        emitter_service: 'help24-api',
        ...(postId ? { post_id: postId } : {}),
      },
      androidTag: params.chatId, // same tag → Android replaces existing notification
    });

    return { ok: true, message: 'Chat notification sent' };
  }
}
