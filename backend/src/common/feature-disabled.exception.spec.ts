import { ArgumentsHost, Logger, ServiceUnavailableException } from '@nestjs/common';
import { AllExceptionsFilter } from './all-exceptions.filter';
import { FEATURE_DISABLED_LOCAL, FeatureDisabledException } from './feature-disabled.exception';

/**
 * A deliberate "switched off" is still a 503 with the same body (apps read the
 * status as the off signal), but it is not logged as an ERROR. An outage 503
 * still is. Owner decision 2026-12-05: payout destinations put two ERROR lines
 * in the log on every app open while switched off.
 */
function run(exception: unknown) {
  const json = jest.fn();
  const response = {
    headersSent: false,
    locals: {} as Record<string, unknown>,
    setHeader: jest.fn(),
    status: jest.fn().mockReturnThis(),
    json,
  };
  const host = {
    switchToHttp: () => ({
      getResponse: () => response,
      getRequest: () => ({ method: 'GET', url: '/payout-destinations?user_id=u1' }),
    }),
  } as unknown as ArgumentsHost;
  new AllExceptionsFilter().catch(exception, host);
  return { response, json };
}

let errorSpy: jest.SpyInstance;
let logSpy: jest.SpyInstance;
beforeEach(() => {
  errorSpy = jest.spyOn(Logger.prototype, 'error').mockImplementation(() => undefined);
  logSpy = jest.spyOn(Logger.prototype, 'log').mockImplementation(() => undefined);
});
afterEach(() => jest.restoreAllMocks());

describe('FeatureDisabledException', () => {
  it('answers 503 with the same message, logged as INFO, and tells the access log', () => {
    const { response, json } = run(new FeatureDisabledException('Payout destinations are not enabled on this server yet.'));
    expect(response.status).toHaveBeenCalledWith(503);
    expect(json).toHaveBeenCalledWith(
      expect.objectContaining({ statusCode: 503, message: 'Payout destinations are not enabled on this server yet.' }),
    );
    expect(errorSpy).not.toHaveBeenCalled();
    expect(logSpy).toHaveBeenCalled();
    expect(response.locals[FEATURE_DISABLED_LOCAL]).toBe(true);
  });

  it('a real outage 503 is still an ERROR', () => {
    const { response } = run(new ServiceUnavailableException('database down'));
    expect(response.status).toHaveBeenCalledWith(503);
    expect(errorSpy).toHaveBeenCalled();
    expect(response.locals[FEATURE_DISABLED_LOCAL]).toBeUndefined();
  });
});
