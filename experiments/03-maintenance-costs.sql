/* 03-maintenance-costs.sql */

/*
  Independent treatments, not cumulative: seven newly constructed
  copies. Run after 01 in the dedicated IndexDensityLab database only.

  This is a pilot for physical maintenance cost, NOT a stale-statistics
  plan regression demo. All seven copies begin with freshly updated
  index stats.

  VFS counters represent file I/O, not exact transaction log generation.
  Rebuild is offline, nonresumable, single-threaded; REORGANIZE is
  serial.

  Do not run in production. Cold runs evict clean buffers instance-wide.
  Original IDL_* read-test tables are not modified. To repeat, remove
  only the seven IDL_M_* tables created here (after saving results).
*/

SET NOCOUNT ON;
SET XACT_ABORT ON;

/* Safe defaults: warm buffer pool only. */

DECLARE @Trials                       int = 7,
        @RunCold                      bit = 0,
        @AllowInstanceWideBufferFlush bit = 0;

/*
  To reproduce the initial experiment on a dedicated test instance,
  replace the declarations above with:

  DECLARE @Trials                       int = 7,
          @RunCold                      bit = 1,
          @AllowInstanceWideBufferFlush bit = 1;

  For subsequent maintenance cost replications:

  DECLARE @Trials                       int = 1,
          @RunCold                      bit = 0,
          @AllowInstanceWideBufferFlush bit = 0;
*/

IF @RunCold = 1 AND @AllowInstanceWideBufferFlush = 0
BEGIN
  DECLARE @ColdError nvarchar(2048) =
    N'Cold tests require explicit permission to flush '
    + N'instance buffers.';

  THROW 50022, @ColdError, 1;
END;

IF @Trials NOT BETWEEN 1 AND 30
BEGIN
  THROW 50023, 'Trials must be 1-30.', 1;
END;

IF DB_NAME() <> N'IndexDensityLab' OR @@TRANCOUNT <> 0
BEGIN
  THROW 50020, 'Use the dedicated IndexDensityLab database.', 1;
END;

IF EXISTS
(
  SELECT 1 FROM sys.tables
   WHERE [schema_id] = SCHEMA_ID(N'dbo')
     AND [name] LIKE N'IDL[_]M[_]%'
)
BEGIN
  DECLARE @CopiesError nvarchar(2048) =
    N'Maintenance copies already exist. Save results and remove '
    + N'the seven maintenance copies before rerunning.';

  THROW 50021, @CopiesError, 1;
END;

DECLARE @Passes   int = 32,
        @Rows     int = (SELECT COUNT(*) FROM dbo.IDL_Seed),
        @Table    sysname,
        @Action   varchar(20),
        @sql      nvarchar(max),
        @Pass     int,
        @ObjectID int,
        @Result   bigint,
        @Run      int,
        @Before   datetime2(7),
        @After    datetime2(7);

DROP TABLE IF EXISTS #Arms, #Physical, #Costs, #Queries,
                     #IO, #Initial, #Workloads;

DECLARE @MatchedFF int =
(
  SELECT CASE fill_factor WHEN 0 THEN 100 ELSE fill_factor END
    FROM sys.indexes
   WHERE [object_id] = OBJECT_ID(N'dbo.IDL_Matched')
     AND index_id = 1
);

IF @MatchedFF IS NULL OR @Rows < 1000
BEGIN
  THROW 50024, 'Original setup is required.', 1;
END;

DECLARE @Lo int = @Rows / 4,
        @Hi int = @Rows / 4 + @Rows / 10 - 1;

DECLARE @RangeResult bigint =
(
  SELECT SUM(CONVERT(bigint, id))
    FROM dbo.IDL_Seed
   WHERE id BETWEEN @Lo AND @Hi
);

CREATE TABLE #Arms
(
  TableName sysname PRIMARY KEY,
  Treatment varchar(20),
  Baseline  varchar(12)
);

INSERT #Arms VALUES
  (N'IDL_M_None',         'None',         'Fragmented'),
  (N'IDL_M_Stats',        'Stats',        'Fragmented'),
  (N'IDL_M_Reorganize',   'Reorganize',   'Fragmented'),
  (N'IDL_M_RebuildMatch', 'RebuildMatch', 'Fragmented'),
  (N'IDL_M_Rebuild',      'Rebuild100',   'Fragmented'),
  (N'IDL_M_SparseNone',   'SparseNone',   'Sparse'),
  (N'IDL_M_SparseBuild',  'SparseBuild',  'Sparse');

DECLARE @Baseline varchar(12);

CREATE TABLE #Workloads
(
  Workload varchar(20) PRIMARY KEY
);

INSERT #Workloads VALUES ('FullScan'), ('RangeSeek');

DECLARE @BuildArms cursor;

SET @BuildArms = CURSOR FAST_FORWARD FOR
  SELECT TableName, Baseline
    FROM #Arms
   ORDER BY NEWID();

OPEN @BuildArms;
FETCH NEXT FROM @BuildArms INTO @Table, @Baseline;

WHILE @@FETCH_STATUS = 0
BEGIN
  SET @sql = N'CREATE TABLE dbo.' + QUOTENAME(@Table) + N'
  (
    id int NOT NULL PRIMARY KEY CLUSTERED
      WITH (FILLFACTOR = 100),
    filler char(200) NOT NULL
  );';

  EXEC sys.sp_executesql @sql;

  IF @Baseline = 'Sparse'
  BEGIN
    SET @sql = N'INSERT dbo.' + QUOTENAME(@Table) + N'(id, filler)
      SELECT id, filler FROM dbo.IDL_Seed OPTION (MAXDOP 1);

    ALTER INDEX ALL ON dbo.' + QUOTENAME(@Table) + N' REBUILD
      WITH (FILLFACTOR = 50, MAXDOP = 1, DATA_COMPRESSION = NONE);';

    EXEC sys.sp_executesql @sql;
  END;

  SET @Pass = 0;

  WHILE @Baseline = 'Fragmented' AND @Pass < @Passes
  BEGIN
    SET @sql = N'INSERT dbo.' + QUOTENAME(@Table) + N'(id, filler)
      SELECT id, filler
        FROM dbo.IDL_Seed
       WHERE id % @Passes = @Pass
      OPTION (MAXDOP 1);';

    EXEC sys.sp_executesql @sql,
      N'@Passes int, @Pass int', @Passes, @Pass;

    SET @Pass += 1;
  END;

  SET @sql = N'UPDATE STATISTICS dbo.' + QUOTENAME(@Table)
    + N' WITH FULLSCAN;';

  EXEC sys.sp_executesql @sql;

  FETCH NEXT FROM @BuildArms INTO @Table, @Baseline;
END;

CLOSE @BuildArms;
DEALLOCATE @BuildArms;

/* Check all baseline layouts before performing any treatment. */

SELECT a.Treatment,
       a.Baseline,
       ips.page_count,
       ips.record_count,
       Density = CONVERT(decimal(19,4),
                 ips.avg_page_space_used_in_percent),
       Fragmentation = CONVERT(decimal(19,4),
                       ips.avg_fragmentation_in_percent),
       ips.index_depth
  INTO #Initial
  FROM #Arms AS a
 CROSS APPLY sys.dm_db_index_physical_stats
 (
   DB_ID(), OBJECT_ID(N'dbo.' + QUOTENAME(a.TableName)),
   1, 1, 'DETAILED'
 ) AS ips
 WHERE ips.index_level = 0
   AND ips.alloc_unit_type_desc = N'IN_ROW_DATA';

SELECT * FROM #Initial ORDER BY Baseline, Treatment;

IF (SELECT COUNT(*) FROM #Initial) <> 7 OR EXISTS
(
  SELECT 1 FROM #Initial
   WHERE record_count <> @Rows
      OR (Baseline = 'Fragmented' AND Fragmentation < 60)
      OR (Baseline = 'Sparse' AND
          (Fragmentation > 10 OR Density NOT BETWEEN 45 AND 55))
)
OR EXISTS
(
  SELECT Baseline FROM #Initial
   GROUP BY Baseline
  HAVING MAX(Density) - MIN(Density) > 3
      OR MAX(Fragmentation) - MIN(Fragmentation) > 5
      OR MAX(page_count) * 1.0 / NULLIF(MIN(page_count), 0) > 1.05
      OR MAX(index_depth) <> MIN(index_depth)
)
BEGIN
  DECLARE @GateError nvarchar(2048) =
    N'Baseline quality gate failed. Review #Initial before continuing.';

  THROW 50025, @GateError, 1;
END;

CREATE TABLE #Physical
(
  Treatment        varchar(20),
  Phase            varchar(6),
  PageCount        bigint,
  RecordCount      bigint,
  Density          decimal(19,4),
  Fragmentation    decimal(19,4),
  AvgFragmentPages decimal(19,4),
  [FillFactor]     int,
  Depth            int,
  StatsLastUpdated datetime2(7),
  StatsRowsSampled bigint
);

CREATE TABLE #Costs
(
  Treatment                varchar(20),
  ElapsedMS                decimal(19,3),
  CPUms                    bigint,
  DataReadBytes            bigint,
  DataWriteBytes           bigint,
  LogWriteBytes            bigint,
  TempdbWriteBytes         bigint,
  LogWriteOps              bigint,
  DataWriteOps             bigint,
  CheckpointDataWriteBytes bigint
);

CREATE TABLE #Queries
(
  Treatment         varchar(20),
  Phase             varchar(6),
  Workload          varchar(20),
  CacheMode         varchar(4),
  Trial             int,
  [Result]          bigint,
  LogicalReads      bigint,
  PhysicalReads     bigint,
  CPUus             bigint,
  ElapsedUs         bigint,
  DataFileReadOps   bigint,
  DataFileReadBytes bigint,
  PlanHash          binary(8),
  Valid             bit
);

CREATE TABLE #IO
(
  Phase         int,
  [database_id] int,
  file_id       int,
  FileType      tinyint,
  ReadBytes     bigint,
  WriteBytes    bigint,
  Writes        bigint
);

DECLARE @Phase      varchar(6),
        @PassNo     int,
        @Stmt       nvarchar(max),
        @Tag        nvarchar(36) = CONVERT(nvarchar(36), NEWID()),
        @N0         bigint,
        @N1         bigint,
        @L0         bigint,
        @L1         bigint,
        @P0         bigint,
        @P1         bigint,
        @C0         bigint,
        @C1         bigint,
        @E0         bigint,
        @E1         bigint,
        @Prime      bigint,
        @Count0     int,
        @Count1     int,
        @Valid      bit,
        @Workload   varchar(20),
        @Cold       bit,
        @Expected   bigint,
        @Plan0      binary(8),
        @Plan1      binary(8),
        @ReadOps0   bigint,
        @ReadOps1   bigint,
        @ReadBytes0 bigint,
        @ReadBytes1 bigint,
        @MaintCPU0  bigint,
        @MaintCPU1  bigint;

DECLARE @Params nvarchar(200) =
  N'@Lo int, @Hi int, @Result bigint OUTPUT';

/*
  Warm and optional cold read workloads before and after each
  independent treatment. Same query shape and data; no result
  streaming. All reads are from the CI.
*/

DECLARE @Treatments cursor,
        @WorkloadTests cursor;

SET @Treatments = CURSOR FAST_FORWARD FOR
  SELECT TableName, Treatment
    FROM #Arms
   ORDER BY NEWID();

OPEN @Treatments;
FETCH NEXT FROM @Treatments INTO @Table, @Action;

WHILE @@FETCH_STATUS = 0
BEGIN
  SET @ObjectID = OBJECT_ID(N'dbo.' + QUOTENAME(@Table));
  SET @PassNo = 0;

  WHILE @PassNo <= 1
  BEGIN
    SET @Phase = CASE @PassNo WHEN 0 THEN 'Before' ELSE 'After' END;

    INSERT #Physical
      SELECT @Action,
             @Phase,
             ips.page_count,
             ips.record_count,
             ips.avg_page_space_used_in_percent,
             ips.avg_fragmentation_in_percent,
             ips.avg_fragment_size_in_pages,
             i.fill_factor,
             ips.index_depth,
             sp.last_updated,
             sp.rows_sampled
        FROM sys.dm_db_index_physical_stats
             (DB_ID(), @ObjectID, 1, 1, 'DETAILED') AS ips
       INNER JOIN sys.indexes AS i
          ON i.[object_id] = @ObjectID
         AND i.index_id = 1
       OUTER APPLY sys.dm_db_stats_properties(@ObjectID, 1) AS sp
       WHERE ips.index_level = 0
         AND ips.alloc_unit_type_desc = N'IN_ROW_DATA';

    SET @Run = 1;

    WHILE @Run <= @Trials
    BEGIN
      SET @WorkloadTests = CURSOR FAST_FORWARD FOR
        SELECT w.Workload, c.Cold
          FROM #Workloads AS w
         CROSS JOIN (VALUES (0),(1)) AS c(Cold)
         WHERE c.Cold <= @RunCold
         ORDER BY NEWID();

      OPEN @WorkloadTests;
      FETCH NEXT FROM @WorkloadTests INTO @Workload, @Cold;

      WHILE @@FETCH_STATUS = 0
      BEGIN
        SET @Expected = CASE @Workload
          WHEN 'FullScan' THEN @Rows ELSE @RangeResult END;

        SET @Stmt = N'/* IDL-maint:' + @Tag + N':' + @Phase + N':'
          + CONVERT(nvarchar(10), @Run) + N':'
          + CONVERT(nvarchar(1), @Cold) + N' */ '
          + CASE @Workload
            WHEN 'FullScan' THEN N'SELECT @Result = COUNT_BIG(*)
              FROM dbo.' + QUOTENAME(@Table) + N' WITH (INDEX(1))'
            ELSE N'SELECT @Result = SUM(CONVERT(bigint, id))
              FROM dbo.' + QUOTENAME(@Table)
              + N' WITH (INDEX(1), FORCESEEK)
              WHERE id BETWEEN @Lo AND @Hi' END
          + N' OPTION (MAXDOP 1,
              USE HINT(''DISALLOW_BATCH_MODE''));';

        EXEC sys.sp_executesql @Stmt, @Params,
          @Lo, @Hi, @Prime OUTPUT;

        SELECT @N0     = SUM(q.execution_count),
               @L0     = SUM(q.total_logical_reads),
               @P0     = SUM(q.total_physical_reads),
               @C0     = SUM(q.total_worker_time),
               @E0     = SUM(q.total_elapsed_time),
               @Count0 = COUNT(*),
               @Plan0  = CONVERT(binary(8), MAX
                 (CONVERT(varchar(18), q.query_plan_hash, 1)), 1)
          FROM sys.dm_exec_query_stats AS q
         CROSS APPLY sys.dm_exec_sql_text(q.sql_handle) AS st
         WHERE RIGHT(RTRIM(st.[text]), LEN(@Stmt)) = @Stmt;

        IF @Cold = 1
        BEGIN
          CHECKPOINT;
          DBCC DROPCLEANBUFFERS WITH NO_INFOMSGS;
        END;

        SELECT @ReadOps0   = SUM(v.num_of_reads),
               @ReadBytes0 = SUM(v.num_of_bytes_read)
          FROM sys.dm_io_virtual_file_stats(DB_ID(), NULL) AS v
         INNER JOIN sys.database_files AS f
            ON f.file_id = v.file_id
         WHERE f.[type] = 0;

        EXEC sys.sp_executesql @Stmt, @Params,
          @Lo, @Hi, @Result OUTPUT;

        SELECT @ReadOps1   = SUM(v.num_of_reads),
               @ReadBytes1 = SUM(v.num_of_bytes_read)
          FROM sys.dm_io_virtual_file_stats(DB_ID(), NULL) AS v
         INNER JOIN sys.database_files AS f
            ON f.file_id = v.file_id
         WHERE f.[type] = 0;

        SELECT @N1     = SUM(q.execution_count),
               @L1     = SUM(q.total_logical_reads),
               @P1     = SUM(q.total_physical_reads),
               @C1     = SUM(q.total_worker_time),
               @E1     = SUM(q.total_elapsed_time),
               @Count1 = COUNT(*),
               @Plan1  = CONVERT(binary(8), MAX
                 (CONVERT(varchar(18), q.query_plan_hash, 1)), 1)
          FROM sys.dm_exec_query_stats AS q
         CROSS APPLY sys.dm_exec_sql_text(q.sql_handle) AS st
         WHERE RIGHT(RTRIM(st.[text]), LEN(@Stmt)) = @Stmt;

        SET @Valid = CASE
          WHEN @Count0 = 1 AND @Count1 = 1
           AND @N0 = 1 AND @N1 = 2 AND @Plan0 = @Plan1
           AND @Result = @Prime AND @Result = @Expected
           AND @L1 >= @L0 AND @P1 >= @P0
           AND @C1 >= @C0 AND @E1 >= @E0
           AND @ReadOps1 >= @ReadOps0
           AND @ReadBytes1 >= @ReadBytes0
           AND ((@Cold = 0 AND @P1 = @P0
                 AND @ReadOps1 = @ReadOps0)
                 OR (@Cold = 1 AND @P1 > @P0))
          THEN 1 ELSE 0 END;

        INSERT #Queries
          SELECT @Action,
                 @Phase,
                 @Workload,
                 CASE @Cold WHEN 1 THEN 'Cold' ELSE 'Warm' END,
                 @Run,
                 @Result,
                 CASE @Valid WHEN 1 THEN @L1 - @L0 END,
                 CASE @Valid WHEN 1 THEN @P1 - @P0 END,
                 CASE @Valid WHEN 1 THEN @C1 - @C0 END,
                 CASE @Valid WHEN 1 THEN @E1 - @E0 END,
                 @ReadOps1 - @ReadOps0,
                 @ReadBytes1 - @ReadBytes0,
                 @Plan1,
                 @Valid;

        FETCH NEXT FROM @WorkloadTests INTO @Workload, @Cold;
      END;

      CLOSE @WorkloadTests;
      DEALLOCATE @WorkloadTests;

      SET @Run += 1;
    END;

    IF @PassNo = 0
    BEGIN
      /*
        Prime the entire target index before each maintenance action,
        so maintenance starts with comparable warm source pages.
      */

      SET @Stmt = N'SELECT @Result = COUNT_BIG(*)
        FROM dbo.' + QUOTENAME(@Table) + N' WITH (INDEX(1))
        OPTION (MAXDOP 1, USE HINT(''DISALLOW_BATCH_MODE''));';

      EXEC sys.sp_executesql @Stmt,
        N'@Result bigint OUTPUT', @Prime OUTPUT;

      /* Flush dirty lab pages from setup before measurement. */

      CHECKPOINT;
      TRUNCATE TABLE #IO;

      INSERT #IO
        SELECT 0,
               v.[database_id],
               v.file_id,
               f.[type],
               v.num_of_bytes_read,
               v.num_of_bytes_written,
               v.num_of_writes
          FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS v
         INNER JOIN sys.master_files AS f
            ON f.[database_id] = v.[database_id]
           AND f.file_id = v.file_id
         WHERE v.[database_id] IN (DB_ID(), 2);

      SET @sql = CASE @Action
        WHEN 'Stats' THEN N'UPDATE STATISTICS dbo.'
          + QUOTENAME(@Table) + N' WITH FULLSCAN;'
        WHEN 'Reorganize' THEN N'ALTER INDEX ALL ON dbo.'
          + QUOTENAME(@Table) + N' REORGANIZE
            WITH (LOB_COMPACTION = OFF);'
        WHEN 'RebuildMatch' THEN N'ALTER INDEX ALL ON dbo.'
          + QUOTENAME(@Table) + N' REBUILD
            WITH (MAXDOP = 1, FILLFACTOR = '
            + CONVERT(nvarchar(3), @MatchedFF) + N', ONLINE = OFF,
            SORT_IN_TEMPDB = OFF, DATA_COMPRESSION = NONE);'
        WHEN 'SparseBuild' THEN N'ALTER INDEX ALL ON dbo.'
          + QUOTENAME(@Table) + N' REBUILD
            WITH (MAXDOP = 1, FILLFACTOR = 100, ONLINE = OFF,
            SORT_IN_TEMPDB = OFF, DATA_COMPRESSION = NONE);'
        WHEN 'Rebuild100' THEN N'ALTER INDEX ALL ON dbo.'
          + QUOTENAME(@Table) + N' REBUILD
            WITH (MAXDOP = 1, FILLFACTOR = 100, ONLINE = OFF,
            SORT_IN_TEMPDB = OFF, DATA_COMPRESSION = NONE);'
        ELSE N'-- no maintenance' END;

      SELECT @MaintCPU0 = cpu_time
        FROM sys.dm_exec_requests
       WHERE session_id = @@SPID;

      SET @Before = SYSUTCDATETIME();
      EXEC sys.sp_executesql @sql;
      SET @After = SYSUTCDATETIME();

      SELECT @MaintCPU1 = cpu_time
        FROM sys.dm_exec_requests
       WHERE session_id = @@SPID;

      INSERT #IO
        SELECT 1,
               v.[database_id],
               v.file_id,
               f.[type],
               v.num_of_bytes_read,
               v.num_of_bytes_written,
               v.num_of_writes
          FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS v
         INNER JOIN sys.master_files AS f
            ON f.[database_id] = v.[database_id]
           AND f.file_id = v.file_id
         WHERE v.[database_id] IN (DB_ID(), 2);

      CHECKPOINT;

      INSERT #IO
        SELECT 2,
               v.[database_id],
               v.file_id,
               f.[type],
               v.num_of_bytes_read,
               v.num_of_bytes_written,
               v.num_of_writes
          FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS v
         INNER JOIN sys.master_files AS f
            ON f.[database_id] = v.[database_id]
           AND f.file_id = v.file_id
         WHERE v.[database_id] IN (DB_ID(), 2);

      INSERT #Costs
        SELECT @Action,
               DATEDIFF_BIG(MICROSECOND, @Before, @After) / 1000.0,
               @MaintCPU1 - @MaintCPU0,
               SUM(CASE WHEN a.[database_id] = DB_ID()
                         AND a.FileType = 0
                 THEN b.ReadBytes - a.ReadBytes ELSE 0 END),
               SUM(CASE WHEN a.[database_id] = DB_ID()
                         AND a.FileType = 0
                 THEN b.WriteBytes - a.WriteBytes ELSE 0 END),
               SUM(CASE WHEN a.[database_id] = DB_ID()
                         AND a.FileType = 1
                 THEN b.WriteBytes - a.WriteBytes ELSE 0 END),
               SUM(CASE WHEN a.[database_id] = 2
                 THEN b.WriteBytes - a.WriteBytes ELSE 0 END),
               SUM(CASE WHEN a.[database_id] = DB_ID()
                         AND a.FileType = 1
                 THEN b.Writes - a.Writes ELSE 0 END),
               SUM(CASE WHEN a.[database_id] = DB_ID()
                         AND a.FileType = 0
                 THEN b.Writes - a.Writes ELSE 0 END),
               SUM(CASE WHEN a.[database_id] = DB_ID()
                         AND a.FileType = 0
                 THEN c.WriteBytes - b.WriteBytes ELSE 0 END)
          FROM #IO AS a
         INNER JOIN #IO AS b
            ON b.[database_id] = a.[database_id]
           AND b.file_id = a.file_id
           AND b.Phase = 1
         INNER JOIN #IO AS c
            ON c.[database_id] = a.[database_id]
           AND c.file_id = a.file_id
           AND c.Phase = 2
         WHERE a.Phase = 0;
    END;

    SET @PassNo += 1;
  END;

  FETCH NEXT FROM @Treatments INTO @Table, @Action;
END;

CLOSE @Treatments;
DEALLOCATE @Treatments;

SELECT * FROM #Physical ORDER BY Treatment, Phase DESC;

SELECT Treatment,
       ElapsedMS,
       CPUms,
       DataReadMiB = DataReadBytes / 1048576.0,
       DataWriteMiB = DataWriteBytes / 1048576.0,
       CheckpointDataWriteMiB = CheckpointDataWriteBytes / 1048576.0,
       TotalDataWriteMiB =
         (DataWriteBytes + CheckpointDataWriteBytes) / 1048576.0,
       OperationLogWriteMiB = LogWriteBytes / 1048576.0,
       OperationTempdbWriteMiB = TempdbWriteBytes / 1048576.0,
       LogWriteOps,
       DataWriteOps
  FROM #Costs
 ORDER BY Treatment;

SELECT Treatment,
       Phase,
       Workload,
       CacheMode,
       Samples = COUNT(*),
       InvalidTrials = SUM(CASE WHEN Valid = 0 THEN 1 ELSE 0 END)
  FROM #Queries
 GROUP BY Treatment, Phase, Workload, CacheMode;

SELECT * FROM #Queries
 ORDER BY Treatment, Phase DESC, Workload, CacheMode, Trial;

SELECT DISTINCT Treatment,
       Phase,
       Workload,
       CacheMode,
       Samples = COUNT(*) OVER
         (PARTITION BY Treatment, Phase, Workload, CacheMode),
       MedianLogicalReads = CONVERT(decimal(19,4),
         PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY LogicalReads)
         OVER (PARTITION BY Treatment, Phase, Workload, CacheMode)),
       MedianPhysicalReads = CONVERT(decimal(19,4),
         PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY PhysicalReads)
         OVER (PARTITION BY Treatment, Phase, Workload, CacheMode)),
       MedianDataFileReadOps = CONVERT(decimal(19,4),
         PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY DataFileReadOps)
         OVER (PARTITION BY Treatment, Phase, Workload, CacheMode)),
       MedianDataFileReadMiB = CONVERT(decimal(19,4),
         PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY DataFileReadBytes)
         OVER (PARTITION BY Treatment, Phase, Workload, CacheMode)
         / 1048576.0),
       MedianCPUms = CONVERT(decimal(19,4),
         PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY CPUus)
         OVER (PARTITION BY Treatment, Phase, Workload, CacheMode)
         / 1000.0),
       MedianElapsedMS = CONVERT(decimal(19,4),
         PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY ElapsedUs)
         OVER (PARTITION BY Treatment, Phase, Workload, CacheMode)
         / 1000.0),
       MinElapsedMS = MIN(ElapsedUs)
         OVER (PARTITION BY Treatment, Phase, Workload, CacheMode)
         / 1000.0,
       MaxElapsedMS = MAX(ElapsedUs)
         OVER (PARTITION BY Treatment, Phase, Workload, CacheMode)
         / 1000.0
  FROM #Queries
 WHERE Valid = 1
 ORDER BY Treatment, Phase, Workload, CacheMode;

/*
  Compare each arm to its own baseline. Check post-rebuild density
  for RebuildMatch.

  File I/O is database/instance scoped; tempdb attribution is
  approximate. Log writes are not exact bytes of log records generated.

  Maintenance costs are one observation per treatment, not medians.
*/