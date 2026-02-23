
/* ============================================================
   MAIN FSM HANDLER - FlowID-Aware
   ------------------------------------------------------------
   Key Features:
   - Creates session with FlowID on session start events
   - Automatically looks up FlowID from session thereafter
   - Caller only needs SessionID after session creation
   ============================================================ */

CREATE OR ALTER PROCEDURE dbo.usp_api_CallerVerification
    @SessionId      uniqueidentifier = NULL,
    @EventCode      varchar(60),
    @PayloadJson    nvarchar(max) = N'{}'
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @eventId int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode=@EventCode);
    IF @eventId IS NULL AND @EventCode not in ('EVT_SESSION_GETSTATUS','EVT_SESSION_DEACTIVATE')
        RAISERROR('Unknown event code: %s', 16, 1, @EventCode);

    BEGIN TRAN;

    -- Determine if this is a session start event
    DECLARE @isSessionStart bit = 0;
    DECLARE @flowType varchar(50) = NULL;
    DECLARE @flowId bigint = NULL;

    IF @EventCode = 'EVT_SESSION_STARTED'
    BEGIN
        SET @isSessionStart = 1;
        -- Generate SessionId if not provided
        IF @SessionId IS NULL
        BEGIN
            SET @SessionId = NEWID();
        END
        -- Extract FlowType from payload (e.g., "INVESTOR" or "REP")
        SET @flowType = JSON_VALUE(@PayloadJson, '$.flowType');
        IF @flowType IS NULL OR @flowType = ''
        BEGIN
            ROLLBACK;
            RAISERROR('FlowType is required in payload for EVT_SESSION_STARTED: {"flowType":"INVESTOR"} or {"flowType":"REP"}', 16, 1);
            RETURN;
        END
        -- Look up FlowID from FlowType
        SELECT @flowId = FlowID
        FROM dbo.FsmFlows
        WHERE FlowType = @flowType AND IsActive = 1;
        IF @flowId IS NULL
        BEGIN
            ROLLBACK;
            RAISERROR('Flow type "%s" not found or not active.', 16, 1, @flowType);
            RETURN;
        END
    END

    -- Create session if starting
    IF @isSessionStart = 1
    BEGIN
        IF EXISTS (SELECT 1 FROM dbo.CallerVerificationSession WHERE SessionId=@SessionId)
        BEGIN
            ROLLBACK;
            RAISERROR('Session already exists.', 16, 1);
            RETURN;
        END

        -- Get initial state for this flow
        DECLARE @initialState varchar(50);
        SELECT @initialState = InitialState
        FROM dbo.FsmFlows
        WHERE FlowID = @flowId AND IsActive = 1;

        IF @initialState IS NULL
        BEGIN
            ROLLBACK;
            RAISERROR('Flow "%s" not found or not active.', 16, 1, @flowType);
            RETURN;
        END

        INSERT INTO dbo.CallerVerificationSession
        (SessionId, FlowID, State, CreatedAtUtc, UpdatedAtUtc)
        VALUES
        (@SessionId, @flowId, @initialState, sysutcdatetime(), sysutcdatetime());

        -- Log the session start event
        INSERT INTO dbo.CallerVerificationEventLog (SessionId, EventType, PayloadJson, CreatedAtUtc)
        VALUES (@SessionId, @EventCode, @PayloadJson, sysutcdatetime());

        COMMIT;

        -- Return unified resultset for session start
        SELECT 
            @SessionId AS SessionId,
            @initialState AS CurrentState,
            'SESSION_STARTED' AS Status,
            s.DefaultPrompt AS Prompt,
            f.FlowType AS FlowType,
            @flowId AS FlowID,
            s.IsTerminal,
            NULL AS Outcome,
            NULL AS EscalationReason,
            NULL AS Message
        FROM dbo.FsmState s
        JOIN dbo.FsmFlows f ON f.FlowID = s.FlowID
        WHERE s.FlowID = @flowId AND s.StateCode = @initialState;
        RETURN;
    END

    -- Handle session deactivation event
    IF @EventCode = 'EVT_SESSION_DEACTIVATE'
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM dbo.CallerVerificationSession WHERE SessionId = @SessionId)
        BEGIN
            ROLLBACK;
            RAISERROR('Session not found. Cannot deactivate.', 16, 1);
            RETURN;
        END
        -- Log the deactivation event
        INSERT INTO dbo.CallerVerificationEventLog (SessionId, EventType, PayloadJson, CreatedAtUtc)
        VALUES (@SessionId, @EventCode, @PayloadJson, sysutcdatetime());
        -- Delete the session
        DELETE FROM dbo.CallerVerificationSession WHERE SessionId = @SessionId;
        COMMIT;
        SELECT 
            @SessionId AS SessionId,
            NULL AS CurrentState,
            'DEACTIVATED' AS Status,
            NULL AS Prompt,
            NULL AS FlowType,
            NULL AS FlowID,
            NULL AS IsTerminal,
            NULL AS Outcome,
            NULL AS EscalationReason,
            NULL AS Message;
        RETURN;
    END

    -- Handle getstatus event
    IF @EventCode = 'EVT_SESSION_GETSTATUS'
    BEGIN
        DECLARE @statusState varchar(50), @statusFlowId bigint, @statusIsTerminal bit, @statusPrompt nvarchar(max), @statusOutcome nvarchar(max), @statusEscalation nvarchar(max), @statusFlowType varchar(50);
        SELECT @statusState = State, @statusFlowId = FlowID, @statusOutcome = Outcome, @statusEscalation = EscalationReason
        FROM dbo.CallerVerificationSession WHERE SessionId = @SessionId;
        IF @statusState IS NULL
        BEGIN
            ROLLBACK;
            RAISERROR('Session not found.', 16, 1);
            RETURN;
        END
        SELECT @statusIsTerminal = s.IsTerminal, @statusPrompt = s.DefaultPrompt, @statusFlowType = f.FlowType
        FROM dbo.FsmState s
        JOIN dbo.FsmFlows f ON f.FlowID = s.FlowID
        WHERE s.FlowID = @statusFlowId AND s.StateCode = @statusState;
        SELECT 
            @SessionId AS SessionId,
            @statusState AS CurrentState,
            'OK' AS Status,
            @statusPrompt AS Prompt,
            @statusFlowType AS FlowType,
            @statusFlowId AS FlowID,
            @statusIsTerminal AS IsTerminal,
            @statusOutcome AS Outcome,
            @statusEscalation AS EscalationReason,
            NULL AS Message;
        COMMIT;
        RETURN;
    END

    -- For non-session-start events, load existing session
    DECLARE @currentState varchar(50), @currentFlowId bigint;
    SELECT @currentState = State, @currentFlowId = FlowID
    FROM dbo.CallerVerificationSession
    WHERE SessionId = @SessionId;

    IF @currentState IS NULL
    BEGIN
        ROLLBACK;
        RAISERROR('Session not found. Please start a session first.', 16, 1);
        RETURN;
    END

    -- Check if already in terminal state
    DECLARE @isTerminal bit;
    SELECT @isTerminal = IsTerminal
    FROM dbo.FsmState
    WHERE FlowID = @currentFlowId AND StateCode = @currentState;

    IF @isTerminal = 1
    BEGIN
        COMMIT;
        SELECT 
            @SessionId AS SessionId,
            @currentState AS CurrentState,
            'TERMINAL_STATE' AS Status,
            NULL AS Prompt,
            f.FlowType AS FlowType,
            @currentFlowId AS FlowID,
            1 AS IsTerminal,
            sess.Outcome,
            sess.EscalationReason,
            'Session has already reached a terminal state.' AS Message
        FROM dbo.FsmState s
        JOIN dbo.FsmFlows f ON f.FlowID = s.FlowID
        CROSS APPLY (
            SELECT Outcome, EscalationReason
            FROM dbo.CallerVerificationSession
            WHERE SessionId = @SessionId
        ) sess
        WHERE s.FlowID = @currentFlowId AND s.StateCode = @currentState;
        RETURN;
    END

    -- Load context for guards
    DECLARE @mc1 int, @mc2 int, @repMc1 int, @otpAttempts int;
    SELECT 
        @mc1 = MatchCount1,
        @mc2 = MatchCount2,
        @repMc1 = RepMatchCount1,
        @otpAttempts = OtpAttempts
    FROM dbo.CallerVerificationSession
    WHERE SessionId = @SessionId;

    -- Find matching transition
    DECLARE @currentStateId int = (SELECT StateId FROM dbo.FsmState WHERE FlowID = @currentFlowId AND StateCode=@currentState);
    DECLARE @transitionId bigint, @nextStateId int, @escalationCode varchar(100);

    EXEC dbo.usp_Fsm_SelectTransition
        @FlowID = @currentFlowId,
        @FromStateId = @currentStateId,
        @EventId = @eventId,
        @MatchCount1 = @mc1,
        @MatchCount2 = @mc2,
        @RepMatchCount1 = @repMc1,
        @OtpAttempts = @otpAttempts,
        @TransitionId = @transitionId OUTPUT,
        @ToStateId = @nextStateId OUTPUT,
        @EscalationCode = @escalationCode OUTPUT;

    -- Execute actions
    DECLARE @derivedEvent varchar(60), @derivedPayload nvarchar(max);
    
    EXEC dbo.usp_Fsm_ExecuteActions
        @SessionId = @SessionId,
        @TransitionId = @transitionId,
        @PayloadJson = @PayloadJson,
        @DerivedEventCode = @derivedEvent OUTPUT,
        @DerivedEventPayload = @derivedPayload OUTPUT;

    -- Transition to next state
    DECLARE @nextState varchar(50);
    SELECT @nextState = StateCode FROM dbo.FsmState WHERE StateId = @nextStateId;

    IF @nextState IS NULL
    BEGIN
        ROLLBACK;
        RAISERROR('Invalid next state: StateId=%d not found in FsmState table', 16, 1, @nextStateId);
        RETURN;
    END

    UPDATE dbo.CallerVerificationSession
    SET State = @nextState, UpdatedAtUtc = sysutcdatetime()
    WHERE SessionId = @SessionId;

    -- Log event
    INSERT INTO dbo.CallerVerificationEventLog (SessionId, EventType, PayloadJson, CreatedAtUtc)
    VALUES (@SessionId, @EventCode, @PayloadJson, sysutcdatetime());

    COMMIT;

    -- Handle derived events (recursively)
    IF @derivedEvent IS NOT NULL
    BEGIN
        EXEC dbo.usp_api_CallerVerification
            @SessionId = @SessionId,
            @EventCode = @derivedEvent,
            @PayloadJson = @derivedPayload;
        RETURN;
    END

    -- Return current state and prompt
    SELECT 
        @SessionId AS SessionId,
        @nextState AS CurrentState,
        'OK' AS Status,
        s.DefaultPrompt AS Prompt,
        f.FlowType AS FlowType,
        @currentFlowId AS FlowID,
        s.IsTerminal,
        sess.Outcome,
        sess.EscalationReason,
        NULL AS Message
    FROM dbo.FsmState s
    JOIN dbo.FsmFlows f ON f.FlowID = s.FlowID
    CROSS APPLY (
        SELECT Outcome, EscalationReason
        FROM dbo.CallerVerificationSession
        WHERE SessionId = @SessionId
    ) sess
    WHERE s.FlowID = @currentFlowId AND s.StateCode = @nextState;
END
GO

