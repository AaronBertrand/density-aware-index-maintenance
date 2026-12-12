/* 04-fill-factor.sql 

  Dedicated lab only. Run as a single batch in one connection, with
  actual plan collection and STATISTICS IO/TIME off. Requires server
  XE permissions and DMV visibility (sysadmin is simplest on this
  disposable lab).

  Recreates ONLY the six dbo.IDL_FF_* tables explicitly named below.
  Does not drop the database, modify the seed, or flush the buffer
  pool. Three repetitions; 500K initial rows, ten committed 10K-row
  INSERT batches. Warm full scans at baseline and each checkpoint,
  three measured samples.

  All write timings include XE instrumentation and transaction commit.
  LOP_DELETE_SPLIT counts row-moving split log events for the target
  B-tree. Default: count all B-tree levels (original three-repetition
  experiment). Set @LeafOnly = 1 for the separate clustered-leaf
  validation run.

  NetNewLeafPages is measured from physical snapshots, not the
  unreliable leaf_allocation_count observed in this lab.
*/
USE IndexDensityLab;
GO
SET NOCOUNT ON;
SET XACT_ABORT ON;
SET IMPLICIT_TRANSACTIONS OFF;
SET STATISTICS IO OFF;
SET STATISTICS TIME OFF;

/*
  Primary experiment: three independent repetitions, with three
  measured scans at each checkpoint. Count row-moving split events at
  all levels of the B-tree. These are the results used in the charts.
*/

DECLARE @Repetitions int = 3,
        @ReadTrials  int = 3,
        @SeedRows    int = 500000,
        @BatchRows   int = 10000,
        @Batches     int = 10,
        @LeafOnly    bit = 0;

/*
  Optional validation experiment: comment out the declarations above
  and uncomment these. Repeat the same insert workloads once,
  restricting split events to the clustered index leaf level. This
  distinguishes row-moving leaf splits from splits at non-leaf levels.
  Do not combine these timings with those from the primary experiment.

  DECLARE @Repetitions int = 1,
          @ReadTrials  int = 1,
          @SeedRows    int = 500000,
          @BatchRows   int = 10000,
          @Batches     int = 10,
          @LeafOnly    bit = 1;
*/

IF DB_NAME() <> N'IndexDensityLab' OR @@TRANCOUNT <> 0
BEGIN;
  DECLARE @Error50100 nvarchar(2048) =
    N'Use the dedicated IndexDensityLab database, without an open '
    + N'transaction.';

  THROW 50100, @Error50100, 1;
END;

IF @Repetitions NOT BETWEEN 1 AND 10 OR @ReadTrials NOT BETWEEN 1 AND 10
  THROW 50101, 'Repetitions and ReadTrials must be 1-10.', 1;

IF OBJECT_ID(N'dbo.IDL_Seed', N'U') IS NULL
  THROW 50102, 'The original IDL_Seed table is required.', 1;

IF NOT EXISTS
(
  SELECT 1 FROM sys.databases
   WHERE [database_id] = DB_ID()
     AND recovery_model_desc = N'FULL'
     AND delayed_durability_desc <> N'FORCED'
)
BEGIN;
  DECLARE @Error50103 nvarchar(2048) =
    N'Use FULL recovery and do not force delayed durability in this '
    + N'lab.';

  THROW 50103, @Error50103, 1;
END;

IF NOT EXISTS
(
  SELECT 1 FROM dbo.IDL_Seed
  HAVING COUNT_BIG(*) = @SeedRows
     AND MIN(id) = 1 AND MAX(id) = @SeedRows
     AND COUNT_BIG(DISTINCT id) = @SeedRows
)
BEGIN;
  DECLARE @Error50104 nvarchar(2048) =
    N'Expected the original 500,000 distinct seed keys 1 through '
    + N'500,000.';

  THROW 50104, @Error50104, 1;
END;

/*
  Resolve the operation directly by map name, rather than relying on
  the event-column package/type metadata join. Do not hard-code map
  keys.
*/

DECLARE @SplitOp int, @LeafContext int;

SELECT @SplitOp = MIN(map_key)
  FROM sys.dm_xe_map_values
 WHERE [name] = N'log_op' AND map_value = N'LOP_DELETE_SPLIT'
HAVING MIN(map_key) = MAX(map_key);

IF @SplitOp IS NULL
BEGIN;
  SELECT [name], map_key, map_value, object_package_guid
    FROM sys.dm_xe_map_values
   WHERE [name] IN (N'log_op', N'log_context')
      OR map_value LIKE N'%DELETE_SPLIT%'
   ORDER BY [name], map_key;
  DECLARE @Error50105 nvarchar(2048) =
      N'Cannot resolve LOP_DELETE_SPLIT in the log_op map.';
  THROW 50105, @Error50105, 1;
END;

/*
  Apply the context predicate only for the leaf-level validation run.
*/

IF @LeafOnly = 1 AND EXISTS
(
  SELECT 1
    FROM sys.dm_xe_object_columns AS c
   INNER JOIN sys.dm_xe_packages AS p
       ON p.guid = c.object_package_guid
   WHERE p.[name] = N'sqlserver' AND c.[object_name] =
     N'transaction_log'
     AND c.[name] = N'context' AND c.type_name = N'log_context'
)
BEGIN;
  SELECT @LeafContext = MIN(map_key)
    FROM sys.dm_xe_map_values
   WHERE [name] = N'log_context' AND map_value IN (N'CLUSTERED',
     N'LCX_CLUSTERED')
  HAVING MIN(map_key) = MAX(map_key);
END;

IF @LeafOnly = 1 AND @LeafContext IS NULL
BEGIN;
  DECLARE @Error50118 nvarchar(2048) =
    N'Requested clustered leaf context could not be resolved.';

  THROW 50118, @Error50118, 1;
END;

DROP TABLE IF EXISTS #FFCases, #FFIncoming, #FFLayout,
                     #FFWrites, #FFReads, #FFWriteResults;

CREATE TABLE #FFCases
(
  TableName    sysname NOT NULL,
  [Pattern]    varchar(12) NOT NULL,
  [FillFactor] int NOT NULL
);

INSERT #FFCases VALUES
  (N'IDL_FF_A100', 'Append',      100),
  (N'IDL_FF_A090', 'Append',       90),
  (N'IDL_FF_A080', 'Append',       80),
  (N'IDL_FF_I100', 'Interleaved', 100),
  (N'IDL_FF_I090', 'Interleaved',  90),
  (N'IDL_FF_I080', 'Interleaved',  80);

/*
  All base keys are even. The interleaved inserts fill distinct odd
  gaps across the original key range. The append inserts use increasing
  ranges beyond the largest original key. Both workloads use identical
  payloads. A fixed hash permutation makes the batch membership
  reproducible.
*/

CREATE TABLE #FFIncoming
(
  Seq          int NOT NULL,
  AppendId     int NOT NULL,
  InterleaveId int NOT NULL,
  filler       char(200) NOT NULL,
  INDEX CX_FFIncoming CLUSTERED(seq)
);

;WITH s AS
(
  SELECT TOP (@BatchRows * @Batches) id, filler,
         h = HASHBYTES('SHA2_256', CONVERT(binary(4), id))
    FROM dbo.IDL_Seed
   ORDER BY HASHBYTES('SHA2_256', CONVERT(binary(4), id)), id
), n AS
(
  SELECT id, filler, Seq = CONVERT(int,
         ROW_NUMBER() OVER (ORDER BY h, id))
    FROM s
)
INSERT #FFIncoming(Seq, AppendId, InterleaveId, filler)
SELECT Seq, 2 * @SeedRows + Seq, 2 * id - 1, filler
  FROM n OPTION (MAXDOP 1);

IF @@ROWCOUNT <> @BatchRows * @Batches
  THROW 50106, 'Unexpected incoming row count.', 1;

CREATE TABLE #FFLayout
(
  Repetition       int NOT NULL,
  [Pattern]        varchar(12) NOT NULL,
  [FillFactor]     int NOT NULL,
  [Step]           int NOT NULL,
  RowsAdded        int NOT NULL,
  [RecordCount]    bigint NOT NULL,
  PageCount        bigint NOT NULL,
  Density          decimal(19,4) NOT NULL,
  Fragmentation    decimal(19,4) NOT NULL,
  AvgFragmentPages decimal(19,4) NOT NULL,
  Depth            int NOT NULL
);

CREATE TABLE #FFWrites
(
  Repetition                      int NOT NULL,
  [Pattern]                       varchar(12) NOT NULL,
  [FillFactor]                    int NOT NULL,
  [Step]                          int NOT NULL,
  RowsAdded                       int NOT NULL,
  InsertedRows                    int NOT NULL,
  ElapsedMS                       decimal(19,3) NOT NULL,
  CPUms                           bigint NOT NULL,
  NonleafAllocations              bigint NOT NULL,
  DeleteSplitEvents               bigint NOT NULL,
  TransactionLogBytesBeforeCommit bigint NOT NULL,
  LogFileWriteBytes               bigint NOT NULL,
  LogFileWriteOps                 bigint NOT NULL,
  DataFileReadBytes               bigint NOT NULL,
  DataFileWriteBytes              bigint NOT NULL,
  LogGrowthMiB                    decimal(19,3) NOT NULL
);

CREATE TABLE #FFReads
(
  Repetition      int NOT NULL,
  [Pattern]       varchar(12) NOT NULL,
  [FillFactor]    int NOT NULL,
  [Step]          int NOT NULL,
  RowsAdded       int NOT NULL,
  Trial           int NOT NULL,
  [Result]        bigint NULL,
  LogicalReads    bigint NULL,
  PhysicalReads   bigint NULL,
  CPUus           bigint NULL,
  ElapsedUs       bigint NULL,
  DataFileReadOps bigint NULL,
  PlanHash        binary(8) NULL,
  Valid           bit NOT NULL
);

SELECT ServerName = @@SERVERNAME,
       [Version] = @@VERSION,
       d.[compatibility_level],
       d.recovery_model_desc,
       d.delayed_durability_desc,
       d.is_accelerated_database_recovery_on,
       d.is_read_committed_snapshot_on,
       Repetitions = @Repetitions,
       ReadTrials  = @ReadTrials,
       InitialRows = @SeedRows,
       BatchRows   = @BatchRows,
       [Batches]   = @Batches,
       SplitOperationMapKey = @SplitOp,
       ClusteredLeafContextMapKey = @LeafContext,
       LeafContextFilterApplied = CONVERT(bit, CASE
         WHEN @LeafContext IS NULL THEN 0 ELSE 1 END),
       SplitEventScope = CASE
         WHEN @LeafContext IS NULL THEN N'All B-tree levels'
         ELSE N'Clustered leaf' END
  FROM sys.databases AS d
 WHERE d.[database_id] = DB_ID();

DECLARE @Rep        int = 1,
        @Table      sysname,
        @Pattern    varchar(12),
        @FF         int,
        @Object     nvarchar(300),
        @ObjId      int,
        @AU         bigint,
        @Step       int,
        @Added      int,
        @sql        nvarchar(max),
        @InsertSQL  nvarchar(max),
        @ScanSQL    nvarchar(max),
        @RunTag     nvarchar(36) = CONVERT(nvarchar(36), NEWID()),
        @XEName     sysname =
          N'IDL_FF_' + REPLACE(CONVERT(nvarchar(36), NEWID()),
                               N'-', N''),
        @XECreate   nvarchar(max),
        @XEStart    nvarchar(max),
        @XEDrop     nvarchar(max),
        @XE         xml,
        @Dropped    bigint,
        @Splits0    bigint,
        @Splits1    bigint,
        @SplitsPrev bigint,
        @Nonleaf0   bigint,
        @Nonleaf1   bigint,
        @Log0       bigint,
        @Log1       bigint,
        @LogOps0    bigint,
        @LogOps1    bigint,
        @DataR0     bigint,
        @DataR1     bigint,
        @DataW0     bigint,
        @DataW1     bigint,
        @LogSize0   bigint,
        @LogSize1   bigint,
        @LogUsed    bigint,
        @Start      datetime2(7),
        @Elapsed    decimal(19,3),
        @CPU0       bigint,
        @CPU1       bigint,
        @Inserted   int,
        @Lo         int,
        @Hi         int,
        @Rows       bigint,
        @Pages      bigint,
        @Density    decimal(19,4),
        @Frag       decimal(19,4),
        @AvgFrag    decimal(19,4),
        @Depth      int,
        @Trial      int,
        @Result     bigint,
        @Exec0      bigint,
        @Exec1      bigint,
        @LR0        bigint,
        @LR1        bigint,
        @PR0        bigint,
        @PR1        bigint,
        @Worker0    bigint,
        @Worker1    bigint,
        @Time0      bigint,
        @Time1      bigint,
        @Plan0      binary(8),
        @Plan1      binary(8),
        @Handle0    varbinary(64),
        @Handle1    varbinary(64),
        @Plans0     int,
        @Plans1     int,
        @ReadOps0   bigint,
        @ReadOps1   bigint,
        @Valid      bit,
        @Message    nvarchar(2048);

DECLARE @FFCases cursor;

SELECT @XEStart = N'ALTER EVENT SESSION ' + QUOTENAME(@XEName)
                + N' ON SERVER STATE = START;',
       @XEDrop  = N'DROP EVENT SESSION ' + QUOTENAME(@XEName)
                + N' ON SERVER;',
       @Message = N'Lab XE session: %s '
                + N'(drop manually if the batch is cancelled).';

RAISERROR(@Message, 0, 1, @XEName) WITH NOWAIT;

BEGIN TRY
  WHILE @Rep <= @Repetitions
  BEGIN;
    -- Recreate each arm independently, in random order. The last six
    -- remain.
    SET @FFCases = CURSOR FAST_FORWARD FOR
      SELECT TableName, [Pattern], [FillFactor]
        FROM #FFCases
       ORDER BY NEWID();

    OPEN @FFCases;

    FETCH NEXT FROM @FFCases INTO @Table, @Pattern, @FF;
    WHILE @@FETCH_STATUS = 0
    BEGIN
      SET @Message = CONCAT(N'Repetition ', @Rep, N' / ', @Repetitions,
        N': ', @Table);

      RAISERROR(N'%s', 0, 1, @Message) WITH NOWAIT;

      SET @Object = N'dbo.' + QUOTENAME(@Table);
      
      SET @sql = N'DROP TABLE IF EXISTS ' + @Object + N';
        CREATE TABLE ' + @Object + N'
        (
          id int NOT NULL PRIMARY KEY CLUSTERED,
          filler char(200) NOT NULL
        );

        INSERT ' + @Object + N'(id, filler)
        SELECT 2 * id, filler FROM dbo.IDL_Seed OPTION (MAXDOP 1);

        ALTER INDEX ALL ON ' + @Object + N' REBUILD WITH
        (
          FILLFACTOR = ' + CONVERT(nvarchar(3), @FF) + N',
          MAXDOP = 1, ONLINE = OFF, SORT_IN_TEMPDB = OFF,
          DATA_COMPRESSION = NONE
        );';

      EXEC sys.sp_executesql @sql;

      SET @ObjId = OBJECT_ID(@Object, N'U');

      IF @ObjId IS NULL THROW 50107, 'Could not resolve test table.', 1;
      CHECKPOINT;

      /*
        One target B-tree, one session, one database, optional leaf
        context. Histogram groups by allocation unit; read only the
        target table bucket. No .xel files; querying target DMV forces
        dispatch. Validate against late arrivals between batches and
        after the final scan.

      */

      SET @AU = NULL;

      SELECT @AU = au.[allocation_unit_id]
        FROM sys.partitions AS p
       INNER JOIN sys.allocation_units AS au
           ON au.container_id = p.hobt_id AND au.[type] = 1
       WHERE p.[object_id] = @ObjId AND p.index_id = 1 AND
         p.partition_number = 1;

      IF @AU IS NULL
        THROW 50108, 'Could not resolve in-row allocation unit.', 1;

      SET @XECreate = N'CREATE EVENT SESSION '
        + QUOTENAME(@XEName) + N' ON SERVER
        ADD EVENT sqlserver.transaction_log
        (WHERE ([operation] = ('
          + CONVERT(nvarchar(12), @SplitOp) + N')'
          + CASE WHEN @LeafContext IS NULL THEN N'' ELSE
              N' AND [context] = ('
              + CONVERT(nvarchar(12), @LeafContext) + N')' END + N'
          AND [database_id] = ('
          + CONVERT(nvarchar(12), DB_ID()) + N')
          AND [sqlserver].[session_id] = ('
          + CONVERT(nvarchar(12), @@SPID) + N')))
        ADD TARGET package0.histogram
        (
          SET filtering_event_name = N''sqlserver.transaction_log'',
              source_type = (0), source = N''alloc_unit_id'',
              slots = (64)
        )
        WITH (MAX_MEMORY = 4096 KB,
              EVENT_RETENTION_MODE = NO_EVENT_LOSS,
              MAX_DISPATCH_LATENCY = 1 SECONDS, STARTUP_STATE = OFF);';

      EXEC sys.sp_executesql @XECreate;
      EXEC sys.sp_executesql @XEStart;

      SET @InsertSQL = N'INSERT ' + @Object + N'(id, filler)
        SELECT ' + CASE @Pattern WHEN 'Append' THEN N'AppendId'
          ELSE N'InterleaveId' END + N', filler
          FROM #FFIncoming
         WHERE Seq BETWEEN @Lo AND @Hi
        OPTION (MAXDOP 1);
        SET @Inserted = @@ROWCOUNT;';

      SELECT @Step = 0, @SplitsPrev = 0;

      WHILE @Step <= @Batches
      BEGIN;
        SET @Added = @Step * @BatchRows;

        IF @Step > 0
        BEGIN;
          SET @Lo = @Added - @BatchRows + 1;

          SET @Hi = @Added;

          SELECT @Nonleaf0 = NULL, @Nonleaf1 = NULL,
                 @CPU0 = NULL, @CPU1 = NULL, @Inserted = NULL;

          SELECT @Nonleaf0 = nonleaf_allocation_count
            FROM sys.dm_db_index_operational_stats
                 (DB_ID(), @ObjId, 1, 1);

          SET @XE = NULL;

          SELECT @XE = TRY_CONVERT(xml, t.target_data)
            FROM sys.dm_xe_sessions AS s
            INNER JOIN sys.dm_xe_session_targets AS t
              ON t.event_session_address = s.address
           WHERE s.[name] = @XEName AND t.target_name = N'histogram';

          IF @XE IS NULL OR @XE.exist('/HistogramTarget') <> 1
              THROW 50109, 'Cannot read XE histogram before insert.', 1;

          SELECT @Splits0 = COALESCE(SUM(x.n.value('(@count)[1]',
                 'bigint')), 0)
            FROM @XE.nodes('/HistogramTarget/Slot') AS x(n)
           WHERE x.n.value('(value/text())[1]', 'bigint') = @AU;

          IF @Splits0 <> @SplitsPrev
          BEGIN;
            DECLARE @Error50116 nvarchar(2048) =
              N'XE count changed between insert batches; attribution '
              + N'is not reliable.';

            THROW 50116, @Error50116, 1;
          END;

          SELECT @Log0 = SUM(CASE WHEN f.[type] = 1
                   THEN v.num_of_bytes_written ELSE 0 END),
                 @LogOps0 = SUM(CASE WHEN f.[type] = 1
                   THEN v.num_of_writes ELSE 0 END),
                 @DataR0 = SUM(CASE WHEN f.[type] = 0
                   THEN v.num_of_bytes_read ELSE 0 END),
                 @DataW0 = SUM(CASE WHEN f.[type] = 0
                   THEN v.num_of_bytes_written ELSE 0 END),
                 @LogSize0 = SUM(CASE WHEN f.[type] = 1
                   THEN CONVERT(bigint, f.[size]) ELSE 0 END)
            FROM sys.dm_io_virtual_file_stats(DB_ID(), NULL) AS v
           INNER JOIN sys.database_files AS f
               ON f.[file_id] = v.[file_id];

          SELECT @CPU0 = cpu_time
            FROM sys.dm_exec_requests
           WHERE [session_id] = @@SPID
             AND [request_id] = CURRENT_REQUEST_ID();

          SELECT @Start = SYSUTCDATETIME(), @LogUsed = NULL;

          BEGIN TRANSACTION;
            EXEC sys.sp_executesql @InsertSQL,
                 N'@Lo int, @Hi int, @Inserted int OUTPUT',
                 @Lo, @Hi, @Inserted OUTPUT;

            /*
              Log records generated by this transaction, sampled before
              commit.
            */

            SELECT @LogUsed = dt.database_transaction_log_bytes_used
              FROM sys.dm_tran_current_transaction AS ct
             INNER JOIN sys.dm_tran_database_transactions AS dt
                ON dt.[transaction_id] = ct.[transaction_id]
             WHERE dt.[database_id] = DB_ID();

            IF @Inserted IS NULL 
               OR @Inserted <> @BatchRows
               OR @LogUsed IS NULL
            BEGIN;
              DECLARE @Error50110 nvarchar(2048) =
                N'Unexpected insert count or missing transaction log '
                + N'measurement.';

              THROW 50110, @Error50110, 1;
            END;

          COMMIT TRANSACTION WITH (DELAYED_DURABILITY = OFF);

          SET @Elapsed = DATEDIFF_BIG(microsecond, @Start,
            SYSUTCDATETIME()) / 1000.0;

          SELECT @CPU1 = cpu_time
            FROM sys.dm_exec_requests
           WHERE [session_id] = @@SPID
             AND [request_id] = CURRENT_REQUEST_ID();
          SELECT @Log1 = SUM(CASE WHEN f.[type] = 1
                   THEN v.num_of_bytes_written ELSE 0 END),
                 @LogOps1 = SUM(CASE WHEN f.[type] = 1
                   THEN v.num_of_writes ELSE 0 END),
                 @DataR1 = SUM(CASE WHEN f.[type] = 0
                   THEN v.num_of_bytes_read ELSE 0 END),
                 @DataW1 = SUM(CASE WHEN f.[type] = 0
                   THEN v.num_of_bytes_written ELSE 0 END),
                 @LogSize1 = SUM(CASE WHEN f.[type] = 1
                   THEN CONVERT(bigint, f.[size]) ELSE 0 END)
            FROM sys.dm_io_virtual_file_stats(DB_ID(), NULL) AS v
           INNER JOIN sys.database_files AS f
              ON f.[file_id] = v.[file_id];
          SELECT @Nonleaf1 = nonleaf_allocation_count
            FROM sys.dm_db_index_operational_stats
                 (DB_ID(), @ObjId, 1, 1);

          SET @XE = NULL;

          SELECT @XE = TRY_CONVERT(xml, t.target_data),
                 @Dropped = CONVERT(bigint, s.dropped_event_count) 
                            + s.dropped_buffer_count
            FROM sys.dm_xe_sessions AS s
           INNER JOIN sys.dm_xe_session_targets AS t
              ON t.event_session_address = s.address
           WHERE s.[name] = @XEName AND t.target_name = N'histogram';

          IF @XE IS NULL OR @XE.exist('/HistogramTarget') <> 1
             OR @Dropped <> 0
              THROW 50111,
                'Missing XE histogram or dropped XE events.', 1;
                
          SELECT @Splits1 = COALESCE(SUM(x.n.value('(@count)[1]',
                 'bigint')), 0)
            FROM @XE.nodes('/HistogramTarget/Slot') AS x(n)
           WHERE x.n.value('(value/text())[1]', 'bigint') = @AU;

          IF @Nonleaf0 IS NULL OR @Nonleaf1 IS NULL
             OR @Nonleaf1 < @Nonleaf0 OR @Splits1 < @Splits0
             OR @CPU0 IS NULL OR @CPU1 IS NULL OR @CPU1 < @CPU0
             OR @Log1 < @Log0 OR @LogOps1 < @LogOps0
             OR @DataR1 < @DataR0 OR @DataW1 < @DataW0
             OR @LogSize1 < @LogSize0
          BEGIN
            DECLARE @Error50112 nvarchar(2048) =
              N'A measured counter reset or became unavailable.';

            THROW 50112, @Error50112, 1;
          END;

          SET @SplitsPrev = @Splits1;

          INSERT #FFWrites VALUES
            (@Rep, @Pattern, @FF, @Step, @Added, @Inserted, @Elapsed,
              @CPU1 - @CPU0,
             @Nonleaf1 - @Nonleaf0, @Splits1 - @Splits0, @LogUsed,
             @Log1 - @Log0, @LogOps1 - @LogOps0, @DataR1 - @DataR0,
               @DataW1 - @DataW0,
             (@LogSize1 - @LogSize0) / 128.0);
        END;

        /*
          Outside the insert timing window; DETAILED also warms the
          index.
        */

        SELECT @Rows = NULL, @Pages   = NULL, @Density = NULL,
               @Frag = NULL, @AvgFrag = NULL, @Depth   = NULL;

        SELECT @Rows = record_count,
               @Pages = page_count,
               @Density = CONVERT(decimal(19,4),
                          avg_page_space_used_in_percent),
               @Frag = CONVERT(decimal(19,4),
                       avg_fragmentation_in_percent),
               @AvgFrag = CONVERT(decimal(19,4),
                          avg_fragment_size_in_pages),
               @Depth = index_depth
          FROM sys.dm_db_index_physical_stats
               (DB_ID(), @ObjId, 1, 1, 'DETAILED')
         WHERE index_level = 0
           AND alloc_unit_type_desc = N'IN_ROW_DATA';

        IF @Rows <> @SeedRows + @Added OR @Rows IS NULL
            THROW 50113, 'Unexpected leaf record count.', 1;
       
        IF @Step = 0 AND (ABS(@Density - @FF) > 5 OR @Frag > 5)
        BEGIN;
          DECLARE @Error50114 nvarchar(2048) =
            N'Starting density/fragmentation outside experimental '
            + N'tolerance.';

          THROW 50114, @Error50114, 1;
        END;

        INSERT #FFLayout 
        VALUES (@Rep, @Pattern, @FF, @Step, @Added, @Rows,
                @Pages, @Density, @Frag, @AvgFrag, @Depth);

        /*
          Warm full scan. One prime, then three separately measured
          executions. Match the tagged cached statement and require
          same handle/hash/count.
        */
        
        SET @ScanSQL = N'/* IDLFF:' + @RunTag + N':'
          + CONVERT(nvarchar(12), @Rep) + N':' + @Table + N':'
          + CONVERT(nvarchar(12), @Step) + N' */
          SELECT @Result = COUNT_BIG(*) FROM ' + @Object + N'
            WITH (INDEX(1))
          OPTION (MAXDOP 1, USE HINT(''DISALLOW_BATCH_MODE''));';

        EXEC sys.sp_executesql @ScanSQL,  
          N'@Result bigint OUTPUT',
          @Result OUTPUT;

        SET @Trial = 1;

        WHILE @Trial <= @ReadTrials
        BEGIN
          SELECT @Plans0 = COUNT(*),
                 @Exec0 = SUM(q.execution_count),
                 @LR0 = SUM(q.total_logical_reads),
                 @PR0 = SUM(q.total_physical_reads),
                 @Worker0 = SUM(q.total_worker_time),
                 @Time0 = SUM(q.total_elapsed_time),
                 @Plan0 = CONVERT(binary(8),
                   MAX(CONVERT(varchar(18), q.query_plan_hash, 1)), 1),
                 @Handle0 = CONVERT(varbinary(64),
                   MAX(CONVERT(varchar(130), q.plan_handle, 1)), 1)
            FROM sys.dm_exec_query_stats AS q
           CROSS APPLY sys.dm_exec_sql_text(q.sql_handle) AS st
           WHERE RIGHT(RTRIM(st.[text]), LEN(@ScanSQL)) = @ScanSQL;
          SELECT @ReadOps0 = SUM(v.num_of_reads)
            FROM sys.dm_io_virtual_file_stats(DB_ID(), NULL) AS v
           INNER JOIN sys.database_files AS f
              ON f.[file_id] = v.[file_id]
           WHERE f.[type] = 0;

          EXEC sys.sp_executesql @ScanSQL, 
            N'@Result bigint OUTPUT',
            @Result OUTPUT;

          SELECT @ReadOps1 = SUM(v.num_of_reads)
            FROM sys.dm_io_virtual_file_stats(DB_ID(), NULL) AS v
           INNER JOIN sys.database_files AS f
              ON f.[file_id] = v.[file_id]
           WHERE f.[type] = 0;
          SELECT @Plans1 = COUNT(*),
                 @Exec1 = SUM(q.execution_count),
                 @LR1 = SUM(q.total_logical_reads),
                 @PR1 = SUM(q.total_physical_reads),
                 @Worker1 = SUM(q.total_worker_time),
                 @Time1 = SUM(q.total_elapsed_time),
                 @Plan1 = CONVERT(binary(8),
                   MAX(CONVERT(varchar(18), q.query_plan_hash, 1)), 1),
                 @Handle1 = CONVERT(varbinary(64),
                   MAX(CONVERT(varchar(130), q.plan_handle, 1)), 1)
            FROM sys.dm_exec_query_stats AS q
           CROSS APPLY sys.dm_exec_sql_text(q.sql_handle) AS st
           WHERE RIGHT(RTRIM(st.[text]), LEN(@ScanSQL)) = @ScanSQL;

          SET @Valid = CASE WHEN @Plans0 = 1 AND @Plans1 = 1
            AND @Exec1 = @Exec0 + 1
            AND @Plan1 = @Plan0 AND @Handle1 = @Handle0
            AND @Result = @Rows
            AND @LR1 >= @LR0 AND @PR1 = @PR0
            AND @ReadOps1 = @ReadOps0
            AND @Worker1 >= @Worker0 AND @Time1 >= @Time0
            THEN 1 ELSE 0 END;

          INSERT #FFReads VALUES
          (
            @Rep, @Pattern, @FF, @Step, @Added, @Trial, @Result,
            CASE @Valid WHEN 1 THEN @LR1 - @LR0 END,
            CASE @Valid WHEN 1 THEN @PR1 - @PR0 END,
            CASE @Valid WHEN 1 THEN @Worker1 - @Worker0 END,
            CASE @Valid WHEN 1 THEN @Time1 - @Time0 END,
            @ReadOps1 - @ReadOps0, @Plan1, @Valid
          );

          SET @Trial += 1;
        END;
        SET @Step += 1;
      END;

      SET @XE = NULL;

      SELECT @XE = TRY_CONVERT(xml, t.target_data),
             @Dropped = CONVERT(bigint, s.dropped_event_count) +
               s.dropped_buffer_count
        FROM sys.dm_xe_sessions AS s
       INNER JOIN sys.dm_xe_session_targets AS t
          ON t.event_session_address = s.address
       WHERE s.[name] = @XEName AND t.target_name = N'histogram';

      IF @XE IS NULL OR @XE.exist('/HistogramTarget') <> 1
         OR @Dropped <> 0
          THROW 50117,
            'Missing final XE histogram or dropped XE events.', 1;

      SELECT @Splits1 = COALESCE(SUM(x.n.value('(@count)[1]',
             'bigint')), 0)
        FROM @XE.nodes('/HistogramTarget/Slot') AS x(n)
       WHERE x.n.value('(value/text())[1]', 'bigint') = @AU;

      IF @Splits1 <> @SplitsPrev
      BEGIN;
        DECLARE @Error50118Final nvarchar(2048) =
          N'XE count changed after final insert; attribution is not '
          + N'reliable.';

        THROW 50118, @Error50118Final, 1;
      END;

      EXEC sys.sp_executesql @XEDrop;
      
      /*
        Independent final check of key set (counts plus exact EXCEPT
        checks).
      */

      SET @sql = N'IF EXISTS
        (
          SELECT id * 2 FROM dbo.IDL_Seed
          EXCEPT
          SELECT id FROM ' + @Object + N'
        )
        OR EXISTS
        (
          SELECT ' + CASE @Pattern WHEN 'Append' THEN N'AppendId'
            ELSE N'InterleaveId' END + N'
            FROM #FFIncoming
          EXCEPT
          SELECT id FROM ' + @Object + N'
        )
        THROW 50115, ''Missing expected final key.'', 1;';

      EXEC sys.sp_executesql @sql;

      CHECKPOINT;

      FETCH NEXT FROM @FFCases INTO @Table, @Pattern, @FF;
    END;

    CLOSE @FFCases; DEALLOCATE @FFCases;
    SET @Rep += 1;
  END;
END TRY
BEGIN CATCH
  IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
  IF CURSOR_STATUS('variable', '@FFCases') >= 0
    CLOSE @FFCases;

  IF CURSOR_STATUS('variable', '@FFCases') >= -1
    DEALLOCATE @FFCases;
  IF EXISTS
  (
    SELECT 1 FROM sys.server_event_sessions WHERE [name] = @XEName
  )
    EXEC sys.sp_executesql @XEDrop;
  THROW;
END CATCH;

/*
  2: physical progression (one row per repetition/arm/checkpoint).
*/

SELECT * FROM #FFLayout
 ORDER BY [Pattern], [FillFactor] DESC, Repetition, [Step];

/*
  Derive net leaf growth from consecutive physical snapshots. This is a
  net change, NOT a gross allocation count or a measure of row-moving
  splits.
*/

SELECT w.*, NetNewLeafPages = a.[PageCount] - b.[PageCount]
  INTO #FFWriteResults
  FROM #FFWrites AS w
 INNER JOIN #FFLayout AS a 
    ON a.Repetition = w.Repetition
   AND a.[Pattern] = w.[Pattern] AND a.[FillFactor] = w.[FillFactor]
   AND a.[Step] = w.[Step]
 INNER JOIN #FFLayout AS b 
    ON b.Repetition = w.Repetition
   AND b.[Pattern] = w.[Pattern] AND b.[FillFactor] = w.[FillFactor]
   AND b.[Step] = w.[Step] - 1;

/*
  3: per-batch write measurements. File counters are database-wide;
  data writes here exclude later checkpoint/background writes.
*/

SELECT *, SplitEventScope = CASE
         WHEN @LeafContext IS NULL THEN N'All B-tree levels'
         ELSE N'Clustered leaf' END,
       TransactionLogMiB = TransactionLogBytesBeforeCommit / 1048576.0,
       LogFileWriteMiB = LogFileWriteBytes / 1048576.0
  FROM #FFWriteResults
 ORDER BY [Pattern], [FillFactor] DESC, Repetition, [Step];

/*
  4: totals for each independent repetition/arm.
*/

SELECT Repetition, 
       [Pattern], 
       [FillFactor],
       RowsInserted = SUM(InsertedRows),
       ElapsedMS = SUM(ElapsedMS),
       CPUms = SUM(CPUms),
       NetNewLeafPages = SUM(NetNewLeafPages),
       NonleafAllocations = SUM(NonleafAllocations),
       DeleteSplitEvents = SUM(DeleteSplitEvents),
       SplitEventScope = CASE
         WHEN @LeafContext IS NULL THEN N'All B-tree levels'
         ELSE N'Clustered leaf' END,
       TransactionLogMiB = SUM(TransactionLogBytesBeforeCommit)
                           / 1048576.0,
       LogFileWriteMiB = SUM(LogFileWriteBytes) / 1048576.0,
       LogFileWriteOps = SUM(LogFileWriteOps),
       DataFileReadMiB = SUM(DataFileReadBytes) / 1048576.0,
       DataFileWriteMiB = SUM(DataFileWriteBytes) / 1048576.0,
       LogGrowthMiB = SUM(LogGrowthMiB)
  FROM #FFWriteResults
 GROUP BY Repetition, [Pattern], [FillFactor]
 ORDER BY [Pattern], [FillFactor] DESC, Repetition;

/*
  5: validation summary; inspect invalid trials rather than
  averaging them in.
*/

SELECT [Pattern], [FillFactor],
       Samples = COUNT(*),
       InvalidTrials = SUM(CASE WHEN Valid = 0 THEN 1 ELSE 0 END)
  FROM #FFReads
 GROUP BY [Pattern], [FillFactor]
 ORDER BY [Pattern], [FillFactor] DESC;

/*
  6: read medians for each repetition/arm/checkpoint. Rank each
  metric independently and average the middle one or two samples
  using exact numerics. Valid trials have non-null measurements.
*/

;WITH ranked AS
(
  SELECT Repetition, [Pattern], [FillFactor], [Step], RowsAdded,
         Samples = COUNT(*) OVER
           (PARTITION BY Repetition, [Pattern], [FillFactor], [Step]),
         LogicalReads, CPUus, ElapsedUs,
         rnLR = ROW_NUMBER() OVER
           (PARTITION BY Repetition, [Pattern], [FillFactor], [Step]
                ORDER BY LogicalReads, Trial),
         rnCPU = ROW_NUMBER() OVER
           (PARTITION BY Repetition, [Pattern], [FillFactor], [Step]
                ORDER BY CPUus, Trial),
         rnElapsed = ROW_NUMBER() OVER
           (PARTITION BY Repetition, [Pattern], [FillFactor], [Step]
                ORDER BY ElapsedUs, Trial)
    FROM #FFReads
   WHERE Valid = 1
)
SELECT Repetition, 
       [Pattern], 
       [FillFactor], 
       [Step], 
       RowsAdded,
       Samples = MAX(Samples),
       MedianLogicalReads = CONVERT(decimal(19,4), AVG(CASE
         WHEN rnLR BETWEEN (Samples + 1) / 2 AND (Samples + 2) / 2
         THEN CONVERT(decimal(28,4), LogicalReads) END)),
       MedianCPUms = CONVERT(decimal(19,4), AVG(CASE
         WHEN rnCPU BETWEEN (Samples + 1) / 2 AND (Samples + 2) / 2
         THEN CONVERT(decimal(28,4), CPUus) END) / 1000.0),
       MedianElapsedMS = CONVERT(decimal(19,4), AVG(CASE
         WHEN rnElapsed BETWEEN (Samples + 1) / 2 AND (Samples + 2) / 2
         THEN CONVERT(decimal(28,4), ElapsedUs) END) / 1000.0)
  FROM ranked
 GROUP BY Repetition, [Pattern], [FillFactor], [Step], RowsAdded
 ORDER BY [Pattern], [FillFactor] DESC, Repetition, [Step];

/*
  7: individual warm scans, including rejected samples.
*/

SELECT *
  FROM #FFReads
 ORDER BY [Pattern], [FillFactor] DESC, Repetition, [Step], Trial;