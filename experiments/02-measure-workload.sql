/* 02-measure-workload.sql */

/*
  Run after table population in IndexDensityLab on a dedicated test
  instance. Warm by default. Cold SQL buffer pool tests are
  INSTANCE-WIDE and opt-in.

  Keep actual plan capture off for timed trials; inspect plans
  separately.

  Requires permission to query sys.dm_exec_query_stats and
  sys.dm_exec_sql_text (VIEW SERVER STATE or VIEW SERVER PERFORMANCE
  STATE on newer versions).
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;

IF DB_NAME() <> N'IndexDensityLab' OR @@TRANCOUNT <> 0
BEGIN
  THROW 50010, 'Use the dedicated IndexDensityLab database.', 1;
END;

DECLARE @Trials                       int = 7,
        @Cold                         bit = 0,
        @AllowInstanceWideBufferFlush bit = 0,
        @EmitStatisticsIO             bit = 0;

IF @Trials NOT BETWEEN 1 AND 30
BEGIN
  THROW 50011, 'Trials must be 1-30.', 1;
END;

IF @Cold = 1 AND @AllowInstanceWideBufferFlush = 0
BEGIN
  DECLARE @ColdError nvarchar(2048) =
    N'Cold tests clear the instance buffer pool. '
    + N'Explicit opt-in required.';

  THROW 50012, @ColdError, 1;
END;

DROP TABLE IF EXISTS #Layout, #Trials, #Probes, #Work, #Summary;

DECLARE @Rows int = (SELECT COUNT(*) FROM dbo.IDL_Seed);

DECLARE @Lo  int = @Rows / 4,
        @Hi  int = @Rows / 4 + @Rows / 10 - 1,
        @Tag nvarchar(36) = CONVERT(nvarchar(36), NEWID());

SELECT ServerName     = @@SERVERNAME,
       [Version]      = @@VERSION,
       Edition        = SERVERPROPERTY('Edition'),
       ProductVersion = SERVERPROPERTY('ProductVersion'),
       d.compatibility_level,
       d.recovery_model_desc,
       d.is_read_committed_snapshot_on,
       d.is_auto_update_stats_on,
       d.is_accelerated_database_recovery_on,
       SeedRows = @Rows,
       RunTag   = @Tag,
       ColdBufferPoolRequested = @Cold
  FROM sys.databases AS d
 WHERE d.[database_id] = DB_ID();

SELECT cpu_count,
       physical_memory_kb,
       sqlserver_start_time
  FROM sys.dm_os_sys_info;

SELECT [name], value_in_use
  FROM sys.configurations
 WHERE [name] IN
 (
   N'max server memory (MB)',
   N'max degree of parallelism',
   N'cost threshold for parallelism',
   N'optimize for ad hoc workloads'
 );

SELECT file_id,
       [name],
       type_desc,
       physical_name,
       SizeMB = [size] / 128.0
  FROM sys.database_files;

SELECT Variant = CONVERT(sysname, t.[name]),
       i.fill_factor,
       ips.index_depth,
       ips.record_count,
       ips.page_count,
       Density = ips.avg_page_space_used_in_percent,
       Fragmentation = ips.avg_fragmentation_in_percent,
       ips.avg_fragment_size_in_pages,
       LeafMB = ips.page_count / 128.0
  INTO #Layout
  FROM sys.tables AS t
 INNER JOIN sys.indexes AS i
    ON i.[object_id] = t.[object_id]
   AND i.index_id = 1
 CROSS APPLY sys.dm_db_index_physical_stats
       (DB_ID(), t.[object_id], 1, 1, 'DETAILED') AS ips
 WHERE SCHEMA_NAME(t.[schema_id]) = N'dbo'
   AND t.[name] IN
   (
     N'IDL_Dense',
     N'IDL_Sparse',
     N'IDL_Fragmented',
     N'IDL_Matched'
   )
   AND ips.index_level = 0
   AND ips.alloc_unit_type_desc = N'IN_ROW_DATA';

SELECT * FROM #Layout ORDER BY Variant;

IF (SELECT COUNT(*) FROM #Layout) <> 4
   OR EXISTS
   (
     SELECT 1 FROM #Layout WHERE record_count <> @Rows
   )
BEGIN
  DECLARE @LayoutError nvarchar(2048) =
    N'Layout or row count mismatch; '
    + N'rerun setup in a fresh database.';

  THROW 50013, @LayoutError, 1;
END;

/*
  Predeclared quality gates. Report failures rather than silently
  interpreting a confounded result as an isolated effect.
  Thresholds are experimental only.
*/

SELECT Comparison = 'Density',
       DensityDifferencePP = ABS(a.Density - b.Density),
       FragmentationDifferencePP =
         ABS(a.Fragmentation - b.Fragmentation),
       PageCountRatio = b.page_count * 1.0 / a.page_count,
       GatePassed = CONVERT(bit, CASE
         WHEN a.Density - b.Density >= 30
          AND a.Fragmentation <= 10
          AND b.Fragmentation <= 10 THEN 1 ELSE 0 END)
  FROM #Layout AS a CROSS JOIN #Layout AS b
 WHERE a.Variant = N'IDL_Dense'
   AND b.Variant = N'IDL_Sparse'

UNION ALL

SELECT 'Fragmentation',
       ABS(a.Density - b.Density),
       ABS(a.Fragmentation - b.Fragmentation),
       b.page_count * 1.0 / a.page_count,
       CONVERT(bit, CASE
         WHEN ABS(a.Density - b.Density) <= 3
          AND ABS(b.page_count * 1.0 / a.page_count - 1) <= 0.05
          AND a.Fragmentation <= 10
          AND b.Fragmentation >= 60
          AND a.index_depth = b.index_depth THEN 1 ELSE 0 END)
  FROM #Layout AS a CROSS JOIN #Layout AS b
 WHERE a.Variant = N'IDL_Matched'
   AND b.Variant = N'IDL_Fragmented';

/*
  Fixed 1,000 distinct pseudorandom probe keys (permutation for this
  population not assumed: take the first 1,000 sorted by
  deterministic hash + unique key).
*/

CREATE TABLE #Probes
(
  id int NOT NULL PRIMARY KEY
);

INSERT #Probes(id)
  SELECT TOP (1000) id
    FROM dbo.IDL_Seed
   ORDER BY HASHBYTES('SHA2_256', CONVERT(binary(4), id)), id;

CREATE TABLE #Trials
(
  Trial             int NOT NULL,
  Variant           sysname NOT NULL,
  Workload          varchar(24) NOT NULL,
  CacheMode         varchar(4) NOT NULL,
  [Result]          bigint NULL,
  LogicalReads      bigint NULL,
  PhysicalReads     bigint NULL,
  CPUus             bigint NULL,
  ElapsedUs         bigint NULL,
  DataFileReadOps   bigint NULL,
  DataFileReadBytes bigint NULL,
  PlanHash          binary(8) NULL,
  Valid             bit NOT NULL
);

CREATE TABLE #Work
(
  Workload varchar(24) NOT NULL PRIMARY KEY
);

INSERT #Work VALUES
  ('FullScan'),
  ('OrderedFullScan'),
  ('RangeSeek'),
  ('PointSeeks');

DECLARE @Trial     int = 1,
        @Variant   sysname,
        @Workload  varchar(24),
        @sql       nvarchar(max),
        @Result    bigint,
        @Prime     bigint,
        @Exec0     bigint,
        @Exec1     bigint,
        @Logical0  bigint,
        @Logical1  bigint,
        @Physical0 bigint,
        @Physical1 bigint,
        @CPU0      bigint,
        @CPU1      bigint,
        @Elapsed0  bigint,
        @Elapsed1  bigint,
        @Plan0     binary(8),
        @Plan1     binary(8),
        @Plans0    int,
        @Plans1    int,
        @IO0       bigint,
        @IO1       bigint,
        @Bytes0    bigint,
        @Bytes1    bigint,
        @Valid     bit,
        @Object    nvarchar(300),
        @Params    nvarchar(200) =
          N'@Lo int, @Hi int, @Result bigint OUTPUT',
        @RunTests  cursor;

WHILE @Trial <= @Trials
BEGIN
  /*
    Randomize table/workload order within each trial to reduce
    temporal bias.
  */

  SET @RunTests = CURSOR FAST_FORWARD FOR
    SELECT l.Variant, w.Workload
      FROM #Layout AS l CROSS JOIN #Work AS w
     ORDER BY NEWID();

  OPEN @RunTests;

  FETCH NEXT FROM @RunTests INTO @Variant, @Workload;

  WHILE @@FETCH_STATUS = 0
  BEGIN
    SET @Object = N'dbo.' + QUOTENAME(@Variant);

    SET @sql = N'/* IDL:' + @Tag + N':'
      + CONVERT(nvarchar(10), @Trial) + N' */ '
      + CASE @Workload
          WHEN 'FullScan' THEN N'
      SELECT @Result = COUNT_BIG(*)
        FROM ' + @Object + N' WITH (INDEX(1))'

          WHEN 'OrderedFullScan' THEN N'
      SELECT @Result = SUM(rn * (id % 101))
        FROM
        (
          SELECT id, rn = ROW_NUMBER() OVER (ORDER BY id)
            FROM ' + @Object + N' WITH (INDEX(1))
        ) AS s'

          WHEN 'RangeSeek' THEN N'
      SELECT @Result = SUM(CONVERT(bigint, id))
        FROM ' + @Object + N' WITH (INDEX(1), FORCESEEK)
       WHERE id BETWEEN @Lo AND @Hi'

          WHEN 'PointSeeks' THEN N'
      SELECT @Result = SUM(CONVERT(bigint, t.id))
        FROM #Probes AS p
       INNER LOOP JOIN ' + @Object + N' AS t
             WITH (INDEX(1), FORCESEEK)
          ON t.id = p.id'

        END + N'
      OPTION (MAXDOP 1, USE HINT(''DISALLOW_BATCH_MODE''));';

    /*
      Prime both plan and data; DMV snapshot before the
      measured execution.
    */

    EXEC sys.sp_executesql @sql, @Params,
      @Lo, @Hi, @Prime OUTPUT;

    SELECT @Exec0     = SUM(qs.execution_count),
           @Logical0  = SUM(qs.total_logical_reads),
           @Physical0 = SUM(qs.total_physical_reads),
           @CPU0      = SUM(qs.total_worker_time),
           @Elapsed0  = SUM(qs.total_elapsed_time),
           @Plans0    = COUNT(*),
           @Plan0     = CONVERT(binary(8),
             MAX(CONVERT(varchar(18), qs.query_plan_hash, 1)), 1)
      FROM sys.dm_exec_query_stats AS qs
     CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS st
     WHERE RIGHT(RTRIM(st.[text]), LEN(@sql)) = @sql;

    IF @Cold = 1
    BEGIN
      CHECKPOINT;
      DBCC DROPCLEANBUFFERS WITH NO_INFOMSGS;
    END;

    SELECT @IO0    = SUM(v.num_of_reads),
           @Bytes0 = SUM(v.num_of_bytes_read)
      FROM sys.dm_io_virtual_file_stats(DB_ID(), NULL) AS v
     INNER JOIN sys.database_files AS f
        ON f.file_id = v.file_id
     WHERE f.[type] = 0;

    IF @EmitStatisticsIO = 1 SET STATISTICS IO ON;

    EXEC sys.sp_executesql @sql, @Params,
      @Lo, @Hi, @Result OUTPUT;

    IF @EmitStatisticsIO = 1 SET STATISTICS IO OFF;

    SELECT @IO1    = SUM(v.num_of_reads),
           @Bytes1 = SUM(v.num_of_bytes_read)
      FROM sys.dm_io_virtual_file_stats(DB_ID(), NULL) AS v
     INNER JOIN sys.database_files AS f
        ON f.file_id = v.file_id
     WHERE f.[type] = 0;

    SELECT @Exec1     = SUM(qs.execution_count),
           @Logical1  = SUM(qs.total_logical_reads),
           @Physical1 = SUM(qs.total_physical_reads),
           @CPU1      = SUM(qs.total_worker_time),
           @Elapsed1  = SUM(qs.total_elapsed_time),
           @Plans1    = COUNT(*),
           @Plan1     = CONVERT(binary(8),
             MAX(CONVERT(varchar(18), qs.query_plan_hash, 1)), 1)
      FROM sys.dm_exec_query_stats AS qs
     CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS st
     WHERE RIGHT(RTRIM(st.[text]), LEN(@sql)) = @sql;

    SET @Valid = CASE
      WHEN @Plans0 = 1
       AND @Plans1 = 1
       AND @Exec0 = 1
       AND @Exec1 = 2
       AND @Plan0 = @Plan1
       AND @Prime = @Result
       AND @Logical1 >= @Logical0
       AND @Physical1 >= @Physical0
       AND @CPU1 >= @CPU0
       AND @Elapsed1 >= @Elapsed0 THEN 1 ELSE 0 END;

    INSERT #Trials
      SELECT @Trial,
             @Variant,
             @Workload,
             CASE @Cold WHEN 1 THEN 'Cold' ELSE 'Warm' END,
             @Result,
             CASE @Valid WHEN 1 THEN @Logical1 - @Logical0 END,
             CASE @Valid WHEN 1 THEN @Physical1 - @Physical0 END,
             CASE @Valid WHEN 1 THEN @CPU1 - @CPU0 END,
             CASE @Valid WHEN 1 THEN @Elapsed1 - @Elapsed0 END,
             CASE WHEN @IO1 >= @IO0 THEN @IO1 - @IO0 END,
             CASE WHEN @Bytes1 >= @Bytes0 THEN @Bytes1 - @Bytes0
               END,
             @Plan1,
             @Valid;

    FETCH NEXT FROM @RunTests INTO @Variant, @Workload;
  END;

  CLOSE @RunTests;
  DEALLOCATE @RunTests;

  SET @Trial += 1;
END;

/*
  Result consistency across variants and trials,
  not just prime vs. measured.
*/

SELECT Workload,
       MinResult = MIN([Result]),
       MaxResult = MAX([Result]),
       ResultMatches = CONVERT(bit, CASE
         WHEN MIN([Result]) = MAX([Result])
          AND COUNT([Result]) = COUNT(*) THEN 1 ELSE 0 END),
       InvalidTrials = SUM(CASE WHEN Valid = 0 THEN 1 ELSE 0 END)
  FROM #Trials
 GROUP BY Workload;

SELECT * FROM #Trials ORDER BY Workload, Variant, Trial;

/*
  Medians and ranges; PhysicalReads is DMV page-read count,
  not device I/O ops.

  PointSeeks totals include #Probes reads; report STATISTICS IO
  separately if needed.
*/

SELECT DISTINCT Variant,
       Workload,
       CacheMode,
       Samples = COUNT(*) OVER
         (PARTITION BY Variant, Workload, CacheMode),
       MedianLogicalReads = CONVERT(decimal(19,4),
         PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY LogicalReads)
         OVER (PARTITION BY Variant, Workload, CacheMode)),
       MedianPhysicalReads = CONVERT(decimal(19,4),
         PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY PhysicalReads)
         OVER (PARTITION BY Variant, Workload, CacheMode)),
       MedianDataFileReadOps = CONVERT(decimal(19,4),
         PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY DataFileReadOps)
         OVER (PARTITION BY Variant, Workload, CacheMode)),
       MedianDataFileReadMB = CONVERT(decimal(19,4),
         PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY DataFileReadBytes)
         OVER (PARTITION BY Variant, Workload, CacheMode)
         / 1048576.0),
       MedianCPUms = CONVERT(decimal(19,4),
         PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY CPUus)
         OVER (PARTITION BY Variant, Workload, CacheMode) / 1000.0),
       MedianElapsedMS = CONVERT(decimal(19,4),
         PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY ElapsedUs)
         OVER (PARTITION BY Variant, Workload, CacheMode) / 1000.0),
       MinElapsedMS = MIN(ElapsedUs)
         OVER (PARTITION BY Variant, Workload, CacheMode) / 1000.0,
       MaxElapsedMS = MAX(ElapsedUs)
         OVER (PARTITION BY Variant, Workload, CacheMode) / 1000.0,
       NonzeroPhysicalTrials = SUM(CASE
         WHEN PhysicalReads > 0 THEN 1 ELSE 0 END)
         OVER (PARTITION BY Variant, Workload, CacheMode)
  INTO #Summary
  FROM #Trials
 WHERE Valid = 1;

SELECT * FROM #Summary ORDER BY Workload, Variant;

/*
  A warm run with any physical reads is not an entirely
  memory-resident test.

  A cold run is cold only at SQL Server's buffer-pool layer,
  not storage cache.
*/