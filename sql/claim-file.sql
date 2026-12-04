SET NOCOUNT ON;
SET XACT_ABORT ON;

IF @FolderPath IS NULL OR @FileName IS NULL OR @StorageAccount IS NULL
    OR LEN(@StorageAccount) = 0 OR LEN(@FileName) = 0
    OR (@FolderPath COLLATE Latin1_General_100_BIN2 <> N'landing/event-inbox'
        AND LEFT(@FolderPath, 20) COLLATE Latin1_General_100_BIN2 <> N'landing/event-inbox/')
    OR RIGHT(@FolderPath, 1) = N'/'
    OR DATALENGTH(@FileName) <> DATALENGTH(TRIM(@FileName))
    OR CHARINDEX(N'/', @FileName) > 0 OR CHARINDEX(N'\', @FileName) > 0
    OR CHARINDEX(N'*', @FileName) > 0 OR CHARINDEX(N'?', @FileName) > 0
    OR CHARINDEX(NCHAR(9), @FileName + @FolderPath) > 0
    OR CHARINDEX(NCHAR(10), @FileName + @FolderPath) > 0
    OR CHARINDEX(NCHAR(13), @FileName + @FolderPath) > 0
    OR LEN(@FolderPath + N'/' + @FileName) > 1024
    THROW 51101, 'Use an immutable file under landing/event-inbox, with a nonblank literal filename and a valid blob path.', 1;

DECLARE @source nvarchar(1100) = @FolderPath + N'/' + @FileName;
DECLARE @sink nvarchar(1100) = N'curated/event-copies/' + SUBSTRING(@source, 9, 1100);
DECLARE @key binary(32) = HASHBYTES('SHA2_256', @StorageAccount + N'/' + @source);
DECLARE @owner uniqueidentifier = CONVERT(uniqueidentifier, @RunId);
DECLARE @lockName nvarchar(255) = N'acc-file-' + CONVERT(varchar(64), @key, 2);
DECLARE @lockResult int, @shouldCopy int = 0, @disposition varchar(32);

BEGIN TRY
    BEGIN TRANSACTION;
    -- Lock the identity, including the absent-row case; unrelated files use different locks.
    EXEC @lockResult = sys.sp_getapplock @Resource=@lockName, @LockMode='Exclusive',
        @LockOwner='Transaction', @LockTimeout=30000;
    IF @lockResult < 0 THROW 51102, 'Timed out acquiring the file-processing claim.', 1;
    IF EXISTS (SELECT 1 FROM dbo.FileProcessing WHERE FileKey=@key AND
        (SourcePath <> @source OR SinkPath <> @sink))
        THROW 51103, 'File identity collision or routing mismatch. Manual investigation required.', 1;

    IF NOT EXISTS (SELECT 1 FROM dbo.FileProcessing WHERE FileKey=@key)
    BEGIN
        INSERT dbo.FileProcessing(FileKey, SourcePath, SinkPath, Status, OwnerRunId, AttemptCount, UpdatedAtUtc)
        VALUES (@key, @source, @sink, 'InProgress', @owner, 1, SYSUTCDATETIME());
        SET @shouldCopy = 1;
    END
    ELSE IF EXISTS (SELECT 1 FROM dbo.FileProcessing WHERE FileKey=@key AND Status='Failed')
    BEGIN
        UPDATE dbo.FileProcessing SET Status='InProgress', OwnerRunId=@owner, AttemptCount=AttemptCount+1,
            UpdatedAtUtc=SYSUTCDATETIME(), CompletedAtUtc=NULL, ErrorMessage=NULL WHERE FileKey=@key;
        SET @shouldCopy = 1;
    END
    ELSE IF EXISTS (SELECT 1 FROM dbo.FileProcessing WHERE FileKey=@key AND Status='InProgress' AND OwnerRunId=@owner)
        SET @shouldCopy = 1;

    SET @disposition = CASE WHEN @shouldCopy=1 THEN 'Claimed'
        WHEN EXISTS (SELECT 1 FROM dbo.FileProcessing WHERE FileKey=@key AND Status='Completed') THEN 'AlreadyCompleted'
        ELSE 'AlreadyInProgress' END;
    COMMIT;
    SELECT @shouldCopy AS ShouldCopy, @disposition AS Disposition,
        SUBSTRING(@FolderPath, 9, 1100) AS SourceFolder,
        N'event-copies/' + SUBSTRING(@FolderPath, 9, 1100) AS SinkFolder,
        CONVERT(varchar(64), @key, 2) AS FileKey;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;
    THROW;
END CATCH;
