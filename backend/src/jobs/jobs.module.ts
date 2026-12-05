import { Module } from '@nestjs/common';
import { JobsService } from './jobs.service';
import { ServiceRecordsService } from './service-records.service';
import { CompletionAutoApprovalService } from './completion-auto-approval.service';
import { JobsController } from './jobs.controller';
import { HireAgainService } from './hire-again.service';
import { SupabaseModule } from '../supabase/supabase.module';
import { NotificationsModule } from '../notifications/notifications.module';
import { EventsModule } from '../events/events.module';

// MpesaModule removed — jobs.service.ts no longer calls releasePayout() directly.
// The payment.payout_requested event is handled by EventProcessorService.

@Module({
  imports: [SupabaseModule, NotificationsModule, EventsModule],
  controllers: [JobsController],
  // ServiceRecordsService is a READ layer over the same tables JobsService
  // owns. It is registered here rather than in a module of its own because a
  // service record is not a new entity — it is the existing job, read back.
  // CompletionAutoApprovalService is the review-window sweep (migration 134):
  // it approves through JobsService.approveCompletion, so it lives beside it.
  // HireAgainService sends a new job straight to a provider the customer has
  // finished a paid job with; it is a post plus an application, like any job.
  providers: [JobsService, ServiceRecordsService, CompletionAutoApprovalService, HireAgainService],
  // The dashboard's payment page approves through the same transition
  // (admin/payments, "Approve completion now").
  exports: [JobsService],
})
export class JobsModule {}
