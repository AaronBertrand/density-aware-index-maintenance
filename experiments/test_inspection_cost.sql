/*
  AIM 0.1.2 / Issue #1: inspection cost measurement.
  Run after the setup in test_issue_1.sql in AIM012Regression.
  Run once warm (default), then optionally cold on an isolated
  instance. Cold mode evicts clean buffers across the instance.
  Estimates describe page equivalents, not guaranteed I/O limits.
*/
USE AIM012Regression;
GO
SET NOCOUNT ON;
SET IMPLICIT_TRANSACTIONS OFF;

DECLARE @ColdCache bit = 0,
        @AllowInstanceWideBufferFlush bit = 0;

IF DB_NAME() <> N'AIM012Regression' OR @@TRANCOUNT <> 0
BEGIN;
  THROW 50000,
        N'Use AIM012Regression in autocommit mode.', 1;
END;

IF @ColdCache = 1 AND @AllowInstanceWideBufferFlush = 0
BEGIN;
  THROW 50002,
        N'Instance-wide buffer flush not authorized.', 1;
END;

DROP TABLE IF EXISTS #InspectionCost;
DROP TABLE IF EXISTS #InspectionTargets;

/* Derive the same estimates as AIM from current metadata. */
SELECT v.TableName, p.[object_id],
  DetailedPages = p.used_page_count,
  SampledPages = p.in_row_used_page_count
    - p.in_row_data_page_count
    + CASE WHEN p.in_row_data_page_count < 10000
        THEN p.in_row_data_page_count
        ELSE (p.in_row_data_page_count + 99) / 100 END
    + CASE WHEN p.lob_used_page_count < 10000
        THEN p.lob_used_page_count
        ELSE (p.lob_used_page_count + 99) / 100 END
    + CASE WHEN p.row_overflow_used_page_count < 10000
        THEN p.row_overflow_used_page_count
        ELSE (p.row_overflow_used_page_count + 99) / 100 END
INTO #InspectionTargets
FROM (VALUES (N'LobNone'), (N'LobBig'), (N'OverflowData'))
  AS v(TableName)
INNER JOIN sys.dm_db_partition_stats AS p
  ON p.[object_id] = OBJECT_ID(
    N'AIM012Lab.' + QUOTENAME(v.TableName), N'U')
WHERE p.[index_id] = 1 AND p.partition_number = 1;

IF (SELECT COUNT(*) FROM #InspectionTargets) <> 3
BEGIN;
  THROW 50001,
        N'Expected three regression tables.', 1;
END;

CREATE TABLE #InspectionCost
(
  [Pass]              int,
  TableName           sysname,
  ScanMode            varchar(8),
  EstimatedPages      bigint,
  LogicalReads        bigint,
  PhysicalReads       bigint,
  DataFileReads       bigint,
  DataFileReadMiB     decimal(19,2),
  CPUms               int,
  ElapsedMs           decimal(19,3),
  Density             decimal(9,2),
  Fragmentation       decimal(9,2)
);

DECLARE
  @Pass            int = 1,
  @TableName       sysname,
  @ObjectID        int,
  @ScanMode        varchar(8),
  @EstimatedPages  bigint,
  @LogicalBefore   bigint,
  @LogicalAfter    bigint,
  @PhysicalBefore  bigint,
  @PhysicalAfter   bigint,
  @FileReadsBefore bigint,
  @FileReadsAfter  bigint,
  @BytesBefore     bigint,
  @BytesAfter      bigint,
  @CPUBefore       int,
  @CPUAfter        int,
  @Started         datetime2(7),
  @Finished        datetime2(7),
  @Density         decimal(9,2),
  @Fragmentation   decimal(9,2);

DECLARE @c cursor;

/* Prime all three targets before warm-cache measurements. */
IF @ColdCache = 0
BEGIN
  SET @c = CURSOR LOCAL FAST_FORWARD FOR
    SELECT [object_id] FROM #InspectionTargets;
  OPEN @c;
  FETCH NEXT FROM @c INTO @ObjectID;
  WHILE @@FETCH_STATUS = 0
  BEGIN
    SELECT @Density = avg_page_space_used_in_percent
    FROM sys.dm_db_index_physical_stats
      (DB_ID(), @ObjectID, 1, 1, 'DETAILED')
    WHERE alloc_unit_type_desc = N'IN_ROW_DATA'
      AND index_level = 0;
    FETCH NEXT FROM @c INTO @ObjectID;
  END;
  CLOSE @c;
  DEALLOCATE @c;
END;

WHILE @Pass <= 3
BEGIN
  SET @c = CURSOR LOCAL FAST_FORWARD FOR
    SELECT v.TableName, v.[object_id], m.ScanMode,
      CASE m.ScanMode
        WHEN 'SAMPLED' THEN v.SampledPages
        ELSE v.DetailedPages
      END
    FROM #InspectionTargets AS v
    CROSS JOIN (VALUES ('SAMPLED'), ('DETAILED')) AS m(ScanMode)
    ORDER BY v.TableName,
      CASE WHEN @Pass % 2 = 1 THEN m.ScanMode END DESC,
      m.ScanMode;

  OPEN @c;
  FETCH NEXT FROM @c
    INTO @TableName, @ObjectID, @ScanMode, @EstimatedPages;

  WHILE @@FETCH_STATUS = 0
  BEGIN
    IF @ColdCache = 1
    BEGIN
      /* Exclude checkpoint and eviction from measurements. */
      CHECKPOINT;
      DBCC DROPCLEANBUFFERS WITH NO_INFOMSGS;
    END;

    SELECT
      @FileReadsBefore = SUM(v.num_of_reads),
      @BytesBefore = SUM(v.num_of_bytes_read)
    FROM sys.dm_io_virtual_file_stats(DB_ID(), NULL) AS v
    INNER JOIN sys.database_files AS f
      ON v.[file_id] = f.[file_id]
    WHERE f.[type] = 0;

    SELECT
      @LogicalBefore = logical_reads,
      @PhysicalBefore = reads,
      @CPUBefore = cpu_time
    FROM sys.dm_exec_requests
    WHERE session_id = @@SPID;

    SET @Density = NULL;
    SET @Fragmentation = NULL;
    SET @Started = SYSUTCDATETIME();

    SELECT
      @Density = avg_page_space_used_in_percent,
      @Fragmentation = avg_fragmentation_in_percent
    FROM sys.dm_db_index_physical_stats
      (DB_ID(), @ObjectID, 1, 1, @ScanMode)
    WHERE alloc_unit_type_desc = N'IN_ROW_DATA'
      AND index_level = 0;

    SET @Finished = SYSUTCDATETIME();

    SELECT
      @LogicalAfter = logical_reads,
      @PhysicalAfter = reads,
      @CPUAfter = cpu_time
    FROM sys.dm_exec_requests
    WHERE session_id = @@SPID;

    SELECT
      @FileReadsAfter = SUM(v.num_of_reads),
      @BytesAfter = SUM(v.num_of_bytes_read)
    FROM sys.dm_io_virtual_file_stats(DB_ID(), NULL) AS v
    INNER JOIN sys.database_files AS f
      ON v.[file_id] = f.[file_id]
    WHERE f.[type] = 0;

    INSERT #InspectionCost
    SELECT @Pass, @TableName, @ScanMode, @EstimatedPages,
      @LogicalAfter - @LogicalBefore,
      @PhysicalAfter - @PhysicalBefore,
      @FileReadsAfter - @FileReadsBefore,
      (@BytesAfter - @BytesBefore) / 1048576.0,
      @CPUAfter - @CPUBefore,
      DATEDIFF_BIG(microsecond,
        @Started, @Finished) / 1000.0,
      @Density, @Fragmentation;

    FETCH NEXT FROM @c
      INTO @TableName, @ObjectID, @ScanMode, @EstimatedPages;
  END;

  CLOSE @c;
  DEALLOCATE @c;
  SET @Pass += 1;
END;

SELECT * FROM #InspectionCost
ORDER BY TableName, [Pass], ScanMode;

SELECT TableName, ScanMode, EstimatedPages,
  EstimatedMiB = CONVERT(decimal(19,2), EstimatedPages / 128.0),
  AvgLogicalReads = AVG(LogicalReads * 1.0),
  AvgPhysicalReads = AVG(PhysicalReads * 1.0),
  AvgDataFileReads = AVG(DataFileReads * 1.0),
  AvgDataFileReadMiB = AVG(DataFileReadMiB),
  AvgCPUms = AVG(CPUms * 1.0),
  AvgElapsedMs = AVG(ElapsedMs),
  MinDensity = MIN(Density),
  MaxDensity = MAX(Density)
FROM #InspectionCost
GROUP BY TableName, ScanMode, EstimatedPages
ORDER BY TableName, ScanMode;
