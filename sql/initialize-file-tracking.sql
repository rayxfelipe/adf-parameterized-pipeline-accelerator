SET NOCOUNT ON;
SET XACT_ABORT ON;
BEGIN TRANSACTION;

IF OBJECT_ID(N'dbo.FileProcessing', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.FileProcessing (
        FileKey binary(32) NOT NULL PRIMARY KEY,
        SourcePath nvarchar(1100) COLLATE Latin1_General_100_BIN2 NOT NULL,
        SinkPath nvarchar(1100) COLLATE Latin1_General_100_BIN2 NOT NULL,
        Status varchar(16) NOT NULL CHECK (Status IN ('InProgress', 'Completed', 'Failed')),
        OwnerRunId uniqueidentifier NOT NULL,
        AttemptCount int NOT NULL,
        CreatedAtUtc datetime2 NOT NULL DEFAULT SYSUTCDATETIME(),
        UpdatedAtUtc datetime2 NOT NULL,
        CompletedAtUtc datetime2 NULL,
        ErrorMessage nvarchar(4000) NULL
    );
END;

DECLARE @sid varbinary(16) = CONVERT(varbinary(16), CONVERT(uniqueidentifier, @FactoryClientId));
IF DATABASE_PRINCIPAL_ID(N'acc_FileProcessor') IS NULL
BEGIN
    DECLARE @createUser nvarchar(max) = N'CREATE USER [acc_FileProcessor] WITH SID='
        + CONVERT(varchar(34), @sid, 1) + N', TYPE=E;';
    EXEC sp_executesql @createUser;
END;
IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'acc_FileProcessor' AND sid = @sid AND type = 'E')
    THROW 51100, 'Existing file-processing user does not match the factory identity.', 1;

GRANT CONNECT TO acc_FileProcessor;
GRANT SELECT, INSERT, UPDATE ON OBJECT::dbo.FileProcessing TO acc_FileProcessor;
COMMIT;
SELECT DB_NAME() AS TrackingDatabase, COUNT(*) AS TrackedFiles FROM dbo.FileProcessing;
