
CREATE OR ALTER PROCEDURE dbo.usp_Otp_Verify
    @SessionId      uniqueidentifier,
    @Otp            varchar(20),
    @IsValid        bit OUTPUT,
    @FailureReason  varchar(100) OUTPUT
AS
BEGIN
    SET NOCOUNT ON;

    SET @IsValid = 0;
    SET @FailureReason = NULL;

    DECLARE @challengeId uniqueidentifier;

    SELECT @challengeId = OtpChallengeId
    FROM dbo.CallerVerificationSession
    WHERE SessionId = @SessionId;

    IF @challengeId IS NULL
    BEGIN
        SET @FailureReason = 'NO_CHALLENGE';
        RETURN;
    END

    DECLARE @salt varbinary(16),
            @hash varbinary(32),
            @expires datetime2(3),
            @attempts int,
            @maxAttempts int,
            @isConsumed bit;

    SELECT
        @salt = Salt,
        @hash = OtpHash,
        @expires = ExpiresAtUtc,
        @attempts = Attempts,
        @maxAttempts = MaxAttempts,
        @isConsumed = IsConsumed
    FROM dbo.CallerVerificationOtp
    WHERE OtpChallengeId = @challengeId
      AND SessionId = @SessionId;

    IF @salt IS NULL
    BEGIN
        SET @FailureReason = 'CHALLENGE_NOT_FOUND';
        RETURN;
    END

    IF @isConsumed = 1
    BEGIN
        SET @FailureReason = 'CHALLENGE_CONSUMED';
        RETURN;
    END

    IF sysutcdatetime() > @expires
    BEGIN
        SET @FailureReason = 'CHALLENGE_EXPIRED';
        RETURN;
    END

    IF @attempts >= @maxAttempts
    BEGIN
        SET @FailureReason = 'MAX_ATTEMPTS_EXCEEDED';
        RETURN;
    END

    DECLARE @candidateHash varbinary(32) =
        HASHBYTES('SHA2_256', @salt + CONVERT(varbinary(20), @Otp));

    -- increment attempt
    UPDATE dbo.CallerVerificationOtp
    SET Attempts = Attempts + 1
    WHERE OtpChallengeId = @challengeId;

    IF @candidateHash = @hash
    BEGIN
        UPDATE dbo.CallerVerificationOtp
        SET IsConsumed = 1
        WHERE OtpChallengeId = @challengeId;

        SET @IsValid = 1;
        RETURN;
    END

    SET @FailureReason = 'INVALID_OTP';
END;
GO
