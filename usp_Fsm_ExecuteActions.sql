
/* ============================================================
   ACTION EXECUTOR
   ============================================================ */

CREATE OR ALTER PROCEDURE dbo.usp_Fsm_ExecuteActions
    @SessionId uniqueidentifier,
    @TransitionId bigint,
    @PayloadJson nvarchar(max),
    @DerivedEventCode varchar(60) OUTPUT,
    @DerivedEventPayload nvarchar(max) OUTPUT
AS
BEGIN
    SET NOCOUNT ON;

    SET @DerivedEventCode = NULL;
    SET @DerivedEventPayload = NULL;

    DECLARE
        @ActionType varchar(60),
        @Params nvarchar(max);

    DECLARE cur CURSOR LOCAL FAST_FORWARD FOR
        SELECT ActionType, ActionParamJson
        FROM dbo.FsmTransitionAction
        WHERE TransitionId=@TransitionId
        ORDER BY SortOrder;

    OPEN cur;
    FETCH NEXT FROM cur INTO @ActionType, @Params;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        /* -------------------------
           SET_FIELD
           ------------------------- */
        IF @ActionType = 'SET_FIELD'
        BEGIN
            DECLARE @field sysname = JSON_VALUE(@Params,'$.Field');
            DECLARE @path nvarchar(200) = JSON_VALUE(@Params,'$.JsonPath');
            DECLARE @value nvarchar(4000) = JSON_VALUE(@PayloadJson, @path);

            DECLARE @sql nvarchar(max) =
                N'UPDATE dbo.CallerVerificationSession SET ' + QUOTENAME(@field) + 
                N' = @v, UpdatedAtUtc=sysutcdatetime() WHERE SessionId=@sid;';

            EXEC sp_executesql @sql, N'@v nvarchar(4000), @sid uniqueidentifier', @v=@value, @sid=@SessionId;
        END

        /* -------------------------
           SET_FIELD_DATE
           ------------------------- */
        ELSE IF @ActionType = 'SET_FIELD_DATE'
        BEGIN
            DECLARE @fieldD sysname = JSON_VALUE(@Params,'$.Field');
            DECLARE @pathD nvarchar(200) = JSON_VALUE(@Params,'$.JsonPath');
            DECLARE @valueD nvarchar(50) = JSON_VALUE(@PayloadJson, @pathD);

            DECLARE @sqlD nvarchar(max) =
                N'UPDATE dbo.CallerVerificationSession SET ' + QUOTENAME(@fieldD) + 
                N' = TRY_CONVERT(date,@v), UpdatedAtUtc=sysutcdatetime() WHERE SessionId=@sid;';

            EXEC sp_executesql @sqlD, N'@v nvarchar(50), @sid uniqueidentifier', @v=@valueD, @sid=@SessionId;
        END

        /* -------------------------
           LOOKUP_MC1 (Investor)
           ------------------------- */
        ELSE IF @ActionType = 'LOOKUP_MC1'
        BEGIN
            DECLARE @name nvarchar(200), @last4 char(4), @mmyy char(4), @zip char(5), @cnt1 int;
            SELECT @name=FullName, @last4=Last4SSN, @mmyy=MMYY_DOB, @zip=ZipCode
            FROM dbo.CallerVerificationSession
            WHERE SessionId=@SessionId;

            SET @cnt1 = dbo.fn_MatchCount1(@name,@last4,@mmyy,@zip);

            UPDATE dbo.CallerVerificationSession
            SET MatchCount1=@cnt1, UpdatedAtUtc=sysutcdatetime()
            WHERE SessionId=@SessionId;
        END

        /* -------------------------
           LOOKUP_MC2 (Investor step-up)
           ------------------------- */
        ELSE IF @ActionType = 'LOOKUP_MC2'
        BEGIN
            DECLARE @fullSsn char(9), @fullDob date, @cnt2 int;
            SELECT @fullSsn=FullSSN, @fullDob=FullDOB
            FROM dbo.CallerVerificationSession
            WHERE SessionId=@SessionId;

            SET @cnt2 = dbo.fn_MatchCount2(@fullSsn,@fullDob);

            UPDATE dbo.CallerVerificationSession
            SET MatchCount2=@cnt2, UpdatedAtUtc=sysutcdatetime()
            WHERE SessionId=@SessionId;
        END

        /* -------------------------
           LOOKUP_REP_MC1 (Rep matching)
           ------------------------- */
        ELSE IF @ActionType = 'LOOKUP_REP_MC1'
        BEGIN
            DECLARE @repName nvarchar(200), @repNum varchar(50), @firmNum varchar(50), @acctNum varchar(50), @repCnt int;
            SELECT @repName=RepName, @repNum=RepNumber, @firmNum=FirmNumber, @acctNum=ReferenceAccountNumber
            FROM dbo.CallerVerificationSession
            WHERE SessionId=@SessionId;

            SET @repCnt = dbo.fn_RepMatchCount1(@repName, @repNum, @firmNum, @acctNum);

            UPDATE dbo.CallerVerificationSession
            SET RepMatchCount1=@repCnt, UpdatedAtUtc=sysutcdatetime()
            WHERE SessionId=@SessionId;
        END

        /* -------------------------
           SEND_OTP
           ------------------------- */
        ELSE IF @ActionType = 'SEND_OTP'
        BEGIN
            DECLARE @emailPath nvarchar(200) = JSON_VALUE(@Params,'$.EmailJsonPath');
            DECLARE @toEmail nvarchar(320) = JSON_VALUE(@PayloadJson, @emailPath);
            DECLARE @ttl int = TRY_CONVERT(int, JSON_VALUE(@Params,'$.TtlMinutes'));
            IF @ttl IS NULL SET @ttl = 5;

            IF @toEmail IS NULL OR LEN(@toEmail) < 6
            BEGIN
                UPDATE dbo.CallerVerificationSession
                SET Outcome='ESCALATED',
                    EscalationReason='OTP_DELIVERY_NOT_AVAILABLE',
                    UpdatedAtUtc=sysutcdatetime()
                WHERE SessionId=@SessionId;

                INSERT dbo.CallerVerificationEscalation(SessionId, ReasonCode, Notes)
                VALUES (@SessionId, 'OTP_DELIVERY_NOT_AVAILABLE', N'No email provided for OTP delivery.');
            END
            ELSE
            BEGIN
                EXEC dbo.usp_Otp_CreateChallenge
                    @SessionId=@SessionId,
                    @ToEmail=@toEmail,
                    @TtlMinutes=@ttl;
            END
        END

        /* -------------------------
           RESET_OTP_ATTEMPTS
           ------------------------- */
        ELSE IF @ActionType = 'RESET_OTP_ATTEMPTS'
        BEGIN
            UPDATE dbo.CallerVerificationSession
            SET OtpAttempts = 0, UpdatedAtUtc=sysutcdatetime()
            WHERE SessionId=@SessionId;
        END

        /* -------------------------
           VERIFY_OTP
           ------------------------- */
        ELSE IF @ActionType = 'VERIFY_OTP'
        BEGIN
            DECLARE @otpPath nvarchar(200) = JSON_VALUE(@Params,'$.OtpJsonPath');
            DECLARE @otp varchar(20) = JSON_VALUE(@PayloadJson, @otpPath);

            DECLARE @isValid bit, @reason varchar(100);
            EXEC dbo.usp_Otp_Verify
                @SessionId=@SessionId,
                @Otp=@otp,
                @IsValid=@isValid OUTPUT,
                @FailureReason=@reason OUTPUT;

            IF @isValid = 1
            BEGIN
                SET @DerivedEventCode = 'EVT_OTP_VALID';
                SET @DerivedEventPayload = N'{}';
            END
            ELSE
            BEGIN
                UPDATE dbo.CallerVerificationSession
                SET OtpAttempts = OtpAttempts + 1, UpdatedAtUtc = sysutcdatetime()
                WHERE SessionId=@SessionId;

                DECLARE @attempts int;
                SELECT @attempts = OtpAttempts
                FROM dbo.CallerVerificationSession
                WHERE SessionId=@SessionId;

                IF @reason = 'CHALLENGE_EXPIRED'
                BEGIN
                    SET @DerivedEventCode = 'EVT_OTP_EXPIRED';
                    SET @DerivedEventPayload = N'{}';
                END
                ELSE
                BEGIN
                    SET @DerivedEventCode = 'EVT_OTP_INVALID';
                    SET @DerivedEventPayload = N'{"attempts":' + CONVERT(nvarchar(10), @attempts) + N'}';
                END
            END
        END

        /* -------------------------
           EMIT_OTP_OUTCOME_EVENT
           ------------------------- */
        ELSE IF @ActionType = 'EMIT_OTP_OUTCOME_EVENT'
        BEGIN
            NoOpLabel:; -- no-op (derived event already set by VERIFY_OTP)
        END

        /* -------------------------
           EMIT_DERIVED_EVENT
           ------------------------- */
        ELSE IF @ActionType = 'EMIT_DERIVED_EVENT'
        BEGIN
            DECLARE @derivedCode varchar(60) = JSON_VALUE(@Params,'$.EventCode');
            SET @DerivedEventCode = @derivedCode;
            SET @DerivedEventPayload = N'{}';
        END

        /* -------------------------
           SET_OUTCOME
           ------------------------- */
        ELSE IF @ActionType = 'SET_OUTCOME'
        BEGIN
            DECLARE @outcome varchar(30) = JSON_VALUE(@Params,'$.Outcome');
            UPDATE dbo.CallerVerificationSession
            SET Outcome=@outcome, UpdatedAtUtc=sysutcdatetime()
            WHERE SessionId=@SessionId;
        END

        /* -------------------------
           ESCALATE
           ------------------------- */
        ELSE IF @ActionType = 'ESCALATE'
        BEGIN
            DECLARE @rc varchar(100) = JSON_VALUE(@Params,'$.ReasonCode');
            DECLARE @notes nvarchar(max) = JSON_VALUE(@Params,'$.Notes');

            UPDATE dbo.CallerVerificationSession
            SET Outcome='ESCALATED',
                EscalationReason=@rc,
                UpdatedAtUtc=sysutcdatetime()
            WHERE SessionId=@SessionId;

            INSERT dbo.CallerVerificationEscalation(SessionId, ReasonCode, Notes)
            VALUES (@SessionId, @rc, @notes);
        END

        FETCH NEXT FROM cur INTO @ActionType, @Params;
    END

    CLOSE cur;
    DEALLOCATE cur;
END
GO
