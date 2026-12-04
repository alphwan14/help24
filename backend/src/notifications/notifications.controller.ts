import { BadRequestException, Body, Controller, HttpCode, HttpStatus, Logger, Post } from '@nestjs/common';
import { NotificationsService } from './notifications.service';
import { RateLimit } from '../common/rate-limit/rate-limit.decorator';
import { Auth } from '../common/auth/auth.decorator';
import { Restrict } from '../moderation/restrict.decorator';

/**
 * HTTP surface for push/bell notification operations.
 *
 * POST /notifications/chat-message
 *   Called by the Flutter app after inserting a chat_messages row.
 *   Looks up the recipient, inserts a bell notification, and sends FCM push.
 */
@Controller('notifications')
export class NotificationsController {
  private readonly logger = new Logger(NotificationsController.name);

  constructor(private readonly notifications: NotificationsService) {}

  /**
   * Notify the recipient of a new chat message.
   *
   * Body: { "chatId": "uuid", "senderId": "uid", "messagePreview": "Hello!" }
   *
   * The backend resolves recipient = the other participant in the chat.
   * Android tag is set to chatId so all messages from the same conversation
   * collapse into a single notification slot rather than stacking.
   *
   * Logs: [NOTIFY][CHAT_DB_INSERT], [NOTIFY][CHAT_BELL_CREATED]
   */
  @Post('chat-message')
  @HttpCode(HttpStatus.OK)
  @RateLimit('messaging:notify')
  // The one endpoint whose abuse lands on a THIRD PARTY rather than the server:
  // the backend resolves the recipient as the other participant in the chat and
  // fires an FCM push at their phone. With `senderId` asserted, anyone could
  // send a push that appears to come from either side of any conversation whose
  // id they knew. Bound, the sender is the person the token proves.
  @Auth('body.senderId')
  // The message itself is refused by the database (migration 116); this stops
  // the push, which would otherwise still reach the other person's phone.
  @Restrict('message')
  async chatMessage(
    @Body()
    body: {
      chatId?: string;
      senderId?: string;
      messagePreview?: string;
    },
  ) {
    if (!body?.chatId)    throw new BadRequestException('chatId is required');
    if (!body?.senderId)  throw new BadRequestException('senderId is required');

    this.logger.log(`[NOTIFY][CHAT_HTTP] chatId=${body.chatId} senderId=${body.senderId}`);

    return this.notifications.sendChatNotification({
      chatId:          body.chatId,
      senderId:        body.senderId,
      messagePreview:  body.messagePreview ?? '',
    });
  }

  /**
   * "Mark as read" on a chat notification: the reader's incoming messages in
   * the chat become seen, and their unread count goes to 0, exactly what
   * opening the chat writes. Called by the app from the notification, often
   * from a background isolate, instead of writing to Supabase directly
   * (CLAUDE.md, "Data access").
   *
   * Body: { "chatId": "uuid", "userId": "uid" }
   */
  @Post('chat-read')
  @HttpCode(HttpStatus.OK)
  @RateLimit('messaging:notify')
  // Bound: a token can only mark its own messages read.
  @Auth('body.userId')
  async chatRead(@Body() body: { chatId?: string; userId?: string }) {
    if (!body?.chatId) throw new BadRequestException('chatId is required');
    if (!body?.userId) throw new BadRequestException('userId is required');
    return this.notifications.markChatRead({ chatId: body.chatId, userId: body.userId });
  }

  /**
   * "Reply" on a chat notification: stores one text message as the reader,
   * updates the chat's preview, pushes it to the other person and marks the
   * chat read. The id is the app's, so a retried reply is the same message.
   *
   * Body: { "chatId": "uuid", "senderId": "uid", "content": "text", "messageId": "uuid" }
   */
  @Post('chat-reply')
  @HttpCode(HttpStatus.OK)
  @RateLimit('messaging:notify')
  // Bound: the sender is the person the token proves, as for chat-message.
  @Auth('body.senderId')
  // A restricted account cannot message; the database trigger (migration 116)
  // refuses the row too, this answers first.
  @Restrict('message')
  async chatReply(
    @Body() body: { chatId?: string; senderId?: string; content?: string; messageId?: string },
  ) {
    if (!body?.chatId) throw new BadRequestException('chatId is required');
    if (!body?.senderId) throw new BadRequestException('senderId is required');
    const content = (body.content ?? '').trim();
    if (!content) throw new BadRequestException('content is required');
    if (content.length > 4000) throw new BadRequestException('content is too long');
    if (body.messageId && !UUID.test(body.messageId)) throw new BadRequestException('messageId must be a uuid');
    return this.notifications.replyToChat({
      chatId: body.chatId,
      senderId: body.senderId,
      content,
      messageId: body.messageId,
    });
  }
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
