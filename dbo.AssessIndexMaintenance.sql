SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.AssessIndexMaintenance
  @DBName                  sysname,
  @SchemaName              sysname      = NULL,
  @TableName               sysname      = NULL,
  @IndexName               sysname      = NULL, 
  @MinLeafPages            bigint = 1000,   /* minimum leaf pages   */
  @MaxPartitions           int    = 100,    /* NULL = all partitions */
  @TargetDensity           decimal(5,2) = 95.00,     /* hypothetical */
  @ScanMode                varchar(8)   = 'SAMPLED', /* or DETAILED  */
  @OutputMode              int = 0, /* 0: all, 1: consume, 2: review */
  @IncludePhysicalStats    bit = 1, /* 0: skip physical inspection   */
  @AllowReadableSecondary  bit = 0, /* 1: allow secondary inspection */
  /* Review candidate screening thresholds */
  @MinPotentialMiB         decimal(19,2) = 128,
  @MinFragmentationPct     decimal(5,2)  = 30,
  @MinStatsModifications   bigint        = 1000,
  @MinStatsModificationPct decimal(28,2) = 5,
  @LargeStatsModifications bigint        = 100000,
  /* Physical inspection guardrails; NULL = no corresponding limit */
  @MaxInspectionPages          bigint = 1000000,
  @MaxPartitionInspectionPages bigint = 250000,
  @MaxCollectionSeconds        int    = 60,
  @AllowScanModeDowngrade       bit    = 0
AS
/*
  AssessIndexMaintenance
  Version: 0.1.2
  Author:  Aaron Bertrand

  Source:
  https://github.com/AaronBertrand/density-aware-index-maintenance/

  Supporting post:
  https://sqlblog.org/2026/12/14/death-to-defrag-long-live-defrag
  
  Purpose:
    Identify index and statistics maintenance opportunities
    based on page density, fragmentation, workload activity,
    fill factor, and statistics properties.

  Assessment only. Does not execute maintenance.

  Install once in an administrative database; specify a target
  with @DBName.

  Targets must be accessible, online user databases.

  Readable AG secondaries require explicit opt-in because physical
  index inspection can interfere with REDO.

  Workload counters reflect activity on the local instance.

  Assessment only: no index maintenance DDL, statistics updates,
  or cache flushes.

  Scope limits select partitions by in-row leaf pages. Inspection
  budgets account for all allocation units and the requested mode.
  Budgets estimate pages inspected, not actual I/O. The time limit
  is checked between calls and cannot interrupt an active call.
  Target density is a hypothetical packing assumption.

  Screening thresholds are configurable and determine which objects 
  appear in the review candidate list. They do not determine whether 
  maintenance is justified or which maintenance operation should be
  performed.

  Physical maintenance and fill factor screening thresholds apply 
  per partition, not per index.
  
  Physical inspection is a workload; scope the request and schedule
  appropriately.
  
  SAMPLED uses allocation-unit-specific sampling; small units can
  be inspected in full. DETAILED can be downgraded only by opt-in.
  Usage counters are index-wide; operational counters are partition-
  level.
  
  Index statistics properties are index-wide, not per-partition
  incremental stats.

  Counter reset lifetimes differ; server startup is context, not a
  counter epoch.
  
  Runs as caller; requires applicable metadata and DMV permissions.
*/

BEGIN;
  SET NOCOUNT ON;

  IF @@TRANCOUNT <> 0 OR (@@OPTIONS & 2) = 2
  BEGIN;
    THROW 50200,
      'Run in autocommit mode with IMPLICIT_TRANSACTIONS OFF.', 1;
  END;

  SET @ScanMode = UPPER(@ScanMode);

  IF @MinLeafPages IS NULL OR @MinLeafPages < 1
     OR (@MaxPartitions IS NOT NULL AND @MaxPartitions < 1)
     OR @TargetDensity IS NULL
     OR @TargetDensity <= 0 OR @TargetDensity > 100
     OR @ScanMode IS NULL OR @ScanMode NOT IN ('SAMPLED', 'DETAILED')
     OR @IncludePhysicalStats IS NULL
     OR @AllowReadableSecondary IS NULL
     OR @OutputMode IS NULL
     OR @OutputMode NOT IN (0, 1, 2)
     OR @MinPotentialMiB IS NULL
     OR @MinPotentialMiB <= 0
     OR @MinFragmentationPct IS NULL
     OR @MinFragmentationPct NOT BETWEEN 0 AND 100
     OR @MinStatsModifications IS NULL
     OR @MinStatsModifications < 1
     OR @MinStatsModificationPct IS NULL
     OR @MinStatsModificationPct < 0
     OR @LargeStatsModifications IS NULL
     OR @LargeStatsModifications < @MinStatsModifications
     OR @MaxInspectionPages < 1
     OR @MaxPartitionInspectionPages < 1
     OR @MaxCollectionSeconds < 1
     OR @AllowScanModeDowngrade IS NULL
  BEGIN;
    THROW 50202, 'Invalid assessment parameters.', 1;
  END;

  /*
    Assumes the caller has created a specific #temp table
    and needs it populated so it can act.
  */

  IF @OutputMode = 1 
     AND OBJECT_ID(N'tempdb..#AIMActionOutput') IS NULL
  BEGIN;
    THROW 50206,
      'Output mode 1 requires #AIMActionOutput.', 1;
  END;

  /*
    Resolve the requested database using instance metadata. 
    Don't assume the database hosting this procedure is the target.
  */

  DECLARE @DatabaseID int = DB_ID(@DBName),
          @exec       nvarchar(300),
          @sql        nvarchar(max);

  IF @DBName IS NULL OR @DatabaseID IS NULL OR @DatabaseID <= 4
     OR ISNULL(HAS_DBACCESS(@DBName), 0) <> 1
     OR NOT EXISTS
        (
          SELECT 1 FROM sys.databases
           WHERE [database_id] = @DatabaseID
             AND state = 0
        )
  BEGIN;
    THROW 50204, 'Specify an accessible, online user database.', 1;
  END;

  /*
    Use the metadata database name in case of case sensitivity issues.
    All other inputs are passed as typed parameters, not interpolated
    into the SQL.
  */

  SET @exec = QUOTENAME(DB_NAME(@DatabaseID)) + N'.sys.sp_executesql';

  /*
    Keep the entire assessment in one target database batch so temp
    tables and database-relative catalog/DMV references stay in scope.
  */

  SET @sql = CONVERT(nvarchar(max), N'') + N'
    IF DB_ID() <> @ExpectedDatabaseID OR DB_ID() <= 4
    BEGIN;
      THROW 50201, ''Invalid target database context.'', 1;
    END;

    DECLARE @IsPrimaryReplica bit =
      sys.fn_hadr_is_primary_replica(DB_NAME());

    IF @IsPrimaryReplica = 0
       AND @IncludePhysicalStats = 1
       AND ISNULL(@AllowReadableSecondary, 0) = 0
    BEGIN;
      THROW 50205, ''Physical inspection on a readable secondary
             requires explicit opt-in due to potential REDO blocking.'',
        1;
    END;

    '/*
      Do not drop caller-owned temp tables. Dynamic-batch-local
      tables are cleaned up automatically when the batch ends.
      Reject collisions with caller names.
    */

    + N'
    IF OBJECT_ID(N''tempdb..#AIMInventory'') IS NOT NULL
       OR OBJECT_ID(N''tempdb..#AIMScope'') IS NOT NULL
       OR OBJECT_ID(N''tempdb..#AIMPhysical'') IS NOT NULL
       OR OBJECT_ID(N''tempdb..#AIMAssessment'') IS NOT NULL
       OR OBJECT_ID(N''tempdb..#AIMStats'') IS NOT NULL
       OR OBJECT_ID(N''tempdb..#AIMActions'') IS NOT NULL
    BEGIN;
      THROW 50203,
      ''A caller temp table conflicts with an assessment temp table.'',
        1;
    END;

    DECLARE @CaptureUTC datetime2(7) = SYSUTCDATETIME(),
            @Started    datetime =
            (
              SELECT sqlserver_start_time FROM sys.dm_os_sys_info
            ),
            @Limit      int = COALESCE(@MaxPartitions, 2147483647);

    '/*
      Stage inexpensive metadata first. Avoid an unbounded physical-
      stats call followed by a WHERE filter (which may be too late
      to avoid inspecting pages).
    */ 

    + N'
    SELECT t.[object_id], 
           i.index_id,
           p.partition_number, 
           p.partition_id,
           SchemaName = s.[name],
           TableName  = t.[name],
           IndexName  = i.[name],
           IndexType  = i.type_desc,
           [FillFactor] = i.fill_factor,
           EffectiveFillFactor = CASE i.fill_factor
             WHEN 0 THEN 100 ELSE i.fill_factor END,
           Compression = p.data_compression_desc,
           i.has_filter, 
           i.allow_page_locks,
           PartitionCount = COUNT(*) OVER
             (PARTITION BY t.[object_id], i.index_id),
           MetadataLeafPages = ps.in_row_data_page_count,
           MetadataInRowUsedPages = ps.in_row_used_page_count,
           MetadataLOBPages = ps.lob_used_page_count,
           MetadataRowOverflowPages = ps.row_overflow_used_page_count,
           MetadataTotalUsedPages = ps.used_page_count,
           MetadataRows = ps.row_count
      INTO #AIMInventory
      FROM sys.tables AS t
     INNER JOIN sys.schemas AS s
        ON s.[schema_id] = t.[schema_id]
     INNER JOIN sys.indexes AS i
        ON i.[object_id] = t.[object_id]
     INNER JOIN sys.partitions AS p
        ON p.[object_id] = i.[object_id]
       AND p.index_id = i.index_id
     INNER JOIN sys.dm_db_partition_stats AS ps
        ON ps.partition_id = p.partition_id
     WHERE t.is_ms_shipped = 0 
       AND t.is_memory_optimized = 0
       AND i.[type] IN (1, 2)
       AND i.is_disabled = 0 
       AND i.is_hypothetical = 0
       AND (@SchemaName IS NULL OR s.[name] = @SchemaName)
       AND (@TableName IS NULL OR t.[name] = @TableName)
       AND (@IndexName IS NULL OR i.[name] = @IndexName);

    '/*
      Capture workload evidence before physical inspection. Missing
      counters stay NULL, rather than implying inactivity.
    */ 
    + N'
    ;WITH chosen AS
    (
      SELECT TOP (@Limit) *
        FROM #AIMInventory
       WHERE MetadataLeafPages >= @MinLeafPages
       ORDER BY MetadataLeafPages DESC, 
                [object_id],
                index_id, 
                partition_number
    )
    SELECT c.*,
           EstimatedSampledPages =
             MetadataInRowUsedPages - MetadataLeafPages
             + CASE WHEN MetadataLeafPages < 10000
                 THEN MetadataLeafPages
                 ELSE (MetadataLeafPages + 99) / 100 END
             + CASE WHEN MetadataLOBPages < 10000
                 THEN MetadataLOBPages
                 ELSE (MetadataLOBPages + 99) / 100 END
             + CASE WHEN MetadataRowOverflowPages < 10000
                 THEN MetadataRowOverflowPages
                 ELSE (MetadataRowOverflowPages + 99) / 100 END,
           InspectionStatus = CONVERT(varchar(40), CASE
             WHEN @IncludePhysicalStats = 0 THEN ''NOT REQUESTED''
             ELSE ''UNAVAILABLE'' END),
           ScanModeUsed = CONVERT(varchar(8), NULL),
           ChargedInspectionPages = CONVERT(bigint, NULL),
           UsageRowPresent = CONVERT(bit, CASE
             WHEN u.index_id IS NULL THEN 0 ELSE 1 END),
           u.user_seeks, 
           u.user_scans, 
           u.user_lookups, 
           u.user_updates,
           u.last_user_seek, 
           u.last_user_scan,
           u.last_user_lookup, 
           u.last_user_update,
           o.range_scan_count, 
           o.singleton_lookup_count,
           o.leaf_insert_count, 
           o.leaf_update_count,
           o.leaf_delete_count, 
           o.leaf_ghost_count,
           o.leaf_page_merge_count,
           StatsLastUpdated   = sp.last_updated,
           StatsRows          = sp.[rows],
           StatsRowsSampled   = sp.rows_sampled,
           StatsModifications = sp.modification_counter,
           StatsNoRecompute   = st.no_recompute,
           StatsIsIncremental = st.is_incremental
      INTO #AIMScope
      FROM chosen AS c
      LEFT OUTER JOIN sys.dm_db_index_usage_stats AS u
        ON u.[database_id] = DB_ID()
       AND u.[object_id] = c.[object_id]
       AND u.index_id = c.index_id
     OUTER APPLY sys.dm_db_index_operational_stats
           (DB_ID(), c.[object_id], c.index_id,
            c.partition_number) AS o
      LEFT OUTER JOIN sys.stats AS st
        ON st.[object_id] = c.[object_id]
       AND st.stats_id = c.index_id
     OUTER APPLY sys.dm_db_stats_properties
           (c.[object_id], c.index_id) AS sp;

    CREATE UNIQUE CLUSTERED INDEX IX_AIMScope_PartitionID
      ON #AIMScope(partition_id);

    CREATE TABLE #AIMPhysical
    (
      [object_id]       int NOT NULL,
      index_id          int NOT NULL,
      partition_number  int NOT NULL,
      LeafPages         bigint NOT NULL,
      Density           float NULL,
      Fragmentation     float NULL,
      AvgFragmentPages  float NULL,
      Depth             int NULL,
      GhostRecords      bigint NULL,
      InspectedUTC      datetime2(7) NOT NULL
    );

    '/*
      Explicit, non-null IDs; one partition at a time. This bounds
      the scope of each call. Avoid concurrent schema changes or
      index maintenance during collection.
    */
    +N'
    DECLARE @ChargedPages bigint = 0,
            @PhysicalStartedUTC datetime2(7) = NULL,
            @PhysicalFinishedUTC datetime2(7) = NULL,
            @DeadlineUTC datetime2(7) = NULL;

    IF @IncludePhysicalStats = 1
    BEGIN;
      SET @PhysicalStartedUTC = SYSUTCDATETIME();
      SET @DeadlineUTC = DATEADD(SECOND, @MaxCollectionSeconds,
                                 @PhysicalStartedUTC);

      DECLARE @ObjectID int,
              @IndexID int,
              @Partition int,
              @PartitionID bigint,
              @DetailedPages bigint,
              @SampledPages bigint,
              @Cost bigint,
              @Mode varchar(8),
              @InspectionStatus varchar(40),
              @ChargedForPartition bigint;

      DECLARE @physical_scope CURSOR;

      SET @physical_scope = CURSOR LOCAL FAST_FORWARD FOR
        SELECT [object_id], [index_id], partition_number,
               partition_id, MetadataTotalUsedPages,
               EstimatedSampledPages
          FROM #AIMScope
         ORDER BY MetadataLeafPages DESC,
                  [object_id],
                  [index_id],
                  partition_number;

      OPEN @physical_scope;

      FETCH NEXT FROM @physical_scope
        INTO @ObjectID, @IndexID, @Partition, @PartitionID,
             @DetailedPages, @SampledPages;

      WHILE @@FETCH_STATUS = 0
      BEGIN;
        SET @Mode = @ScanMode;
        SET @Cost = CASE @Mode WHEN ''DETAILED''
          THEN @DetailedPages ELSE @SampledPages END;
        SET @InspectionStatus = ''UNAVAILABLE'';
        SET @ChargedForPartition = NULL;

        IF @Mode = ''DETAILED'' AND @AllowScanModeDowngrade = 1
           AND (@Cost > @MaxPartitionInspectionPages
                OR @Cost > @MaxInspectionPages - @ChargedPages)
        BEGIN;
          SET @Mode = ''SAMPLED'';
          SET @Cost = @SampledPages;
        END;

        IF SYSUTCDATETIME() >= @DeadlineUTC
        BEGIN;
          SET @InspectionStatus = ''SKIPPED - TIME LIMIT'';
        END;
        ELSE IF @Cost > @MaxPartitionInspectionPages
        BEGIN;
          SET @InspectionStatus = ''SKIPPED - PARTITION BUDGET'';
        END;
        ELSE IF @Cost > @MaxInspectionPages - @ChargedPages
        BEGIN;
          SET @InspectionStatus = ''SKIPPED - COLLECTION BUDGET'';
        END;
        ELSE IF EXISTS
        (
          SELECT 1 FROM sys.partitions
           WHERE [object_id] = @ObjectID
             AND [index_id] = @IndexID
             AND partition_number = @Partition
             AND partition_id = @PartitionID
        )
        BEGIN;
          IF SYSUTCDATETIME() >= @DeadlineUTC
          BEGIN;
            SET @InspectionStatus = ''SKIPPED - TIME LIMIT'';
          END;
          ELSE
          BEGIN;
            SET @ChargedPages += @Cost;
            SET @ChargedForPartition = @Cost;

            INSERT #AIMPhysical
            SELECT @ObjectID,
                   @IndexID,
                   @Partition,
                   ips.page_count,
                   ips.avg_page_space_used_in_percent,
                   ips.avg_fragmentation_in_percent,
                   ips.avg_fragment_size_in_pages,
                   ips.index_depth,
                   ips.ghost_record_count,
                   SYSUTCDATETIME()
              FROM sys.dm_db_index_physical_stats
                   (DB_ID(), @ObjectID, @IndexID,
                    @Partition, @Mode) AS ips
             WHERE ips.index_level = 0
               AND ips.alloc_unit_type_desc = N''IN_ROW_DATA'';
          END;
        END;

        UPDATE #AIMScope
           SET InspectionStatus = @InspectionStatus,
               ScanModeUsed = CASE WHEN @ChargedForPartition
                 IS NOT NULL THEN @Mode END,
               ChargedInspectionPages = @ChargedForPartition
         WHERE partition_id = @PartitionID;

        FETCH NEXT FROM @physical_scope
          INTO @ObjectID, @IndexID, @Partition, @PartitionID,
               @DetailedPages, @SampledPages;
      END;

      CLOSE @physical_scope;
      DEALLOCATE @physical_scope;
      SET @PhysicalFinishedUTC = SYSUTCDATETIME();
    END;

    '/*
      Two hypothetical packing scenarios, not predictions of actual
      rebuild results:

      1. User-selected target density (regardless of fill factor).
      2. Same target, capped at nominal effective fill factor
         (reserve-aware proxy).

      Fill factor is NOT measured density; use observed attainable
      density if known.

      Estimated pages = CEILING(current pages * density / target).
      
      Round up and clamp savings to zero. NULL means no usable
      physical measurement.
    */
    + N'
    ;WITH measured AS
    (
      SELECT c.*, 
             p.LeafPages, 
             p.Density, 
             p.Fragmentation,
             p.AvgFragmentPages, 
             p.Depth, 
             p.GhostRecords,
             p.InspectedUTC,
             PhysicalStatsStatus = CASE
               WHEN c.InspectionStatus <> ''UNAVAILABLE''
                 THEN c.InspectionStatus
               WHEN p.LeafPages IS NOT NULL AND p.Density IS NOT NULL
                 THEN ''COLLECTED''
               ELSE ''UNAVAILABLE'' END,
             TargetDensity = @TargetDensity,
             ReserveTargetDensity = CONVERT(decimal(5,2), CASE
               WHEN c.EffectiveFillFactor < @TargetDensity
               THEN c.EffectiveFillFactor ELSE @TargetDensity END)
        FROM #AIMScope AS c
        LEFT OUTER JOIN #AIMPhysical AS p
          ON p.[object_id] = c.[object_id]
         AND p.index_id = c.index_id
         AND p.partition_number = c.partition_number
    ), estimates AS
    (
      SELECT m.*,
             PotentialLeafPages = CASE
               WHEN LeafPages IS NULL OR Density IS NULL
                    OR Density <= 0 OR Density > 100 THEN NULL
               WHEN Density >= TargetDensity THEN CONVERT(bigint, 0)
               ELSE LeafPages - CONVERT(bigint, CEILING
                 (LeafPages * CONVERT(decimal(12,8), Density)
                  / TargetDensity)) END,
             ReservePotentialLeafPages = CASE
               WHEN LeafPages IS NULL OR Density IS NULL
                    OR Density <= 0 OR Density > 100 THEN NULL
               WHEN Density >= ReserveTargetDensity
                 THEN CONVERT(bigint, 0)
               ELSE LeafPages - CONVERT(bigint, CEILING
                 (LeafPages * CONVERT(decimal(12,8), Density)
                  / ReserveTargetDensity)) END
        FROM measured AS m
    )
    SELECT * INTO #AIMAssessment FROM estimates;

    '/*
      1. Coverage and observation context.
         Startup is context, not a counter epoch.
    */
    + N'
    IF @OutputMode = 0
    BEGIN;
      SELECT ServerName   = @@SERVERNAME,
             DatabaseName = DB_NAME(),
             ReplicaRole  = CASE @IsPrimaryReplica
               WHEN 1 THEN ''PRIMARY''
               WHEN 0 THEN ''SECONDARY''
               ELSE ''NOT IN AG'' END,
             DatabaseUpdateability =
               DATABASEPROPERTYEX(DB_NAME(), ''Updateability''),
             CaptureUTC = @CaptureUTC,
             PhysicalFinishedUTC = @PhysicalFinishedUTC,
             ServerStartTime = @Started,
             PhysicalStatsRequested = @IncludePhysicalStats,
             ScanModeRequested = CASE
               WHEN @IncludePhysicalStats = 1 THEN @ScanMode END,
             MinLeafPages = @MinLeafPages,
             MaxPartitions = @MaxPartitions,
             TargetDensity = @TargetDensity,
             MinPotentialMiB = @MinPotentialMiB,
             MinFragmentationPct = @MinFragmentationPct,
             MinStatsModifications = @MinStatsModifications,
             MinStatsModificationPct = @MinStatsModificationPct,
             LargeStatsModifications = @LargeStatsModifications,
             InventoryPartitions =
               (SELECT COUNT_BIG(*) FROM #AIMInventory),
             EligiblePartitions =
               (SELECT COUNT_BIG(*) FROM #AIMInventory
                 WHERE MetadataLeafPages >= @MinLeafPages),
             SelectedPartitions =
               (SELECT COUNT_BIG(*) FROM #AIMScope),
             MeasuredPartitions =
               (SELECT COUNT_BIG(*) FROM #AIMPhysical),
             MissingMeasurements = CASE
               WHEN @IncludePhysicalStats = 1 THEN
                 (SELECT COUNT_BIG(*) FROM #AIMAssessment
                   WHERE LeafPages IS NULL OR Density IS NULL)
               END,
             MaxInspectionPages = @MaxInspectionPages,
             MaxPartitionInspectionPages = @MaxPartitionInspectionPages,
             MaxCollectionSeconds = @MaxCollectionSeconds,
             AllowScanModeDowngrade = @AllowScanModeDowngrade,
             PhysicalStartedUTC = @PhysicalStartedUTC,
             ChargedInspectionPages = @ChargedPages,
             ChargedInspectionMiB = CONVERT(decimal(19,2),
               @ChargedPages / 128.0),
             AttemptedPartitions = (SELECT COUNT_BIG(*)
               FROM #AIMAssessment WHERE ScanModeUsed IS NOT NULL),
             DowngradedPartitions = (SELECT COUNT_BIG(*)
               FROM #AIMAssessment WHERE @ScanMode = ''DETAILED''
                 AND ScanModeUsed = ''SAMPLED''),
             SkippedPartitionBudget = (SELECT COUNT_BIG(*)
               FROM #AIMAssessment WHERE PhysicalStatsStatus =
                 ''SKIPPED - PARTITION BUDGET''),
             SkippedCollectionBudget = (SELECT COUNT_BIG(*)
               FROM #AIMAssessment WHERE PhysicalStatsStatus =
                 ''SKIPPED - COLLECTION BUDGET''),
             SkippedTimeLimit = (SELECT COUNT_BIG(*)
               FROM #AIMAssessment WHERE PhysicalStatsStatus =
                 ''SKIPPED - TIME LIMIT''),
             UnavailablePartitions = (SELECT COUNT_BIG(*)
               FROM #AIMAssessment WHERE PhysicalStatsStatus =
                 ''UNAVAILABLE'');
    END;

    '/*
      2. One row per selected index partition. Order by hypothetical
         space benefit; assess the reserve-aware scenario and workload
         before selecting maintenance.
         No maintenance commands or fragmentation/density thresholds.
    */
    + N'
    IF @OutputMode = 0
    BEGIN;
      SELECT ServerName   = @@SERVERNAME,
             DatabaseName = DB_NAME(),
             ReplicaRole  = CASE @IsPrimaryReplica
               WHEN 1 THEN ''PRIMARY''
               WHEN 0 THEN ''SECONDARY''
               ELSE ''NOT IN AG'' END,
             SchemaName, 
             TableName, 
             IndexName, 
             IndexType,
             partition_number, 
             PartitionCount,
             Compression, 
             has_filter, 
             allow_page_locks,
             [FillFactor], 
             EffectiveFillFactor,
             MetadataRows,
             MetadataLeafPages,
             MetadataLeafMiB = CONVERT(decimal(19,2),
               MetadataLeafPages / 128.0),
             LeafPages,
             LeafMiB = CONVERT(decimal(19,2), LeafPages / 128.0),
             Density = CONVERT(decimal(6,2), Density),
             Fragmentation = CONVERT(decimal(6,2),Fragmentation),
             AvgFragmentPages = CONVERT(decimal(19,2),AvgFragmentPages),
             Depth, 
             GhostRecords,
             TargetDensity, 
             PotentialLeafPages,
             PotentialLeafMiB = CONVERT(decimal(19,2),
               PotentialLeafPages / 128.0),
             PotentialLeafReductionPct = CONVERT(decimal(6,2),
               100.0 * PotentialLeafPages / NULLIF(LeafPages, 0)),
             ReserveTargetDensity, 
             ReservePotentialLeafPages,
             ReservePotentialLeafMiB = CONVERT(decimal(19,2),
               ReservePotentialLeafPages / 128.0),
             AdditionalPotentialMiB = CONVERT(decimal(19,2),
               (PotentialLeafPages - ReservePotentialLeafPages)/128.0),
             ' /* Index-wide: do not sum across partitions. */
             + N'
             UsageRowPresent, 
             user_seeks, 
             user_scans,
             user_lookups, 
             user_updates,
             last_user_seek, 
             last_user_scan,
             last_user_lookup, 
             last_user_update,
             ' /* Partition counters w/independent reset lifetimes.*/
             + N'
             range_scan_count, 
             singleton_lookup_count,
             leaf_insert_count, 
             leaf_update_count, 
             leaf_delete_count,
             leaf_ghost_count, 
             leaf_page_merge_count,
             ' /* Index-wide stats (not all column stats, and not
                  incremental partition stats). */
             + N'
             StatsLastUpdated, 
             StatsRows, 
             StatsRowsSampled,
             StatsSamplePct = CONVERT(decimal(9,2),
               100.0 * StatsRowsSampled / NULLIF(StatsRows, 0)),
             StatsModifications,
             StatsModificationPct = CONVERT(decimal(28,2),
               100.0 * StatsModifications / NULLIF(StatsRows, 0)),
             StatsNoRecompute, 
             StatsIsIncremental, 
             InspectedUTC,
             PhysicalStatsStatus,
             [object_id],
             index_id,
             MetadataInRowUsedPages,
             MetadataInRowUsedMiB = CONVERT(decimal(19,2),
               MetadataInRowUsedPages / 128.0),
             MetadataLOBPages,
             MetadataLOBMiB = CONVERT(decimal(19,2),
               MetadataLOBPages / 128.0),
             MetadataRowOverflowPages,
             MetadataRowOverflowMiB = CONVERT(decimal(19,2),
               MetadataRowOverflowPages / 128.0),
             MetadataTotalUsedPages,
             MetadataTotalUsedMiB = CONVERT(decimal(19,2),
               MetadataTotalUsedPages / 128.0),
             EstimatedSampledPages,
             EstimatedRequestedInspectionPages = CASE @ScanMode
               WHEN ''DETAILED'' THEN MetadataTotalUsedPages
               ELSE EstimatedSampledPages END,
             ScanModeUsed,
             ChargedInspectionPages
        FROM #AIMAssessment
       ORDER BY PotentialLeafPages DESC,
                COALESCE(LeafPages, MetadataLeafPages) DESC,
                SchemaName, 
                TableName, 
                IndexName, 
                partition_number;
    END;

    '/*
      3. Independent statistics assessment.
         Intentionally not restricted by @MinLeafPages, @MaxPartitions,
         or @IndexName. Statistics maintenance is a separate concern.
         Includes index, auto-created, and user-created column stats.
    */
    + N'
    SELECT ServerName = @@SERVERNAME,
           DatabaseName = DB_NAME(),
           ReplicaRole = CASE @IsPrimaryReplica
             WHEN 1 THEN ''PRIMARY''
             WHEN 0 THEN ''SECONDARY''
             ELSE ''NOT IN AG'' END,
           SchemaName = s.[name],
           TableName  = t.[name],
           StatsName  = st.[name],
           LeadingColumn = c.[name],
           StatsType = CASE
             WHEN i.index_id IS NOT NULL THEN ''INDEX''
             WHEN st.auto_created = 1 THEN ''AUTO_CREATED''
             WHEN st.user_created = 1 THEN ''USER_CREATED''
             ELSE ''OTHER'' END,
           StatsLastUpdated = sp.last_updated,
           StatsAgeDays = DATEDIFF(DAY, sp.last_updated, SYSDATETIME()),
           StatsRows = sp.[rows],
           StatsRowsSampled = sp.rows_sampled,
           StatsSamplePct = CONVERT(decimal(9,2),
             100.0 * sp.rows_sampled / NULLIF(sp.[rows], 0)),
           StatsModifications = sp.modification_counter,
           StatsModificationPct = CONVERT(decimal(28,2),
             100.0 * sp.modification_counter / NULLIF(sp.[rows], 0)),
           StatsNoRecompute = st.no_recompute,
           StatsIsIncremental = st.is_incremental,
           StatsIsTemporary = st.is_temporary,
           st.has_filter,
           st.filter_definition,
           t.[object_id], st.stats_id
      INTO #AIMStats
      FROM sys.tables AS t
     INNER JOIN sys.schemas AS s
        ON s.[schema_id] = t.[schema_id]
     INNER JOIN sys.stats AS st
        ON st.[object_id] = t.[object_id]
     INNER JOIN sys.stats_columns AS sc
        ON sc.[object_id] = st.[object_id]
       AND sc.stats_id = st.stats_id
       AND sc.stats_column_id = 1
     INNER JOIN sys.columns AS c
        ON c.[object_id] = sc.[object_id]
       AND c.column_id = sc.column_id
      LEFT OUTER JOIN sys.indexes AS i
        ON i.[object_id] = st.[object_id]
       AND i.index_id = st.stats_id
     OUTER APPLY sys.dm_db_stats_properties
           (st.[object_id], st.stats_id) AS sp
     WHERE t.is_ms_shipped = 0
       AND t.is_memory_optimized = 0
       AND (@SchemaName IS NULL OR s.[name] = @SchemaName)
       AND (@TableName IS NULL OR t.[name] = @TableName);

    IF @OutputMode = 0
    BEGIN;
      SELECT * 
        FROM #AIMStats
       ORDER BY StatsModifications DESC,
                SchemaName, 
                TableName, 
                StatsName;
    END;
    
    '/*
      Apply caller-supplied screening thresholds to identify
      opportunities for review, not maintenance commands.

      Use the same absolute savings threshold for reserve-aware
      savings and additional potential fill factor savings.

      Physical candidates are evaluated per partition;
      statistics candidates are evaluated independently.
    */
    + N'
            
    ;WITH IndexCandidates AS
    (
      SELECT a.*,
             DensityCandidate = CASE
               WHEN a.ReservePotentialLeafPages / 128.0
                    >= @MinPotentialMiB
               THEN 1 ELSE 0 END,
             FillFactorCandidate = CASE
               WHEN (a.PotentialLeafPages
                     - a.ReservePotentialLeafPages) / 128.0
                    >= @MinPotentialMiB
               THEN 1 ELSE 0 END,
             FragmentationCandidate = CASE
               WHEN a.Fragmentation >= @MinFragmentationPct
                AND a.range_scan_count > 0
               THEN 1 ELSE 0 END
        FROM #AIMAssessment AS a
       WHERE a.LeafPages IS NOT NULL
    ),
    Candidates AS
    (
      SELECT SchemaName,
             TableName,
             ObjectName = IndexName,
             ObjectType = ''INDEX'',
             partition_number,
             [Action] = ''REVIEW INDEX MAINTENANCE'',
             Reason = CASE
               WHEN DensityCandidate = 1
                AND FragmentationCandidate = 1
               THEN ''Low density and fragmentation''
               WHEN DensityCandidate = 1
               THEN ''Low page density''
               ELSE ''Fragmentation; validate I/O impact'' END,
             [FillFactor],
             Density = CONVERT(decimal(6,2), Density),
             Fragmentation = CONVERT(decimal(6,2),
               Fragmentation),
             PotentialMiB = CONVERT(decimal(19,2),
               ReservePotentialLeafPages / 128.0),
             PotentialReductionPct = CONVERT(decimal(6,2),
               100.0 * ReservePotentialLeafPages
               / NULLIF(LeafPages, 0)),
             UsageRowPresent,
             range_scan_count,
             StatsModifications,
             StatsModificationPct = CONVERT(decimal(28,2),
               100.0 * StatsModifications
               / NULLIF(StatsRows, 0)),
             StatsNoRecompute,
             [object_id],
             IndexOrStatsID = index_id
        FROM IndexCandidates
       WHERE DensityCandidate = 1
          OR FragmentationCandidate = 1

      UNION ALL

      SELECT SchemaName,
             TableName,
             ObjectName = IndexName,
             ObjectType = ''INDEX'',
             partition_number,
             [Action] = ''REVIEW FILL FACTOR'',
             Reason = ''Additional savings above fill factor'',
             [FillFactor],
             Density = CONVERT(decimal(6,2), Density),
             Fragmentation = CONVERT(decimal(6,2),
                Fragmentation),
             PotentialMiB = CONVERT(decimal(19,2),
                (PotentialLeafPages - ReservePotentialLeafPages)
                / 128.0),
             PotentialReductionPct = CONVERT(decimal(6,2),
                100.0 * (PotentialLeafPages - ReservePotentialLeafPages)
                / NULLIF(LeafPages, 0)),
             UsageRowPresent,
             range_scan_count,
             StatsModifications,
             StatsModificationPct = CONVERT(decimal(28,2),
                100.0 * StatsModifications
                / NULLIF(StatsRows, 0)),
             StatsNoRecompute,
             [object_id],
             IndexOrStatsID = index_id
        FROM IndexCandidates
       WHERE FillFactorCandidate = 1

      UNION ALL

      SELECT SchemaName,
             TableName,
             ObjectName = StatsName,
             ObjectType = ''STATISTICS'',
             partition_number = NULL,
             [Action] = ''REVIEW STATISTICS UPDATE'',
             Reason = CASE
               WHEN StatsNoRecompute = 1
               THEN ''Modified; automatic updates disabled''
               ELSE ''Substantial modifications'' END,
             [FillFactor] = NULL,
             Density = NULL,
             Fragmentation = NULL,
             PotentialMiB = NULL,
             PotentialReductionPct = NULL,
             UsageRowPresent = NULL,
             range_scan_count = NULL,
             StatsModifications,
             StatsModificationPct,
             StatsNoRecompute,
             [object_id],
             IndexOrStatsID = stats_id
        FROM #AIMStats
       WHERE StatsModifications >= @MinStatsModifications
         AND
         (
           StatsModificationPct >= @MinStatsModificationPct
           OR StatsModifications >= @LargeStatsModifications
           OR StatsRows = 0
         )
         AND StatsIsTemporary = 0
    )
    SELECT ServerName = @@SERVERNAME,
           DatabaseName = DB_NAME(),
           *
      INTO #AIMActions
      FROM Candidates;

     IF @OutputMode IN (1, 2) AND EXISTS
     (
       SELECT 1 FROM #AIMAssessment
        WHERE PhysicalStatsStatus LIKE ''SKIPPED - %''
     )
     BEGIN;
       RAISERROR(''AIM: inspections skipped; see output mode 0.'',
                 10, 1) WITH NOWAIT;
     END;
     IF @OutputMode = 1
     BEGIN;
       INSERT #AIMActionOutput
      (
        ServerName,
        DatabaseName,
        SchemaName,
        TableName,
        ObjectName,
        ObjectType,
        partition_number,
        [Action],
        Reason,
        [FillFactor],
        Density,
        Fragmentation,
        PotentialMiB,
        PotentialReductionPct,
        UsageRowPresent,
        range_scan_count,
        StatsModifications,
        StatsModificationPct,
        StatsNoRecompute,
        [object_id],
        IndexOrStatsID
      )
      SELECT ServerName,
             DatabaseName,
             SchemaName,
             TableName,
             ObjectName,
             ObjectType,
             partition_number,
             [Action],
             Reason,
             [FillFactor],
             Density,
             Fragmentation,
             PotentialMiB,
             PotentialReductionPct,
             UsageRowPresent,
             range_scan_count,
             StatsModifications,
             StatsModificationPct,
             StatsNoRecompute,
             [object_id],
             IndexOrStatsID
        FROM #AIMActions;
    END;
    ELSE
    BEGIN;
      SELECT *
        FROM #AIMActions
       ORDER BY ObjectType,
                PotentialMiB DESC,
                StatsModifications DESC,
                SchemaName, 
                TableName, 
                ObjectName,
                partition_number,
                [Action];
    END;';

  /*
    Interpret this as a screening report. A full leaf scan might
    avoid roughly PotentialLeafPages page accesses; a singleton
    seek need not benefit at all. Space savings are within the
    index/database, not a reduction in file size.

    Observe workload over a representative interval and measure
    before/after.
  */

  EXEC @exec @sql,
       N'@ExpectedDatabaseID      int, 
         @SchemaName              sysname,
         @TableName               sysname, 
         @IndexName               sysname,
         @MinLeafPages            bigint,
         @MaxPartitions           int, 
         @TargetDensity           decimal(5,2), 
         @ScanMode                varchar(8),
         @OutputMode              int,
         @IncludePhysicalStats    bit,
         @AllowReadableSecondary  bit, 
         @MinPotentialMiB         decimal(19,2),
         @MinFragmentationPct     decimal(5,2),
         @MinStatsModifications   bigint,
         @MinStatsModificationPct decimal(28,2),
         @LargeStatsModifications bigint,
         @MaxInspectionPages bigint,
         @MaxPartitionInspectionPages bigint,
         @MaxCollectionSeconds int,
         @AllowScanModeDowngrade bit',
         @DatabaseID,
         @SchemaName,
         @TableName,
         @IndexName,
         @MinLeafPages,
         @MaxPartitions,
         @TargetDensity,
         @ScanMode,
         @OutputMode,
         @IncludePhysicalStats,
         @AllowReadableSecondary,
         @MinPotentialMiB,
         @MinFragmentationPct,
         @MinStatsModifications,
         @MinStatsModificationPct,
         @LargeStatsModifications,
         @MaxInspectionPages,
         @MaxPartitionInspectionPages,
         @MaxCollectionSeconds,
         @AllowScanModeDowngrade;
END;
GO
