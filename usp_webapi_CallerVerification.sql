
/* =========================================
   WRAPPER PROCEDURE WITH ERROR HANDLING
   ========================================= */

CREATE OR ALTER PROCEDURE dbo.usp_webapi_CallerVerification
    @SessionId      uniqueidentifier = NULL,
    @EventCode      varchar(60),
    @PayloadJson    nvarchar(max) = N'{}',
	@ErrorCode		int = 0 Out,
	@ErrorMessage VarChar(255) = NULL Out
AS
BEGIN
    SET NOCOUNT ON;
    
    -- Initialize output parameter
    SET @ErrorMessage = 'Success';
	SET @ErrorCode = 0
    
    BEGIN TRY
        -- Call the actual procedure
        EXEC dbo.usp_api_CallerVerification 
            @SessionId = @SessionId,
            @EventCode = @EventCode,
            @PayloadJson = @PayloadJson;
            
    END TRY
    BEGIN CATCH
        -- Capture error details
		SELECT 
            null AS SessionId,
            NULL AS CurrentState,
            null AS Status,
            NULL AS Prompt,
            NULL AS FlowType,
            NULL AS FlowID,
            NULL AS IsTerminal,
            NULL AS Outcome,
            NULL AS EscalationReason,
            NULL AS Message

        Select @ErrorCode = -100,
			@ErrorMessage =  ERROR_MESSAGE()
        
        -- Return error code to indicate failure
        RETURN @ErrorCode;
    END CATCH
    
    -- Return 0 to indicate success
    RETURN 0;
END;
GO

	