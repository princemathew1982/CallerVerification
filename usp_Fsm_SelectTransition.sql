/* ============================================================
   FSM ENGINE WITH FLOWID SUPPORT
   ------------------------------------------------------------
   Core engine procedures that:
   1. Resolve FlowID from SessionID automatically
   2. Select transitions based on FlowID + State + Event + Guards
   3. Execute actions (flow-agnostic)
   4. Handle derived events recursively
   ============================================================ */

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

/* ============================================================
   GUARD EVALUATION
   ============================================================ */

CREATE OR ALTER PROCEDURE dbo.usp_Fsm_SelectTransition
    @FlowID bigint,
    @FromStateId int,
    @EventId int,
    @MatchCount1 int = NULL,
    @MatchCount2 int = NULL,
    @RepMatchCount1 int = NULL,
    @OtpAttempts int = NULL,
    @TransitionId bigint OUTPUT,
    @ToStateId int OUTPUT,
    @EscalationCode varchar(100) OUTPUT
AS
BEGIN
    SET NOCOUNT ON;

    ;WITH C AS
    (
        SELECT t.*
        FROM dbo.FsmTransition t
        WHERE t.IsEnabled=1
          AND t.FlowID=@FlowID
          AND t.FromStateId=@FromStateId
          AND t.EventId=@EventId
    ),
    E AS
    (
        SELECT
            t.*,
            GuardPass =
            CASE t.GuardType
                WHEN 'ALWAYS' THEN 1

                WHEN 'EQ_CONTEXT_INT' THEN
                    CASE t.GuardParamStr
                        WHEN 'MatchCount1' THEN IIF(@MatchCount1 = t.GuardParamInt, 1, 0)
                        WHEN 'MatchCount2' THEN IIF(@MatchCount2 = t.GuardParamInt, 1, 0)
                        WHEN 'RepMatchCount1' THEN IIF(@RepMatchCount1 = t.GuardParamInt, 1, 0)
                        WHEN 'OtpAttempts' THEN IIF(@OtpAttempts = t.GuardParamInt, 1, 0)
                        ELSE 0
                    END

                WHEN 'GT_CONTEXT_INT' THEN
                    CASE t.GuardParamStr
                        WHEN 'MatchCount1' THEN IIF(@MatchCount1 > t.GuardParamInt, 1, 0)
                        WHEN 'MatchCount2' THEN IIF(@MatchCount2 > t.GuardParamInt, 1, 0)
                        WHEN 'RepMatchCount1' THEN IIF(@RepMatchCount1 > t.GuardParamInt, 1, 0)
                        WHEN 'OtpAttempts' THEN IIF(@OtpAttempts > t.GuardParamInt, 1, 0)
                        ELSE 0
                    END

                WHEN 'GE_CONTEXT_INT' THEN
                    CASE t.GuardParamStr
                        WHEN 'MatchCount1' THEN IIF(@MatchCount1 >= t.GuardParamInt, 1, 0)
                        WHEN 'MatchCount2' THEN IIF(@MatchCount2 >= t.GuardParamInt, 1, 0)
                        WHEN 'RepMatchCount1' THEN IIF(@RepMatchCount1 >= t.GuardParamInt, 1, 0)
                        WHEN 'OtpAttempts' THEN IIF(@OtpAttempts >= t.GuardParamInt, 1, 0)
                        ELSE 0
                    END
                ELSE 0
            END
        FROM C t
    )
    SELECT TOP (1)
        @TransitionId = TransitionId,
        @ToStateId = ToStateId,
        @EscalationCode = EscalationCode
    FROM E
    WHERE GuardPass=1
    ORDER BY SortOrder;

    IF @TransitionId IS NULL
    BEGIN
        DECLARE @msg nvarchar(500) = 
            N'No transition found for FlowID=' + ISNULL(CONVERT(nvarchar(50), @FlowID), 'NULL') + 
            N' FromStateId=' + CONVERT(nvarchar(10), @FromStateId) + 
            N' EventId=' + CONVERT(nvarchar(10), @EventId);
        RAISERROR(@msg, 16, 1);
    END
END
GO
