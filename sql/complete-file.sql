SET NOCOUNT ON;
SET XACT_ABORT ON;
UPDATE dbo.FileProcessing
SET Status='Completed', UpdatedAtUtc=SYSUTCDATETIME(),
    CompletedAtUtc=COALESCE(CompletedAtUtc, SYSUTCDATETIME()), ErrorMessage=NULL
WHERE FileKey=CONVERT(binary(32), @FileKey, 2) AND OwnerRunId=CONVERT(uniqueidentifier, @RunId)
    AND Status IN ('InProgress', 'Completed');
IF @@ROWCOUNT <> 1 THROW 51104, 'Cannot complete a file claim not owned by this run.', 1;
SELECT 'Completed' AS Status;
