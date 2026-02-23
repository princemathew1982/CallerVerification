-- 2 

/* =========================================
   MATCH COUNT LOOKUP STUBS
   Replace with real logic.
   ========================================= */

CREATE OR ALTER FUNCTION dbo.fn_MatchCount1
(
    @FullName   nvarchar(200),
    @Last4SSN   char(4),
    @MMYY_DOB   char(4),
    @ZipCode    char(5)
)
RETURNS int
AS
BEGIN
    -- TODO: implement real matching logic against your person/customer table(s)
    DECLARE @cnt int = 1;  -- stub
    RETURN @cnt;
END;
GO

CREATE OR ALTER FUNCTION dbo.fn_MatchCount2
(
    @FullSSN    char(9),
    @FullDOB    date
)
RETURNS int
AS
BEGIN
    -- TODO: implement real matching logic
    DECLARE @cnt int = 1;  -- stub
    RETURN @cnt;
END;
GO
/* ============================================================
   4) CREATE REP MATCH LOOKUP FUNCTION (STUB)
   ============================================================ */

CREATE OR ALTER FUNCTION dbo.fn_RepMatchCount1
(
    @RepName nvarchar(200),
    @RepNumber varchar(50),
    @FirmNumber varchar(50),
    @ReferenceAccountNumber varchar(50)
)
RETURNS int
AS
BEGIN
    -- TODO: implement real matching logic against your rep/account table(s)
    -- For now, return 1 to allow OTP flow
    DECLARE @cnt int = 1;  -- stub
    RETURN @cnt;
END;
GO

PRINT 'Created fn_RepMatchCount1 function (stub)';
GO