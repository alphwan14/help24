import { IsBoolean, IsInt, IsNotEmpty, IsOptional, IsString, Min } from 'class-validator';

export class InitiatePaymentDto {
  @IsString()
  @IsNotEmpty()
  post_id!: string;

  @IsString()
  @IsNotEmpty()
  buyer_user_id!: string;

  /**
   * Pay with Materials Advance (migration 139). Absent on every app before
   * it, which pays the normal way. Refused unless the job qualifies.
   */
  @IsOptional()
  @IsBoolean()
  materials_advance?: boolean;

  /**
   * The total the payment screen showed (GET /mpesa/quote). When present and
   * different from what would be charged, the payment is refused before any
   * M-Pesa prompt is sent. Absent on apps before it.
   */
  @IsOptional()
  @IsInt()
  @Min(1)
  expected_total?: number;
}
