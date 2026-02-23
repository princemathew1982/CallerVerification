/* ============================================================
   TABLE-DRIVEN FSM EXECUTOR (Version 1.02 - FlowID Architecture)
   ------------------------------------------------------------
   Key Improvements:
   - FsmFlows table with FlowID as unique identifier
   - States SHARED across flows (e.g., SEND_OTP, VERIFIED)
   - Transitions scoped by FlowID
   - Session uses FlowID instead of CallerType
   - After session creation, only SessionID needed
   ============================================================ */

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

/* =========================================
   1. CORE RUNTIME TABLES
   ========================================= */

IF OBJECT_ID('dbo.CallerVerificationSession', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CallerVerificationSession
    (
        SessionId           uniqueidentifier NOT NULL CONSTRAINT PK_CallerVerificationSession PRIMARY KEY,
        CreatedAtUtc        datetime2(3) NOT NULL CONSTRAINT DF_CVS_CreatedAt DEFAULT (sysutcdatetime()),
        UpdatedAtUtc        datetime2(3) NOT NULL CONSTRAINT DF_CVS_UpdatedAt DEFAULT (sysutcdatetime()),

        -- FSM flow and state
        FlowID              bigint NOT NULL,
        State               varchar(50) NOT NULL,

        -- Investor fields
        FullName            nvarchar(200) NULL,
        Last4SSN            char(4) NULL,
        MMYY_DOB            char(4) NULL,
        ZipCode             char(5) NULL,
        FullSSN             char(9) NULL,
        FullDOB             date NULL,
        MatchCount1         int NULL,
        MatchCount2         int NULL,

        -- Rep fields
        RepName             nvarchar(200) NULL,
        RepNumber           varchar(50) NULL,
        FirmNumber          varchar(50) NULL,
        ReferenceAccountNumber varchar(50) NULL,
        RepMatchCount1      int NULL,

        -- OTP tracking
        OtpAttempts         int NOT NULL CONSTRAINT DF_CVS_OtpAttempts DEFAULT (0),
        OtpChallengeId      uniqueidentifier NULL,

        -- Terminal outcome
        Outcome             varchar(30) NULL,
        EscalationReason    varchar(100) NULL,

        -- Concurrency
        RowVer              rowversion NOT NULL
    );
END
GO

IF OBJECT_ID('dbo.CallerVerificationEventLog', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CallerVerificationEventLog
    (
        EventId             bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_CallerVerificationEventLog PRIMARY KEY,
        SessionId           uniqueidentifier NOT NULL,
        EventType           varchar(60) NOT NULL,
        PayloadJson         nvarchar(max) NULL,
        CreatedAtUtc        datetime2(3) NOT NULL CONSTRAINT DF_CVEL_CreatedAt DEFAULT (sysutcdatetime())
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID('dbo.CallerVerificationEventLog') AND name = 'IX_CallerVerificationEventLog_SessionId_CreatedAt')
BEGIN
    CREATE INDEX IX_CallerVerificationEventLog_SessionId_CreatedAt
    ON dbo.CallerVerificationEventLog(SessionId, CreatedAtUtc);
END
GO

IF OBJECT_ID('dbo.CallerVerificationOtp', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CallerVerificationOtp
    (
        OtpChallengeId      uniqueidentifier NOT NULL CONSTRAINT PK_CallerVerificationOtp PRIMARY KEY,
        SessionId           uniqueidentifier NOT NULL,
        CreatedAtUtc        datetime2(3) NOT NULL CONSTRAINT DF_CVO_CreatedAt DEFAULT (sysutcdatetime()),
        ExpiresAtUtc        datetime2(3) NOT NULL,
        Attempts            int NOT NULL CONSTRAINT DF_CVO_Attempts DEFAULT (0),
        MaxAttempts         int NOT NULL CONSTRAINT DF_CVO_MaxAttempts DEFAULT (3),
        IsConsumed          bit NOT NULL CONSTRAINT DF_CVO_IsConsumed DEFAULT (0),
        Salt                varbinary(16) NOT NULL,
        OtpHash             varbinary(32) NOT NULL
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID('dbo.CallerVerificationOtp') AND name = 'IX_CallerVerificationOtp_SessionId')
BEGIN
    CREATE INDEX IX_CallerVerificationOtp_SessionId
    ON dbo.CallerVerificationOtp(SessionId, CreatedAtUtc DESC);
END
GO

IF OBJECT_ID('dbo.OutboxEmail', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.OutboxEmail
    (
        OutboxId            bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_OutboxEmail PRIMARY KEY,
        CreatedAtUtc        datetime2(3) NOT NULL CONSTRAINT DF_OutboxEmail_CreatedAt DEFAULT (sysutcdatetime()),
        SendAfterUtc        datetime2(3) NOT NULL CONSTRAINT DF_OutboxEmail_SendAfter DEFAULT (sysutcdatetime()),
        IsSent              bit NOT NULL CONSTRAINT DF_OutboxEmail_IsSent DEFAULT (0),
        SentAtUtc           datetime2(3) NULL,
        SessionId           uniqueidentifier NULL,
        ToEmail             nvarchar(320) NOT NULL,
        Subject             nvarchar(200) NOT NULL,
        Body                nvarchar(max) NOT NULL
    );
END
GO

IF OBJECT_ID('dbo.CallerVerificationEscalation', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.CallerVerificationEscalation
    (
        EscalationId        bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_CallerVerificationEscalation PRIMARY KEY,
        SessionId           uniqueidentifier NOT NULL,
        CreatedAtUtc        datetime2(3) NOT NULL CONSTRAINT DF_CVE_CreatedAt DEFAULT (sysutcdatetime()),
        ReasonCode          varchar(100) NOT NULL,
        Notes               nvarchar(max) NULL
    );
END
GO

/* ============================================================
   2. FSM METADATA TABLES
   ============================================================ */

-- Flow definitions
IF OBJECT_ID('dbo.FsmFlows', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.FsmFlows
    (
        FlowID              bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_FsmFlows PRIMARY KEY,
        FlowType            varchar(50) NOT NULL UNIQUE,
        FlowName            varchar(100) NOT NULL,
        Description         nvarchar(500) NULL,
        InitialState        varchar(50) NOT NULL,
        IsActive            bit NOT NULL CONSTRAINT DF_FsmFlows_IsActive DEFAULT (1),
        CreatedAtUtc        datetime2(3) NOT NULL CONSTRAINT DF_FsmFlows_CreatedAt DEFAULT (sysutcdatetime())
    );
END
GO

-- States (each flow has its own states)
IF OBJECT_ID('dbo.FsmState','U') IS NULL
BEGIN
    CREATE TABLE dbo.FsmState
    (
        StateId         int IDENTITY(1,1) PRIMARY KEY,
        FlowID          bigint NOT NULL,
        StateCode       varchar(50) NOT NULL,
        StateName       nvarchar(100) NOT NULL,
        IsTerminal      bit NOT NULL DEFAULT (0),
        DefaultPrompt   nvarchar(400) NULL,
        CONSTRAINT UQ_FsmState_FlowState UNIQUE (FlowID, StateCode)
    );
END
GO

-- Events
IF OBJECT_ID('dbo.FsmEvent','U') IS NULL
BEGIN
    CREATE TABLE dbo.FsmEvent
    (
        EventId         int IDENTITY(1,1) PRIMARY KEY,
        EventCode       varchar(60) NOT NULL UNIQUE,
        EventName       nvarchar(100) NULL
    );
END
GO

-- Transitions (scoped by FlowID)
IF OBJECT_ID('dbo.FsmTransition','U') IS NULL
BEGIN
    CREATE TABLE dbo.FsmTransition
    (
        TransitionId        bigint IDENTITY(1,1) PRIMARY KEY,
        FlowID              bigint NOT NULL,
        FromStateId         int NOT NULL,
        EventId             int NOT NULL,
        GuardType           varchar(30) NOT NULL DEFAULT ('ALWAYS'),
        GuardParamStr       varchar(100) NULL,
        GuardParamInt       int NULL,
        ToStateId           int NOT NULL,
        EscalationCode      varchar(100) NULL,
        IsEnabled           bit NOT NULL DEFAULT (1),
        SortOrder           int NOT NULL DEFAULT (100)
    );

    CREATE UNIQUE INDEX UX_FsmTransition_FlowFromEventOrder
    ON dbo.FsmTransition(FlowID, FromStateId, EventId, SortOrder);
END
GO

-- Transition actions
IF OBJECT_ID('dbo.FsmTransitionAction','U') IS NULL
BEGIN
    CREATE TABLE dbo.FsmTransitionAction
    (
        ActionId        bigint IDENTITY(1,1) PRIMARY KEY,
        TransitionId    bigint NOT NULL,
        ActionType      varchar(60) NOT NULL,
        ActionParamJson nvarchar(max) NULL,
        SortOrder       int NOT NULL DEFAULT (100)
    );
    CREATE INDEX IX_FsmTransitionAction_Transition ON dbo.FsmTransitionAction(TransitionId, SortOrder);
END
GO

/* ============================================================
   3. SEED FLOWS
   ============================================================ */

-- Insert flows and capture identity values
IF NOT EXISTS (SELECT 1 FROM dbo.FsmFlows WHERE FlowType = 'INVESTOR')
BEGIN
    INSERT INTO dbo.FsmFlows (FlowType, FlowName, Description, InitialState)
    VALUES ('INVESTOR', 'Investor Verification', 'Standard investor identity verification flow', 'INVESTOR_GET_NAME');
END

IF NOT EXISTS (SELECT 1 FROM dbo.FsmFlows WHERE FlowType = 'REP')
BEGIN
    INSERT INTO dbo.FsmFlows (FlowType, FlowName, Description, InitialState)
    VALUES ('REP', 'Account Representative Verification', 'Account representative identity verification flow', 'REP_GET_NAME');
END
GO

/* ============================================================
   4. SEED STATES (Each flow has its own states)
   ============================================================ */

-- Get Flow IDs
DECLARE @InvestorFlowId bigint = (SELECT FlowID FROM dbo.FsmFlows WHERE FlowType = 'INVESTOR');
DECLARE @RepFlowId bigint = (SELECT FlowID FROM dbo.FsmFlows WHERE FlowType = 'REP');

MERGE dbo.FsmState AS tgt
USING (VALUES
 -- Investor flow states
 (@InvestorFlowId, 'INVESTOR_GET_NAME', 'Get Investor Name', 0, N'Please provide your full name.'),
 (@InvestorFlowId, 'INVESTOR_GET_LAST4_SSN', 'Get Last 4 SSN', 0, N'Please provide the last 4 digits of your SSN.'),
 (@InvestorFlowId, 'INVESTOR_GET_MMYY_DOB', 'Get Birth Month/Year', 0, N'Please provide your birth month and year (MMYY).'),
 (@InvestorFlowId, 'INVESTOR_GET_ZIP', 'Get ZIP Code', 0, N'Please provide your ZIP code.'),
 (@InvestorFlowId, 'INVESTOR_GET_FULL_SSN', 'Get Full SSN', 0, N'Multiple matches found. Please provide your full SSN.'),
 (@InvestorFlowId, 'INVESTOR_GET_FULL_DOB', 'Get Full Date of Birth', 0, N'Please provide your full date of birth (YYYY-MM-DD).'),
 
 -- Investor OTP states
 (@InvestorFlowId, 'SEND_OTP', 'Send OTP', 0, N'Generating one-time passcode...'),
 (@InvestorFlowId, 'GET_OTP', 'Verify OTP', 0, N'Please provide the verification code we sent you.'),
 
 -- Investor terminal states
 (@InvestorFlowId, 'VERIFIED', 'Verified', 1, N'Identity verified successfully.'),
 (@InvestorFlowId, 'ESCALATED', 'Escalated', 1, N'Your request has been escalated to an agent.'),
 
 -- Rep flow states
 (@RepFlowId, 'REP_GET_NAME', 'Get Rep Name', 0, N'Please provide your full name.'),
 (@RepFlowId, 'REP_GET_NUMBER', 'Get Rep Number', 0, N'Please provide your representative number.'),
 (@RepFlowId, 'REP_GET_FIRM_NUMBER', 'Get Firm Number', 0, N'Please provide your firm number.'),
 (@RepFlowId, 'REP_GET_REFERENCE_ACCOUNT', 'Get Reference Account', 0, N'Please provide a reference account number.'),
 
 -- Rep OTP states
 (@RepFlowId, 'SEND_OTP', 'Send OTP', 0, N'Generating one-time passcode...'),
 (@RepFlowId, 'GET_OTP', 'Verify OTP', 0, N'Please provide the verification code we sent you.'),
 
 -- Rep terminal states
 (@RepFlowId, 'VERIFIED', 'Verified', 1, N'Identity verified successfully.'),
 (@RepFlowId, 'ESCALATED', 'Escalated', 1, N'Your request has been escalated to an agent.')
) AS src(FlowID, StateCode, StateName, IsTerminal, DefaultPrompt)
ON tgt.FlowID = src.FlowID AND tgt.StateCode = src.StateCode
WHEN MATCHED THEN
  UPDATE SET StateName=src.StateName, IsTerminal=src.IsTerminal, DefaultPrompt=src.DefaultPrompt
WHEN NOT MATCHED THEN
  INSERT(FlowID, StateCode, StateName, IsTerminal, DefaultPrompt) 
  VALUES(src.FlowID, src.StateCode, src.StateName, src.IsTerminal, src.DefaultPrompt);
GO

/* ============================================================
   5. SEED EVENTS
   ============================================================ */

MERGE dbo.FsmEvent AS tgt
USING (VALUES
 -- Common session events
 ('EVT_SESSION_STARTED', 'Session Started'),
 ('EVT_SESSION_DEACTIVATE', 'Session Deactivated'),
 ('EVT_SESSION_GETSTATUS', 'Session Status Requested'),
 
 -- Investor events
 ('EVT_NAME_SUBMITTED', 'Name Submitted'),
 ('EVT_LAST4_SSN_SUBMITTED', 'Last 4 SSN Submitted'),
 ('EVT_MMYY_DOB_SUBMITTED', 'Birth Month/Year Submitted'),
 ('EVT_ZIP_SUBMITTED', 'ZIP Code Submitted'),
 ('EVT_ZIP_PROCESSED', 'ZIP Processing Complete'),
 ('EVT_FULL_SSN_SUBMITTED', 'Full SSN Submitted'),
 ('EVT_FULL_DOB_SUBMITTED', 'Full DOB Submitted'),
 ('EVT_FULL_DOB_PROCESSED', 'Full DOB Processing Complete'),
 
 -- Rep events
 ('EVT_REP_NAME_SUBMITTED', 'Rep Name Submitted'),
 ('EVT_REP_NUMBER_SUBMITTED', 'Rep Number Submitted'),
 ('EVT_REP_FIRM_NUMBER_SUBMITTED', 'Firm Number Submitted'),
 ('EVT_REP_REFERENCE_ACCOUNT_SUBMITTED', 'Reference Account Submitted'),
 ('EVT_REP_MATCH_PROCESSED', 'Rep Match Processing Complete'),
 
 -- Shared OTP events
 ('EVT_SEND_OTP', 'Send OTP'),
 ('EVT_OTP_SUBMITTED', 'OTP Submitted'),
 
 -- Derived OTP outcome events
 ('EVT_OTP_VALID', 'OTP Valid'),
 ('EVT_OTP_INVALID', 'OTP Invalid'),
 ('EVT_OTP_EXPIRED', 'OTP Expired'),
 ('EVT_OTP_MAX_TRIES_EXCEEDED', 'OTP Max Tries Exceeded')
) AS src(EventCode, EventName)
ON tgt.EventCode = src.EventCode
WHEN MATCHED THEN
    UPDATE SET EventName=src.EventName
WHEN NOT MATCHED THEN 
    INSERT(EventCode, EventName) VALUES(src.EventCode, src.EventName);
GO

/* ============================================================
   6. HELPER PROCEDURES FOR TRANSITION SETUP
   ============================================================ */

CREATE OR ALTER PROCEDURE dbo.usp_Fsm_UpsertTransition
    @FlowID bigint,
    @FromStateId int,
    @EventId int,
    @GuardType varchar(30),
    @GuardParamStr varchar(100) = NULL,
    @GuardParamInt int = NULL,
    @ToStateId int,
    @EscalationCode varchar(100) = NULL,
    @SortOrder int,
    @TransitionId bigint OUTPUT
AS
BEGIN
    SET NOCOUNT ON;

    MERGE dbo.FsmTransition AS tgt
    USING (SELECT
        @FlowID AS FlowID,
        @FromStateId AS FromStateId,
        @EventId AS EventId,
        @GuardType AS GuardType,
        @GuardParamStr AS GuardParamStr,
        @GuardParamInt AS GuardParamInt,
        @ToStateId AS ToStateId,
        @EscalationCode AS EscalationCode,
        CAST(1 AS bit) AS IsEnabled,
        @SortOrder AS SortOrder
    ) AS src
    ON tgt.FlowID=src.FlowID AND tgt.FromStateId=src.FromStateId AND tgt.EventId=src.EventId AND tgt.SortOrder=src.SortOrder
    WHEN MATCHED THEN UPDATE SET
        GuardType=src.GuardType, GuardParamStr=src.GuardParamStr, GuardParamInt=src.GuardParamInt,
        ToStateId=src.ToStateId, EscalationCode=src.EscalationCode, IsEnabled=src.IsEnabled
    WHEN NOT MATCHED THEN
        INSERT(FlowID, FromStateId, EventId, GuardType, GuardParamStr, GuardParamInt, ToStateId, EscalationCode, IsEnabled, SortOrder)
        VALUES(src.FlowID, src.FromStateId, src.EventId, src.GuardType, src.GuardParamStr, src.GuardParamInt, src.ToStateId, src.EscalationCode, src.IsEnabled, src.SortOrder);

    SELECT @TransitionId = TransitionId
    FROM dbo.FsmTransition
    WHERE FlowID=@FlowID AND FromStateId=@FromStateId AND EventId=@EventId AND SortOrder=@SortOrder;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Fsm_SetTransitionActions
    @TransitionId bigint,
    @ActionsJson nvarchar(max)
AS
BEGIN
    SET NOCOUNT ON;

    DELETE dbo.FsmTransitionAction WHERE TransitionId=@TransitionId;

    INSERT dbo.FsmTransitionAction(TransitionId, ActionType, ActionParamJson, SortOrder)
    SELECT
        @TransitionId,
        j.ActionType,
        CASE WHEN j.ParamsJson IS NULL THEN NULL ELSE j.ParamsJson END,
        j.SortOrder
    FROM OPENJSON(@ActionsJson)
    WITH (
        ActionType varchar(60) '$.ActionType',
        SortOrder int '$.SortOrder',
        ParamsJson nvarchar(max) '$.Params' AS JSON
    ) j;
END
GO

/* ============================================================
   7. SEED TRANSITIONS
   ============================================================ */

-- Get Flow IDs
DECLARE @InvestorFlowId bigint = (SELECT FlowID FROM dbo.FsmFlows WHERE FlowType = 'INVESTOR');
DECLARE @RepFlowId bigint = (SELECT FlowID FROM dbo.FsmFlows WHERE FlowType = 'REP');

-- Get state IDs for INVESTOR flow
DECLARE
 @INV_NAME int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@InvestorFlowId AND StateCode='INVESTOR_GET_NAME'),
 @INV_L4 int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@InvestorFlowId AND StateCode='INVESTOR_GET_LAST4_SSN'),
 @INV_MMYY int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@InvestorFlowId AND StateCode='INVESTOR_GET_MMYY_DOB'),
 @INV_ZIP int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@InvestorFlowId AND StateCode='INVESTOR_GET_ZIP'),
 @INV_FSSN int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@InvestorFlowId AND StateCode='INVESTOR_GET_FULL_SSN'),
 @INV_FDOB int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@InvestorFlowId AND StateCode='INVESTOR_GET_FULL_DOB'),
 @INV_SEND_OTP int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@InvestorFlowId AND StateCode='SEND_OTP'),
 @INV_GET_OTP int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@InvestorFlowId AND StateCode='GET_OTP'),
 @INV_VERIFIED int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@InvestorFlowId AND StateCode='VERIFIED'),
 @INV_ESCALATED int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@InvestorFlowId AND StateCode='ESCALATED');

-- Get state IDs for REP flow
DECLARE
 @REP_NAME int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@RepFlowId AND StateCode='REP_GET_NAME'),
 @REP_NUM int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@RepFlowId AND StateCode='REP_GET_NUMBER'),
 @REP_FIRM int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@RepFlowId AND StateCode='REP_GET_FIRM_NUMBER'),
 @REP_ACCT int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@RepFlowId AND StateCode='REP_GET_REFERENCE_ACCOUNT'),
 @REP_SEND_OTP int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@RepFlowId AND StateCode='SEND_OTP'),
 @REP_GET_OTP int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@RepFlowId AND StateCode='GET_OTP'),
 @REP_VERIFIED int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@RepFlowId AND StateCode='VERIFIED'),
 @REP_ESCALATED int = (SELECT StateId FROM dbo.FsmState WHERE FlowID=@RepFlowId AND StateCode='ESCALATED');

DECLARE
 @E_INV_START int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_INVESTOR_SESSION_STARTED'),
 @E_NAME int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_NAME_SUBMITTED'),
 @E_L4 int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_LAST4_SSN_SUBMITTED'),
 @E_MMYY int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_MMYY_DOB_SUBMITTED'),
 @E_ZIP int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_ZIP_SUBMITTED'),
 @E_ZIP_PROC int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_ZIP_PROCESSED'),
 @E_FSSN int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_FULL_SSN_SUBMITTED'),
 @E_FDOB int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_FULL_DOB_SUBMITTED'),
 @E_FDOB_PROC int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_FULL_DOB_PROCESSED'),
 
 @E_REP_START int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_REP_SESSION_STARTED'),
 @E_REP_NAME int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_REP_NAME_SUBMITTED'),
 @E_REP_NUM int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_REP_NUMBER_SUBMITTED'),
 @E_REP_FIRM int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_REP_FIRM_NUMBER_SUBMITTED'),
 @E_REP_ACCT int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_REP_REFERENCE_ACCOUNT_SUBMITTED'),
 @E_REP_PROC int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_REP_MATCH_PROCESSED'),
 
 @E_SEND int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_SEND_OTP'),
 @E_OTP int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_OTP_SUBMITTED'),
 @E_OTP_VALID int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_OTP_VALID'),
 @E_OTP_INVALID int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_OTP_INVALID'),
 @E_OTP_EXPIRED int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_OTP_EXPIRED'),
 @E_OTP_MAX int = (SELECT EventId FROM dbo.FsmEvent WHERE EventCode='EVT_OTP_MAX_TRIES_EXCEEDED');

DECLARE @tid bigint;

/* ============================================================
   INVESTOR FLOW TRANSITIONS
   ============================================================ */

-- INVESTOR: Collect Name
EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_NAME, @E_NAME, 'ALWAYS', NULL, NULL, @INV_L4, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"SET_FIELD","SortOrder":10,"Params":{"Field":"FullName","JsonPath":"$.name"}}]';

-- INVESTOR: Collect Last 4 SSN
EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_L4, @E_L4, 'ALWAYS', NULL, NULL, @INV_MMYY, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"SET_FIELD","SortOrder":10,"Params":{"Field":"Last4SSN","JsonPath":"$.last4Ssn"}}]';

-- INVESTOR: Collect Birth Month/Year
EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_MMYY, @E_MMYY, 'ALWAYS', NULL, NULL, @INV_ZIP, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"SET_FIELD","SortOrder":10,"Params":{"Field":"MMYY_DOB","JsonPath":"$.mmyyDob"}}]';

-- INVESTOR: ZIP submission - Phase 1 (store, lookup, emit)
EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_ZIP, @E_ZIP, 'ALWAYS', NULL, NULL, @INV_ZIP, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[
 {"ActionType":"SET_FIELD","SortOrder":10,"Params":{"Field":"ZipCode","JsonPath":"$.zip"}},
 {"ActionType":"LOOKUP_MC1","SortOrder":20,"Params":{}},
 {"ActionType":"EMIT_DERIVED_EVENT","SortOrder":30,"Params":{"EventCode":"EVT_ZIP_PROCESSED"}}
]';

-- INVESTOR: ZIP processed - Phase 2 routing
EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_ZIP, @E_ZIP_PROC, 'EQ_CONTEXT_INT', 'MatchCount1', 0, @INV_ESCALATED, 'NO_MATCH_ON_PRIMARY', 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"ESCALATE","SortOrder":10,"Params":{"ReasonCode":"NO_MATCH_ON_PRIMARY","Notes":"No match found using primary identifiers."}}]';

EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_ZIP, @E_ZIP_PROC, 'EQ_CONTEXT_INT', 'MatchCount1', 1, @INV_SEND_OTP, NULL, 20, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid, N'[]';

EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_ZIP, @E_ZIP_PROC, 'GT_CONTEXT_INT', 'MatchCount1', 1, @INV_FSSN, NULL, 30, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid, N'[]';

-- INVESTOR: Collect Full SSN
EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_FSSN, @E_FSSN, 'ALWAYS', NULL, NULL, @INV_FDOB, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"SET_FIELD","SortOrder":10,"Params":{"Field":"FullSSN","JsonPath":"$.fullSsn"}}]';

-- INVESTOR: Full DOB submission - Phase 1 (store, lookup, emit)
EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_FDOB, @E_FDOB, 'ALWAYS', NULL, NULL, @INV_FDOB, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[
 {"ActionType":"SET_FIELD_DATE","SortOrder":10,"Params":{"Field":"FullDOB","JsonPath":"$.fullDob"}},
 {"ActionType":"LOOKUP_MC2","SortOrder":20,"Params":{}},
 {"ActionType":"EMIT_DERIVED_EVENT","SortOrder":30,"Params":{"EventCode":"EVT_FULL_DOB_PROCESSED"}}
]';

-- INVESTOR: Full DOB processed - Phase 2 routing
EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_FDOB, @E_FDOB_PROC, 'EQ_CONTEXT_INT', 'MatchCount2', 0, @INV_ESCALATED, 'NO_MATCH_ON_STEPUP', 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"ESCALATE","SortOrder":10,"Params":{"ReasonCode":"NO_MATCH_ON_STEPUP","Notes":"No match found using full identifiers."}}]';

EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_FDOB, @E_FDOB_PROC, 'EQ_CONTEXT_INT', 'MatchCount2', 1, @INV_SEND_OTP, NULL, 20, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid, N'[]';

EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_FDOB, @E_FDOB_PROC, 'GT_CONTEXT_INT', 'MatchCount2', 1, @INV_ESCALATED, 'MULTIPLE_MATCHES', 30, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"ESCALATE","SortOrder":10,"Params":{"ReasonCode":"MULTIPLE_MATCHES","Notes":"Multiple matches found even after full identifiers."}}]';

/* ============================================================
   REP FLOW TRANSITIONS
   ============================================================ */

-- REP: Collect Name
EXEC dbo.usp_Fsm_UpsertTransition @RepFlowId, @REP_NAME, @E_REP_NAME, 'ALWAYS', NULL, NULL, @REP_NUM, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"SET_FIELD","SortOrder":10,"Params":{"Field":"RepName","JsonPath":"$.repName"}}]';

-- REP: Collect Rep Number
EXEC dbo.usp_Fsm_UpsertTransition @RepFlowId, @REP_NUM, @E_REP_NUM, 'ALWAYS', NULL, NULL, @REP_FIRM, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"SET_FIELD","SortOrder":10,"Params":{"Field":"RepNumber","JsonPath":"$.repNumber"}}]';

-- REP: Collect Firm Number
EXEC dbo.usp_Fsm_UpsertTransition @RepFlowId, @REP_FIRM, @E_REP_FIRM, 'ALWAYS', NULL, NULL, @REP_ACCT, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"SET_FIELD","SortOrder":10,"Params":{"Field":"FirmNumber","JsonPath":"$.firmNumber"}}]';

-- REP: Account submission - Phase 1 (store, lookup, emit)
EXEC dbo.usp_Fsm_UpsertTransition @RepFlowId, @REP_ACCT, @E_REP_ACCT, 'ALWAYS', NULL, NULL, @REP_ACCT, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[
 {"ActionType":"SET_FIELD","SortOrder":10,"Params":{"Field":"ReferenceAccountNumber","JsonPath":"$.referenceAccountNumber"}},
 {"ActionType":"LOOKUP_REP_MC1","SortOrder":20,"Params":{}},
 {"ActionType":"EMIT_DERIVED_EVENT","SortOrder":30,"Params":{"EventCode":"EVT_REP_MATCH_PROCESSED"}}
]';

-- REP: Match processed - Phase 2 routing
EXEC dbo.usp_Fsm_UpsertTransition @RepFlowId, @REP_ACCT, @E_REP_PROC, 'EQ_CONTEXT_INT', 'RepMatchCount1', 0, @REP_ESCALATED, 'NO_MATCH_REP', 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"ESCALATE","SortOrder":10,"Params":{"ReasonCode":"NO_MATCH_REP","Notes":"No match found for rep credentials."}}]';

EXEC dbo.usp_Fsm_UpsertTransition @RepFlowId, @REP_ACCT, @E_REP_PROC, 'EQ_CONTEXT_INT', 'RepMatchCount1', 1, @REP_SEND_OTP, NULL, 20, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid, N'[]';

EXEC dbo.usp_Fsm_UpsertTransition @RepFlowId, @REP_ACCT, @E_REP_PROC, 'GT_CONTEXT_INT', 'RepMatchCount1', 1, @REP_ESCALATED, 'MULTIPLE_MATCH_REP', 30, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"ESCALATE","SortOrder":10,"Params":{"ReasonCode":"MULTIPLE_MATCH_REP","Notes":"Multiple reps matched - ambiguous identity."}}]';

/* ============================================================
   SHARED OTP FLOW (Both INVESTOR and REP)
   ============================================================ */

-- Send OTP (both flows)
EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_SEND_OTP, @E_SEND, 'ALWAYS', NULL, NULL, @INV_GET_OTP, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[
 {"ActionType":"SEND_OTP","SortOrder":10,"Params":{"EmailJsonPath":"$.toEmail","TtlMinutes":5}},
 {"ActionType":"RESET_OTP_ATTEMPTS","SortOrder":20,"Params":{}}
]';

EXEC dbo.usp_Fsm_UpsertTransition @RepFlowId, @REP_SEND_OTP, @E_SEND, 'ALWAYS', NULL, NULL, @REP_GET_OTP, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[
 {"ActionType":"SEND_OTP","SortOrder":10,"Params":{"EmailJsonPath":"$.toEmail","TtlMinutes":5}},
 {"ActionType":"RESET_OTP_ATTEMPTS","SortOrder":20,"Params":{}}
]';

-- Verify OTP (both flows)
EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_GET_OTP, @E_OTP, 'ALWAYS', NULL, NULL, @INV_GET_OTP, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[
 {"ActionType":"VERIFY_OTP","SortOrder":10,"Params":{"OtpJsonPath":"$.otp"}},
 {"ActionType":"EMIT_OTP_OUTCOME_EVENT","SortOrder":20,"Params":{}}
]';

EXEC dbo.usp_Fsm_UpsertTransition @RepFlowId, @REP_GET_OTP, @E_OTP, 'ALWAYS', NULL, NULL, @REP_GET_OTP, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[
 {"ActionType":"VERIFY_OTP","SortOrder":10,"Params":{"OtpJsonPath":"$.otp"}},
 {"ActionType":"EMIT_OTP_OUTCOME_EVENT","SortOrder":20,"Params":{}}
]';

-- OTP Valid -> Verified (both flows)
EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_GET_OTP, @E_OTP_VALID, 'ALWAYS', NULL, NULL, @INV_VERIFIED, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"SET_OUTCOME","SortOrder":10,"Params":{"Outcome":"VERIFIED"}}]';

EXEC dbo.usp_Fsm_UpsertTransition @RepFlowId, @REP_GET_OTP, @E_OTP_VALID, 'ALWAYS', NULL, NULL, @REP_VERIFIED, NULL, 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"SET_OUTCOME","SortOrder":10,"Params":{"Outcome":"VERIFIED"}}]';

-- OTP Expired -> Escalated (both flows)
EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_GET_OTP, @E_OTP_EXPIRED, 'ALWAYS', NULL, NULL, @INV_ESCALATED, 'CHALLENGE_EXPIRED', 20, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"ESCALATE","SortOrder":10,"Params":{"ReasonCode":"CHALLENGE_EXPIRED","Notes":"OTP expired before validation."}}]';

EXEC dbo.usp_Fsm_UpsertTransition @RepFlowId, @REP_GET_OTP, @E_OTP_EXPIRED, 'ALWAYS', NULL, NULL, @REP_ESCALATED, 'CHALLENGE_EXPIRED', 20, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"ESCALATE","SortOrder":10,"Params":{"ReasonCode":"CHALLENGE_EXPIRED","Notes":"OTP expired before validation."}}]';

-- OTP Invalid with >= 3 attempts -> Escalated (both flows)
EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_GET_OTP, @E_OTP_INVALID, 'GE_CONTEXT_INT', 'OtpAttempts', 3, @INV_ESCALATED, 'OTP_MAX_TRIES', 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"ESCALATE","SortOrder":10,"Params":{"ReasonCode":"OTP_MAX_TRIES","Notes":"Maximum OTP attempts exceeded."}}]';

EXEC dbo.usp_Fsm_UpsertTransition @RepFlowId, @REP_GET_OTP, @E_OTP_INVALID, 'GE_CONTEXT_INT', 'OtpAttempts', 3, @REP_ESCALATED, 'OTP_MAX_TRIES', 10, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid,
N'[{"ActionType":"ESCALATE","SortOrder":10,"Params":{"ReasonCode":"OTP_MAX_TRIES","Notes":"Maximum OTP attempts exceeded."}}]';

-- OTP Invalid with < 3 attempts -> Stay in GET_OTP (both flows)
EXEC dbo.usp_Fsm_UpsertTransition @InvestorFlowId, @INV_GET_OTP, @E_OTP_INVALID, 'ALWAYS', NULL, NULL, @INV_GET_OTP, NULL, 20, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid, N'[]';

EXEC dbo.usp_Fsm_UpsertTransition @RepFlowId, @REP_GET_OTP, @E_OTP_INVALID, 'ALWAYS', NULL, NULL, @REP_GET_OTP, NULL, 20, @tid OUTPUT;
EXEC dbo.usp_Fsm_SetTransitionActions @tid, N'[]';
GO

