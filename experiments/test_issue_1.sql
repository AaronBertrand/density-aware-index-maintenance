/*
  AIM 0.1.2 / Issue #1: manual integration tests.

  Run only in a disposable user database on a test instance.
  Install the proposed 0.1.2 procedure in DBMaintenance first
  (or edit the three-part procedure references below).
  Allow several hundred MiB of data/log space for these tables.
  No instance-wide cache flush or production maintenance commands.
  Run setup once; run the numbered test blocks in the same session.
*/
SET NOCOUNT ON;
SET IMPLICIT_TRANSACTIONS OFF;

IF DB_ID() <= 4 OR DB_NAME() = N'DBMaintenance'
   OR @@TRANCOUNT <> 0 OR SCHEMA_ID(N'AIM012Lab') IS NOT NULL
BEGIN;
  THROW 51000,
        N'Use a disposable database with no AIM012Lab schema.', 1;
END;

EXEC sys.sp_executesql N'CREATE SCHEMA AIM012Lab;';

CREATE TABLE AIM012Lab.LobNone
(
  id int NOT NULL PRIMARY KEY,
  filler char(400) NOT NULL DEFAULT 'x'
);
CREATE TABLE AIM012Lab.LobBig
(
  id int NOT NULL PRIMARY KEY,
  filler char(400) NOT NULL DEFAULT 'x',
  doc nvarchar(max) NULL
);
CREATE TABLE AIM012Lab.OverflowData
(
  id int NOT NULL PRIMARY KEY,
  a varchar(5000) NOT NULL,
  b varchar(5000) NOT NULL
);

INSERT AIM012Lab.LobNone WITH (TABLOCK) (id)
SELECT TOP (20000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL))
FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;

INSERT AIM012Lab.LobBig WITH (TABLOCK) (id, doc)
SELECT TOP (20000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
       REPLICATE(CONVERT(nvarchar(max), N'x'), 8000)
FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;

INSERT AIM012Lab.OverflowData WITH (TABLOCK) (id, a, b)
SELECT TOP (2000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
       REPLICATE('a', 5000), REPLICATE('b', 5000)
FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
GO

/* Baseline metadata: verify that the intended allocations exist. */
SELECT TableName = OBJECT_NAME([object_id]),
       LeafPages = in_row_data_page_count,
       InRowUsedPages = in_row_used_page_count,
       LOBPages = lob_used_page_count,
       OverflowPages = row_overflow_used_page_count,
       TotalUsedPages = used_page_count
FROM sys.dm_db_partition_stats
WHERE [object_id] IN
(
  OBJECT_ID(N'AIM012Lab.LobNone'),
  OBJECT_ID(N'AIM012Lab.LobBig'),
  OBJECT_ID(N'AIM012Lab.OverflowData')
)
AND [index_id] = 1;
GO

/*
  1. DETAILED: a modest per-partition budget fits LobNone but not
     LobBig. Expected: one COLLECTED and one skipped (among these
     two tables); OverflowData is also considered in this call.
     The skipped row remains present, with NULL physical metrics.
*/
DECLARE @DB sysname = DB_NAME();
EXEC DBMaintenance.dbo.AssessIndexMaintenance
  @DBName = @DB,
  @SchemaName = N'AIM012Lab',
  @MinLeafPages = 1,
  @ScanMode = 'DETAILED',
  @MaxInspectionPages = NULL,
  @MaxPartitionInspectionPages = 20000,
  @MaxCollectionSeconds = NULL;
GO

/*
  2. Same LOB partition, with opt-in downgrade. Expected: COLLECTED,
     ScanModeUsed = SAMPLED, DowngradedPartitions = 1. The estimate
     should include in-row pages plus about 400 LOB page equivalents.
*/
DECLARE @DB sysname = DB_NAME();
EXEC DBMaintenance.dbo.AssessIndexMaintenance
  @DBName = @DB,
  @SchemaName = N'AIM012Lab',
  @TableName = N'LobBig',
  @MinLeafPages = 1,
  @ScanMode = 'DETAILED',
  @MaxInspectionPages = NULL,
  @MaxPartitionInspectionPages = 20000,
  @MaxCollectionSeconds = NULL,
  @AllowScanModeDowngrade = 1;
GO

/*
  3. Row-overflow: budget covers in-row used pages, but not the
     full allocation. Expected: SKIPPED - PARTITION BUDGET.
*/
DECLARE @DB sysname = DB_NAME(), @Budget bigint;
SELECT @Budget = in_row_used_page_count
FROM sys.dm_db_partition_stats
WHERE [object_id] = OBJECT_ID(N'AIM012Lab.OverflowData')
  AND [index_id] = 1;

EXEC DBMaintenance.dbo.AssessIndexMaintenance
  @DBName = @DB,
  @SchemaName = N'AIM012Lab',
  @TableName = N'OverflowData',
  @MinLeafPages = 1,
  @ScanMode = 'DETAILED',
  @MaxInspectionPages = NULL,
  @MaxPartitionInspectionPages = @Budget,
  @MaxCollectionSeconds = NULL;
GO

/*
  4. Cumulative budget only. Expected: at least one attempted and
     at least one SKIPPED - COLLECTION BUDGET. Charged pages <=
     configured budget. Any later affordable partition can proceed.
     Choose the maximum total size so at least one partition fits.
*/
DECLARE @DB sysname = DB_NAME(), @Budget bigint;
SELECT @Budget = MAX(used_page_count)
FROM sys.dm_db_partition_stats
WHERE [object_id] IN
(
  OBJECT_ID(N'AIM012Lab.LobNone'),
  OBJECT_ID(N'AIM012Lab.LobBig'),
  OBJECT_ID(N'AIM012Lab.OverflowData')
)
AND [index_id] = 1;

EXEC DBMaintenance.dbo.AssessIndexMaintenance
  @DBName = @DB,
  @SchemaName = N'AIM012Lab',
  @MinLeafPages = 1,
  @ScanMode = 'DETAILED',
  @MaxInspectionPages = @Budget,
  @MaxPartitionInspectionPages = NULL,
  @MaxCollectionSeconds = NULL;
GO

/*
  5. No physical inspection. Expected: NOT REQUESTED, NULL
     ScanModeUsed and ChargedInspectionPages on all detailed rows,
     zero attempted/skipped partitions, stats assessment still present.
*/
DECLARE @DB sysname = DB_NAME();
EXEC DBMaintenance.dbo.AssessIndexMaintenance
  @DBName = @DB,
  @SchemaName = N'AIM012Lab',
  @MinLeafPages = 1,
  @IncludePhysicalStats = 0,
  @MaxInspectionPages = 1;
GO

/*
  6. Disable every new guardrail. Expected: all three partitions
     collected and no downgrades, unless independently unavailable.
     Use these measurements to compare with 0.1.1 on the same data.
*/
DECLARE @DB sysname = DB_NAME();
EXEC DBMaintenance.dbo.AssessIndexMaintenance
  @DBName = @DB,
  @SchemaName = N'AIM012Lab',
  @MinLeafPages = 1,
  @ScanMode = 'DETAILED',
  @MaxInspectionPages = NULL,
  @MaxPartitionInspectionPages = NULL,
  @MaxCollectionSeconds = NULL;
GO

/*
  7. Time guardrail. Expected: no new DMF calls once time expires.
     A call already in progress is allowed to finish. If the lab
     completes in less than one second, no skip is expected.
     Use a larger disposable dataset if needed to exercise this path.
*/
DECLARE @DB sysname = DB_NAME();
EXEC DBMaintenance.dbo.AssessIndexMaintenance
  @DBName = @DB,
  @SchemaName = N'AIM012Lab',
  @MinLeafPages = 1,
  @ScanMode = 'DETAILED',
  @MaxInspectionPages = NULL,
  @MaxPartitionInspectionPages = NULL,
  @MaxCollectionSeconds = 1;
GO

/*
  8. Condensed output, with budget skips. Expected: one review
     result set and a severity-10 informational message. No physical
     review candidates for skipped partitions.
*/
DECLARE @DB sysname = DB_NAME();
EXEC DBMaintenance.dbo.AssessIndexMaintenance
  @DBName = @DB,
  @SchemaName = N'AIM012Lab',
  @MinLeafPages = 1,
  @OutputMode = 2,
  @MaxInspectionPages = 1;
GO

/*
  9. Invalid input. Expected: error 50202 for zero budgets/time
     and a NULL downgrade flag. Each call must throw.
*/
DECLARE @DB sysname = DB_NAME(), @Case int = 1;
WHILE @Case <= 4
BEGIN;
  BEGIN TRY
    IF @Case = 1
      EXEC DBMaintenance.dbo.AssessIndexMaintenance
        @DBName = @DB, @MaxInspectionPages = 0;
    IF @Case = 2
      EXEC DBMaintenance.dbo.AssessIndexMaintenance
        @DBName = @DB, @MaxPartitionInspectionPages = 0;
    IF @Case = 3
      EXEC DBMaintenance.dbo.AssessIndexMaintenance
        @DBName = @DB, @MaxCollectionSeconds = 0;
    IF @Case = 4
      EXEC DBMaintenance.dbo.AssessIndexMaintenance
        @DBName = @DB, @AllowScanModeDowngrade = NULL;
    THROW 51001,
          N'Expected invalid parameter error 50202.', 1;
  END TRY
  BEGIN CATCH
    IF ERROR_NUMBER() <> 50202
    BEGIN;
      THROW;
    END;
    SELECT TestCase = @Case, Result = 'PASS';
  END CATCH;
  SET @Case += 1;
END;
GO

/*
  10. Mode 1 compatibility and independent statistics review.
      Create a fresh statistic and modify its leading column, then
      skip all physical inspections with a one-page budget. Expect
      no result sets from AIM itself, a skip message, and a stats
      candidate in the caller-owned table.
*/
CREATE STATISTICS AIM012LabFiller ON AIM012Lab.LobNone(filler)
  WITH FULLSCAN;
UPDATE AIM012Lab.LobNone SET filler = 'y';
GO

CREATE TABLE #AIMActionOutput
(
  ServerName sysname, DatabaseName sysname, SchemaName sysname,
  TableName sysname, ObjectName sysname, ObjectType varchar(16),
  partition_number int NULL, [Action] varchar(32),
  Reason varchar(100), [FillFactor] int NULL,
  Density decimal(6,2) NULL, Fragmentation decimal(6,2) NULL,
  PotentialMiB decimal(19,2) NULL,
  PotentialReductionPct decimal(6,2) NULL,
  UsageRowPresent bit NULL, range_scan_count bigint NULL,
  StatsModifications bigint NULL,
  StatsModificationPct decimal(28,2) NULL,
  StatsNoRecompute bit NULL, [object_id] int, IndexOrStatsID int
);
DECLARE @DB sysname = DB_NAME();
EXEC DBMaintenance.dbo.AssessIndexMaintenance
  @DBName = @DB,
  @SchemaName = N'AIM012Lab',
  @MinLeafPages = 1,
  @OutputMode = 1,
  @MaxInspectionPages = 1;

IF NOT EXISTS
(
  SELECT 1 FROM #AIMActionOutput
  WHERE ObjectName = N'AIM012LabFiller'
    AND [Action] = 'REVIEW STATISTICS UPDATE'
)
BEGIN;
  THROW 51002,
        N'Expected independent statistics review candidate.', 1;
END;
IF EXISTS
(
  SELECT 1 FROM #AIMActionOutput WHERE ObjectType = 'INDEX'
)
BEGIN;
  THROW 51003,
        N'Unexpected index candidate without physical inspection.', 1;
END;
SELECT * FROM #AIMActionOutput;
DROP TABLE #AIMActionOutput;
GO

/*
  11. Small allocation units in SAMPLED mode.
      The row-overflow unit should have fewer than 10,000 pages.
      With a one-page shortfall, even the requested downgrade must
      not allow inspection. This also exercises the NULL total limit.
*/
DECLARE @DB sysname = DB_NAME(), @Budget bigint;
SELECT @Budget = used_page_count - 1
FROM sys.dm_db_partition_stats
WHERE [object_id] = OBJECT_ID(N'AIM012Lab.OverflowData')
  AND [index_id] = 1
  AND in_row_data_page_count < 10000
  AND row_overflow_used_page_count BETWEEN 1 AND 9999
  AND lob_used_page_count = 0;

IF @Budget IS NULL
BEGIN;
  THROW 51004,
        N'Lab does not meet the small-allocation assumptions.', 1;
END;

EXEC DBMaintenance.dbo.AssessIndexMaintenance
  @DBName = @DB,
  @SchemaName = N'AIM012Lab',
  @TableName = N'OverflowData',
  @MinLeafPages = 1,
  @ScanMode = 'DETAILED',
  @MaxInspectionPages = NULL,
  @MaxPartitionInspectionPages = @Budget,
  @MaxCollectionSeconds = NULL,
  @AllowScanModeDowngrade = 1;
/* Expected: SKIPPED - PARTITION BUDGET, no charged pages. */
GO

/*
  Optional cleanup: select and run only after reviewing the results.

  DROP TABLE AIM012Lab.LobNone;
  DROP TABLE AIM012Lab.LobBig;
  DROP TABLE AIM012Lab.OverflowData;
  DROP SCHEMA AIM012Lab;
*/
