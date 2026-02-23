/* =========================================
   OTP HELPERS
   ========================================= */

CREATE OR ALTER PROCEDURE dbo.usp_Otp_CreateChallenge
    @SessionId      uniqueidentifier,
    @ToEmail        nvarchar(320),
    @TtlMinutes     int = 5
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @OtpChallengeId uniqueidentifier = NEWID();
    DECLARE @Salt varbinary(16) = CRYPT_GEN_RANDOM(16);
	Declare @ErrorCode Int, @ErrorMessage Varchar(255), @Module Varchar(72), @Subject Varchar(2000), @Body Varchar(MAX), @Status TinyInt

    -- 6-digit OTP (000000-999999)
    DECLARE @rnd int = ABS(CHECKSUM(CRYPT_GEN_RANDOM(4))) % 1000000;
    DECLARE @otp varchar(6) = RIGHT('000000' + CONVERT(varchar(6), @rnd), 6);

    DECLARE @hash varbinary(32) =
        HASHBYTES('SHA2_256', @Salt + CONVERT(varbinary(20), @otp));

    DECLARE @expires datetime2(3) = DATEADD(minute, @TtlMinutes, sysutcdatetime());

    INSERT INTO dbo.CallerVerificationOtp
    (
        OtpChallengeId, SessionId, ExpiresAtUtc, Salt, OtpHash
    )
    VALUES
    (
        @OtpChallengeId, @SessionId, @expires, @Salt, @hash
    );

	
    -- Outbox for sending OTP (email per your flow). Do NOT log OTP anywhere else.
    INSERT INTO dbo.OutboxEmail(SessionId, ToEmail, Subject, Body)
    VALUES
    (
        @SessionId,
        @ToEmail,
        N'Your verification code',
        N'Your one-time verification code is: ' + @otp + N'. It expires in ' + CONVERT(nvarchar(10), @TtlMinutes) + N' minutes.'
    );
	

	/*
	Select	@Module		= 'PowerAgent - DGC',
			@Subject	= 'Your verification code',
			@Body		= 'Your one-time verification code is: ' + @otp + N'. It expires in ' + CONVERT(nvarchar(10), @TtlMinutes) + N' minutes.',
			@Status		= 1

	Execute [PowerAgentCommon].[EMAIL].usp_api_EMails
		@Mode = 0, -- 0 - Insert , 1 - Update Email Status, 2- (Use it if required), 3 - Select the Queued emails
		@LogId = 0,			
		@Module = @Module,
		@Subject = @Subject,
		@Body = @Body,	
		@From = NULL,
		@To = @ToEmail,	
		@CC = NULL,	
		@BCC = NULL,														
		@Status = @Status, -- 0 - Inactive, 1 - Queued, 5 - Sent
		@RetryAttempts = NULL,
		@ErrorCode  = @ErrorCode output,
		@ErrorMessage = @ErrorMessage output
	*/

    -- Update session
    UPDATE dbo.CallerVerificationSession
    SET
        OtpChallengeId = @OtpChallengeId,
        OtpAttempts = 0,
        UpdatedAtUtc = sysutcdatetime()
    WHERE SessionId = @SessionId;

    --SELECT @OtpChallengeId AS OtpChallengeId, @expires AS ExpiresAtUtc;
END;
GO