/* 05-statistics.sql

  Demonstrate a potential improvement from statistics alone, with no
  physical maintenance. A deliberately stale distribution is a
  mechanism demo, not a claim that automatic stats normally fail.

  Run only in IndexDensityLab.

  Review Messages (STATISTICS IO/TIME), result grids, and cached plans.
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;

IF DB_NAME() <> N'IndexDensityLab' OR @@TRANCOUNT <> 0
BEGIN;
  THROW 50030, 'Use the dedicated IndexDensityLab database.', 1;
END;

IF OBJECT_ID(N'dbo.IDL_Skew', N'U') IS NOT NULL
BEGIN;
  THROW 50031, 'IDL_Skew already exists; use a fresh lab database.', 1;
END;

CREATE TABLE dbo.IDL_Skew
(
  id       int NOT NULL PRIMARY KEY CLUSTERED,
  category int NOT NULL,
  filler   char(200) NOT NULL
);

INSERT dbo.IDL_Skew(id, category, filler)
SELECT id, id, filler
  FROM dbo.IDL_Seed
OPTION (MAXDOP 1);

CREATE INDEX IX_IDL_Skew_Category ON dbo.IDL_Skew(category)
  WITH (MAXDOP = 1, FILLFACTOR = 100, STATISTICS_NORECOMPUTE = ON);

UPDATE STATISTICS dbo.IDL_Skew IX_IDL_Skew_Category
  WITH FULLSCAN, NORECOMPUTE;

DECLARE @Rows int = (SELECT COUNT(*) FROM dbo.IDL_Seed);

UPDATE dbo.IDL_Skew
   SET category = 1
 WHERE id <= @Rows * 4 / 10;

/*
  No index modifications after this point. Ghost cleanup may still
  change reported NCI density, so capture it both before and after
  the statistics refresh.
*/

DECLARE @Phase     int = 0,
        @Trial     int,
        @PhaseName varchar(8),
        @Result    bigint,
        @Tag       nvarchar(36) = CONVERT(nvarchar(36), NEWID()),
        @sql       nvarchar(max),
        @Params    nvarchar(200)
                   = N'@Category int, @Result bigint OUTPUT';

WHILE @Phase <= 1
BEGIN
  SET @PhaseName = CASE @Phase
    WHEN 0 THEN 'Stale' ELSE 'Fresh' END;

  IF @Phase = 1
  BEGIN
    UPDATE STATISTICS dbo.IDL_Skew IX_IDL_Skew_Category
      WITH FULLSCAN, NORECOMPUTE;
  END;

  SELECT Phase = @PhaseName,
         i.[name],
         sp.last_updated,
         sp.[rows],
         sp.rows_sampled,
         sp.modification_counter,
         ips.page_count,
         avg_page_space_used_in_percent = CONVERT(decimal(19,4),
           ips.avg_page_space_used_in_percent),
         avg_fragmentation_in_percent = CONVERT(decimal(19,4),
           ips.avg_fragmentation_in_percent),
         ips.ghost_record_count
    FROM sys.indexes AS i
   CROSS APPLY sys.dm_db_stats_properties
         (i.[object_id], i.index_id) AS sp
   CROSS APPLY sys.dm_db_index_physical_stats
         (DB_ID(), i.[object_id], i.index_id, 1, 'DETAILED') AS ips
   WHERE i.[object_id] = OBJECT_ID(N'dbo.IDL_Skew')
     AND ips.index_level = 0
     AND ips.alloc_unit_type_desc = N'IN_ROW_DATA';

  SET @sql = N'/* IDL-skew:' + @Tag + N':' + @PhaseName + N' */
    SELECT @Result = SUM(CONVERT(bigint, CHECKSUM(filler)))
      FROM dbo.IDL_Skew
     WHERE category = @Category
    OPTION (MAXDOP 1, USE HINT(''DISALLOW_BATCH_MODE''));';

  /*
    Prime the plan and data. Use a distinct tag per phase, so both
    phases compile independently (not a test of plan invalidation).
  */

  EXEC sys.sp_executesql @sql, @Params, 1, @Result OUTPUT;

  SET @Trial = 1;

  WHILE @Trial <= 7
  BEGIN
    PRINT CONCAT(@PhaseName, ' trial ', @Trial);

    SET STATISTICS IO ON;
    SET STATISTICS TIME ON;

    EXEC sys.sp_executesql @sql, @Params, 1, @Result OUTPUT;

    SET STATISTICS TIME OFF;
    SET STATISTICS IO OFF;

    SELECT Phase    = @PhaseName,
           Trial    = @Trial,
           [Result] = @Result;

    SET @Trial += 1;
  END;

  SELECT Phase = @PhaseName,
         q.execution_count,
         q.total_logical_reads,
         q.total_physical_reads,
         q.total_worker_time,
         q.total_elapsed_time,
         p.query_plan
    FROM sys.dm_exec_query_stats AS q
   CROSS APPLY sys.dm_exec_sql_text(q.sql_handle) AS st
   OUTER APPLY sys.dm_exec_query_plan(q.plan_handle) AS p
   WHERE RIGHT(RTRIM(st.[text]), LEN(@sql)) = @sql;

  /*
    Actual plan, separate from the timed trials.
    Save the XML for publication.
  */

  SET STATISTICS XML ON;

  EXEC sys.sp_executesql @sql, @Params, 1, @Result OUTPUT;

  SET STATISTICS XML OFF;

  SET @Phase += 1;
END;