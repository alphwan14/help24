import { ServiceUnavailableException } from '@nestjs/common';

/**
 * "This feature is switched off on this server", answered on purpose.
 *
 * Still a 503 with the same body, because apps read that status as the
 * feature's off signal (mobile-app/lib/services/payout_authority.dart), and a
 * different status would break phones already in the field. What changes is
 * the logs: AllExceptionsFilter and the access log record it as INFO, not
 * ERROR. Payout destinations answered 503 on every app open while switched
 * off, two ERROR lines each time, and that noise is how a real error gets
 * missed (owner decision 2026-12-05).
 *
 * Use it ONLY for a deliberate, configured "off". A dependency that is down is
 * a real 503 and must stay an error.
 */
export class FeatureDisabledException extends ServiceUnavailableException {
  constructor(message: string) {
    super(message);
  }
}

/** Set on res.locals so the access log can tell a deliberate "off" from an outage. */
export const FEATURE_DISABLED_LOCAL = 'help24FeatureDisabled';
