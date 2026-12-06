import { ArrayMaxSize, ArrayMinSize, IsArray, IsBoolean, IsEmail, IsIn, IsInt, IsOptional, IsString, IsUUID, Matches, MaxLength } from 'class-validator';

/** GET /admin/support/conversations */
export class ListConversationsQueryDto {
  @IsOptional()
  @IsIn(['open', 'waiting', 'closed'])
  status?: 'open' | 'waiting' | 'closed';

  @IsOptional()
  @IsIn(['support', 'general', 'security', 'dataprotection'])
  label?: 'support' | 'general' | 'security' | 'dataprotection';

  /** Migration 150: only unread conversations, or the Junk folder. */
  @IsOptional()
  @IsIn(['unread', 'junk'])
  folder?: 'unread' | 'junk';

  /** Search: name, email, subject, reference and message text. */
  @IsOptional()
  @IsString()
  @MaxLength(100)
  q?: string;
}

/** A reply or an internal note. Trimmed and checked again in the service. */
export class SupportTextDto {
  @IsString()
  @MaxLength(10000)
  body: string;
}

export class SupportStatusDto {
  @IsIn(['open', 'waiting', 'closed'])
  status: 'open' | 'waiting' | 'closed';
}

/** Write to someone first. */
export class StartConversationDto {
  @IsEmail()
  @MaxLength(320)
  email: string;

  @IsString()
  @MaxLength(200)
  subject: string;

  @IsString()
  @MaxLength(10000)
  body: string;

  /**
   * Which inbox it comes from: support@ as Help24 Support (default),
   * security@ as Help24 Security, or dataprotection@ as Help24 Data Protection.
   * The member's reply comes back to the same one.
   */
  @IsOptional()
  @IsIn(['support', 'security', 'dataprotection'])
  from?: 'support' | 'security' | 'dataprotection';
}

/**
 * What workers/help24-mail posts: the email as base64 JSON, signed with the
 * shared secret over "<timestamp>.<payload>" (support-rules.ts).
 */
export class InboundDeliveryDto {
  @IsInt()
  timestamp: number;

  @IsString()
  @MaxLength(100000)
  @Matches(/^[A-Za-z0-9+/]+={0,2}$/)
  payload: string;

  @Matches(/^[0-9a-f]{64}$/)
  signature: string;
}

/** "Mark as read" / "Mark as unread". */
export class SupportReadDto {
  @IsBoolean()
  read: boolean;
}

/** "Move to junk" / "Not junk". */
export class SupportJunkDto {
  @IsBoolean()
  junk: boolean;
}

/** One action on several conversations at once. */
export class SupportBulkDto {
  @IsArray()
  @ArrayMinSize(1)
  @ArrayMaxSize(200)
  @IsUUID('all', { each: true })
  ids: string[];

  @IsIn(['read', 'unread', 'junk', 'unjunk', 'close', 'reopen'])
  action: 'read' | 'unread' | 'junk' | 'unjunk' | 'close' | 'reopen';
}
