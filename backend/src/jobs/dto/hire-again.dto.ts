import { IsIn, IsInt, IsNotEmpty, IsOptional, IsString, IsUUID, Length, Max, MaxLength, Min } from 'class-validator';
import { HIRE_AGAIN_LIMITS, HIRE_AGAIN_URGENCIES, HireAgainUrgency } from '../hire-again';

/** POST /jobs/hire-again: the customer sends a new job to a provider they finished one with. */
export class HireAgainRequestDto {
  /** Firebase UID of the customer. The caller; bound by @Auth. */
  @IsString()
  @IsNotEmpty()
  client_user_id!: string;

  /** The finished job this one copies (category, place, provider). */
  @IsUUID()
  from_post_id!: string;

  @IsString()
  @Length(HIRE_AGAIN_LIMITS.titleMin, HIRE_AGAIN_LIMITS.titleMax)
  title!: string;

  @IsOptional()
  @IsString()
  @MaxLength(HIRE_AGAIN_LIMITS.descriptionMax)
  description?: string;

  @IsInt()
  @Min(HIRE_AGAIN_LIMITS.minPrice)
  @Max(HIRE_AGAIN_LIMITS.maxPrice)
  price!: number;

  @IsIn(HIRE_AGAIN_URGENCIES as unknown as string[])
  urgency!: HireAgainUrgency;
}

/** POST /jobs/:postId/hire-again/accept: the provider says yes, optionally at their own price. */
export class HireAgainAcceptDto {
  /** Firebase UID of the provider the request was sent to. The caller; bound by @Auth. */
  @IsString()
  @IsNotEmpty()
  provider_user_id!: string;

  @IsOptional()
  @IsInt()
  @Min(HIRE_AGAIN_LIMITS.minPrice)
  @Max(HIRE_AGAIN_LIMITS.maxPrice)
  price?: number;
}

/** POST /jobs/:postId/hire-again/close: the provider declines, or the customer withdraws. */
export class HireAgainCloseDto {
  /** Firebase UID of whichever of the two is backing out. The caller; bound by @Auth. */
  @IsString()
  @IsNotEmpty()
  user_id!: string;
}
