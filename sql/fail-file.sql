SET NOCOUNT ON;
SET XACT_ABORT ON;
UPDATE dbo.FileProcessing
SET Status='Failed', UpdatedAtUtc=SYSUTCDATETIME(), ErrorMessage=LEFT(@ErrorMessage, 4000)
WHERE FileKey=CONVERT(binary(32), @FileKey, 2) AND OwnerRunId=CONVERT(uniqueidentifier, @RunId)
    AND Status IN ('InProgress', 'Failed');
IF @@ROWCOUNT <> 1 THROW 51105, 'Cannot fail a file claim not owned by this run.', 1;
SELECT 'Failed' AS Status;
