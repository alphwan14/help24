import { Body, Controller, Get, GoneException, HttpCode, HttpStatus, Param, Post, Put, Query } from '@nestjs/common';
import { IsString, IsUUID } from 'class-validator';
import { JobsService } from './jobs.service';
import { ServiceRecordsService } from './service-records.service';
import { MarkCompleteDto } from './dto/mark-complete.dto';
import { ApproveDto } from './dto/client-decision.dto';
import { SelectProviderDto } from './dto/select-provider.dto';
import { HireAgainAcceptDto, HireAgainCloseDto, HireAgainRequestDto, ProviderLabelDto } from './dto/hire-again.dto';
import { HireAgainService } from './hire-again.service';
import { RateLimit } from '../common/rate-limit/rate-limit.decorator';
import { Auth, Public } from '../common/auth/auth.decorator';
import { Restrict } from '../moderation/restrict.decorator';

class NotifyApplicationDto {
  @IsUUID()
  post_id: string;

  @IsString()
  applicant_user_id: string;
}

@Controller('jobs')
export class JobsController {
  constructor(
    private readonly jobs: JobsService,
    private readonly serviceRecords: ServiceRecordsService,
    private readonly hireAgain: HireAgainService,
  ) {}

  /** Called by mobile app after a provider submits an application — notifies the post author. */
  @Post('notify-application')
  @HttpCode(HttpStatus.NO_CONTENT)
  @RateLimit('jobs:action')
  // The caller IS the applicant; the notification goes to the post author.
  // Unbound, this is a push-notification injector: name any applicant and any
  // post, and the author's phone buzzes with an application that never happened.
  @Auth('body.applicant_user_id')
  // A restricted applicant cannot insert the application (migration 116), so
  // this push would announce one that never happened.
  @Restrict('apply')
  notifyApplication(@Body() dto: NotifyApplicationDto) {
    return this.jobs.notifyApplication(dto);
  }

  /** Client selects a provider — assigns them to the post, emits event, notifies provider. */
  @Post('select-provider')
  @RateLimit('jobs:action')
  // ⚠️ BIND `client_user_id` ONLY. `provider_id` on this DTO names the person
  // being SELECTED, not the caller — binding it would let anyone assign
  // themselves to any open job, which is an authorization hole created BY the
  // authorization layer. The service checks post.author_user_id ===
  // client_user_id; making that field trustworthy is the whole fix.
  @Auth('body.client_user_id')
  @Restrict('hire')
  selectProvider(@Body() dto: SelectProviderDto) {
    return this.jobs.selectProvider(dto);
  }

  // ── Hire again ─────────────────────────────────────────────────────────────

  /**
   * Can the caller hire this provider again, and with what (last job, last
   * price, any request still waiting). Shows the button; writes nothing.
   */
  @Get('hire-again/options')
  @RateLimit('jobs:read')
  // The answer is about the caller's own past jobs, so the caller must BE
  // user_id, not merely be signed in.
  @Auth('query.user_id')
  hireAgainOptions(@Query('user_id') userId: string, @Query('provider_id') providerId: string) {
    return this.hireAgain.options(userId, providerId);
  }

  /**
   * My providers: the people the caller finished paid jobs with (with the
   * last job, its price, and any request waiting), then the providers they
   * saved but have not hired. Read-only.
   */
  @Get('my-providers')
  @RateLimit('jobs:read')
  // Names who the caller has hired and what they paid: the caller must BE user_id.
  @Auth('query.user_id')
  myProviders(@Query('user_id') userId: string) {
    return this.hireAgain.myProviders(userId);
  }

  /**
   * The caller's private label for a provider (migration 149). Seen only by
   * the caller, beside the real name on My providers. Not restricted: it is a
   * private note that reaches nobody.
   */
  @Put('provider-label')
  @RateLimit('jobs:action')
  @Auth('body.user_id')
  setProviderLabel(@Body() dto: ProviderLabelDto) {
    return this.hireAgain.setLabel(dto.user_id, dto.provider_id, dto.label);
  }

  /** The customer sends a new job straight to a provider they finished one with. */
  @Post('hire-again')
  @RateLimit('jobs:action')
  // Bind the customer only. The provider comes from the customer's own earlier
  // job, never from the body, so nobody can be named as the recipient.
  @Auth('body.client_user_id')
  @Restrict('hire')
  requestHireAgain(@Body() dto: HireAgainRequestDto) {
    return this.hireAgain.request(dto);
  }

  /** The provider accepts a Hire again request, which makes it payable. */
  @Post(':postId/hire-again/accept')
  @RateLimit('jobs:action')
  @Auth('body.provider_user_id')
  // Accepting is applying for the job, so the same restriction closes it.
  @Restrict('apply')
  acceptHireAgain(@Param('postId') postId: string, @Body() dto: HireAgainAcceptDto) {
    return this.hireAgain.accept(postId, dto.provider_user_id, dto.price);
  }

  /**
   * The provider declines, or the customer withdraws, before anyone has paid.
   * Deliberately NOT restricted: backing out of a request creates nothing, and
   * a restriction must never leave a member stuck in a job they cannot leave.
   */
  @Post(':postId/hire-again/close')
  @RateLimit('jobs:action')
  @Auth('body.user_id')
  closeHireAgain(@Param('postId') postId: string, @Body() dto: HireAgainCloseDto) {
    return this.hireAgain.close(postId, dto.user_id);
  }

  /** Provider marks the job as done — creates a completion request. */
  @Post('mark-complete')
  @RateLimit('jobs:action')
  // Gates the escrow release request. jobs.service compares this against
  // post.selected_provider_id.
  @Auth('body.provider_user_id')
  // Blocked for suspended/banned providers: a completion request nudges the
  // client to release escrow to them. Approving (below) is deliberately NOT
  // restricted — it pays a provider and settles an obligation that exists.
  @Restrict('complete')
  markComplete(@Body() dto: MarkCompleteDto) {
    return this.jobs.markComplete(dto);
  }

  /** Client approves the completion → triggers payout. */
  @Post('approve')
  @RateLimit('jobs:action')
  // THE HIGHEST-VALUE BINDING ON THIS API. Approval emits
  // payment.payout_requested, which releases escrowed money to the provider.
  // The service already refuses unless post.author_user_id === client_user_id;
  // until this binding, that field was chosen by the caller.
  @Auth('body.client_user_id')
  approve(@Body() dto: ApproveDto) {
    return this.jobs.approve(dto);
  }

  /**
   * DEPRECATED. The legacy dispute-creation path is removed (Sprint 1, Phase 1.5)
   * so the 'disputed' lifecycle state has a single authoritative writer. Disputes
   * are now raised through the arbitration centre: POST /disputes/create.
   */
  @Post('dispute')
  @RateLimit('jobs:action')
  // Answers 410 unconditionally and touches nothing — there is no state to
  // protect, and requiring a token would only turn a clear "update your app"
  // into a misleading "sign in".
  @Public('Removed endpoint. Answers 410 Gone to every caller and reads no state.')
  dispute(): never {
    throw new GoneException(
      'POST /jobs/dispute is removed. Update the app — disputes are now raised via POST /disputes/create.',
    );
  }

  /** Get the latest job completion status for a post. */
  @Get(':postId/status')
  @RateLimit('jobs:read')
  // No identity field to bind — the handler takes only a post id — but
  // completion state is private to the two parties, so the route still requires
  // a signed-in caller rather than serving it to anyone with a post id.
  // Narrowing further (to the actual participants) needs a service-level change
  // and is called out in the security review rather than smuggled in here.
  @Auth()
  getStatus(@Param('postId') postId: string) {
    return this.jobs.getJobStatus(postId);
  }

  /**
   * Participant-scoped job lifecycle aggregate (payment + completion + dispute +
   * timeline) that drives the mobile Job Lifecycle Detail screen. The caller's
   * Firebase UID is passed as ?user_id= and must be the client or selected provider.
   */
  @Get(':postId/lifecycle')
  @RateLimit('jobs:read')
  // The service already requires this to be the client or selected provider —
  // binding is what stops the caller nominating whichever of the two they
  // please and reading the full payment, completion and dispute history.
  @Auth('query.user_id')
  getLifecycle(@Param('postId') postId: string, @Query('user_id') userId: string) {
    return this.jobs.getLifecycle(postId, userId);
  }

  /**
   * Service Records — the caller's job history from one side of the deal.
   * ?role=client is "My Services" (jobs they paid for); ?role=provider is
   * "My Work" (jobs they were selected for). Read-only; writes nothing.
   *
   * Declared ahead of the ':postId/...' routes purely for readability — it is a
   * single-segment path and cannot be captured by the two-segment ones.
   */
  @Get('history')
  @RateLimit('jobs:read')
  // Same binding as the lifecycle route: the history names counterparties and
  // amounts, so the caller must BE the user whose history is served, not merely
  // be signed in and willing to type someone else's id.
  @Auth('query.user_id')
  getHistory(
    @Query('user_id') userId: string,
    @Query('role') role: string,
    @Query('limit') limit?: string,
    @Query('offset') offset?: string,
  ) {
    return this.serviceRecords.listHistory(userId, role as 'client' | 'provider', {
      limit: limit ? Number(limit) : undefined,
      offset: offset ? Number(offset) : undefined,
    });
  }

  /**
   * The Help24 platform receipt for a job. Issued lazily and idempotently the
   * first time it is asked for, and only once the payment has actually moved
   * money — a pending or failed payment gets a reason, not a receipt number.
   */
  @Get(':postId/receipt')
  @RateLimit('jobs:read')
  // A receipt names both parties, the amount and (for the payer) the M-Pesa
  // reference. The service re-checks participation; this binding is what makes
  // the user_id it checks trustworthy.
  @Auth('query.user_id')
  getReceipt(@Param('postId') postId: string, @Query('user_id') userId: string) {
    return this.serviceRecords.getReceipt(postId, userId);
  }

  /**
   * Archive (soft delete) a post. Author-only, policy-enforced: blocked while
   * funds are in escrow or a dispute is active. Never hard-deletes — all history
   * (reviews, reputation, escrow, disputes, chats) is preserved.
   */
  @Post(':postId/archive')
  @RateLimit('jobs:action')
  // Author-only soft delete; the service compares against post.author_user_id.
  @Auth('body.user_id')
  archive(@Param('postId') postId: string, @Body('user_id') userId: string) {
    return this.jobs.archivePost(postId, userId);
  }
}
