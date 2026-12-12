# Density-Aware Index Maintenance

**Assess the potential benefit of index maintenance before spending resources on it.**

Current procedure version: **0.1.1**.

For years, index maintenance jobs have relied on logical fragmentation thresholds to decide when to reorganize or rebuild an index. Fragmentation is worth considering, but so are page density, fill factor, the workload accessing the index, and the currency of its statistics.

`dbo.AssessIndexMaintenance` helps identify maintenance opportunities by bringing these measurements together. It estimates how many in-row leaf pages might be eliminated by improving density, accounts for the existing nominal fill factor, and assesses statistics independently of physical index characteristics.

It does not reorganize or rebuild indexes, update statistics, flush caches, or execute maintenance commands. Its review candidates are a starting point for investigation, not instructions to perform maintenance.

## Getting started

You don't need to reproduce the experiments behind this approach to use the procedure. Start with one of your own databases and see what it tells you.

1. Download [`dbo.AssessIndexMaintenance.sql`](dbo.AssessIndexMaintenance.sql).
2. Review the script and install it in a writable administrative database of your choice (for example, `DBMaintenance`). Run the script in that database; it does not select an installation database for you.
3. Run the following in autocommit mode, substituting your database names:

```sql
EXEC DBMaintenance.dbo.AssessIndexMaintenance
    @DBName = N'YourDatabase';
```

You only need one installation per instance. The procedure executes in the context of the specified target database, under the caller's permissions.

By default, it selects the 100 largest eligible index partitions with at least 1,000 in-row leaf pages, using `SAMPLED` physical inspection. These are **collection limits, not maintenance thresholds**. The statistics report is not subject to these size or partition-count limits.

The screening thresholds used to identify review candidates are also configurable. Changing them affects which objects appear in the condensed review list, not which partitions are inspected or how potential page savings are calculated.

> [!IMPORTANT]
> Physical inspection consumes CPU and I/O, can acquire locks, and can affect other workloads. Start with a small scope on a busy system. A limit of 100 partitions does not impose a limit on the number of pages read or the duration of collection.

### Just show me what needs attention

```sql
EXEC DBMaintenance.dbo.AssessIndexMaintenance
    @DBName = N'YourDatabase',
    @OutputMode = 2;
```

This returns just the review candidates. It suppresses the three diagnostic result sets, but does not bypass the work required to identify candidates. For a first assessment, use the default mode to verify collection coverage and examine the detailed results.

### Customize the review criteria

The default screening thresholds are starting points, not universal recommendations. You can override any combination of the five thresholds for an individual assessment without modifying the stored procedure:

```sql
EXEC DBMaintenance.dbo.AssessIndexMaintenance
    @DBName                   = N'YourDatabase',
    @OutputMode               = 2,
    @MinPotentialMiB          = 32,
    @MinFragmentationPct      = 50,
    @MinStatsModifications    = 5000,
    @MinStatsModificationPct  = 10,
    @LargeStatsModifications  = 250000;
```

This example lowers the minimum potential space savings while raising the bar for fragmentation and statistics review candidates. The values are illustrative, not recommended settings. Omitted parameters retain their default values. You could also store different sets of thresholds in a configuration table and pass them to the procedure for individual databases or workloads.

### Assess a specific table or index

```sql
EXEC DBMaintenance.dbo.AssessIndexMaintenance
    @DBName = N'YourDatabase',
    @SchemaName = N'dbo',
    @TableName = N'Orders',
    @MaxPartitions = 10;
```

Add `@IndexName` to narrow the index assessment further. The independent statistics report still includes statistics for the specified schema/table scope.

### Skip physical inspection

```sql
EXEC DBMaintenance.dbo.AssessIndexMaintenance
    @DBName = N'YourDatabase',
    @IncludePhysicalStats = 0;
```

This collects metadata, workload counters, and statistics properties without invoking `sys.dm_db_index_physical_stats`. Measured density, fragmentation, and potential page savings are unavailable. Neither index maintenance nor fill factor review candidates can be identified by the current screening rules without those measurements, but statistics review candidates can still be returned.

For a broader metadata and workload assessment, specify `@MinLeafPages = 1` and `@MaxPartitions = NULL`. This includes all eligible nonempty index partitions with at least one metadata leaf page, not every type of index or every database object.

### Assess a readable Availability Group secondary

Install the procedure in a writable administrative database on the instance where you want to collect the measurements. Connect to that instance using the appropriate application intent and permissions.

Start with `@IncludePhysicalStats = 0`, as in the previous example. If you need physical measurements, explicitly opt in:

```sql
EXEC DBMaintenance.dbo.AssessIndexMaintenance
    @DBName = N'YourDatabase',
    @AllowReadableSecondary = 1,
    @MaxPartitions = 10;
```

Physical inspection can interfere with REDO on a readable secondary. The opt-in acknowledges that risk; it does not eliminate it. Skipping physical inspection avoids the specific risk associated with the physical-stats function, not all possible collection overhead or locking.

Workload counters reflect local activity, so consider both primary and secondary workloads when evaluating maintenance benefits. Read-only standalone user databases can also be assessed.

## Interpreting the results

By default, the procedure returns four result sets:

| # | Result set | What to look for |
|---|---|---|
| 1 | Collection coverage | Confirm the database, replica role, scope, screening thresholds, selected partitions, measured partitions, and missing measurements. |
| 2 | Index assessment | Compare potential page savings with density, fragmentation, fill factor, and workload evidence. One row per selected index partition. |
| 3 | Statistics assessment | Review index and column statistics independently of physical index size and layout. |
| 4 | Review candidates | A shorter list of indexes and statistics that meet the current screening criteria. |

The collection coverage result set also includes the screening thresholds used for that execution, so saved assessment results retain this context even when different thresholds are used for different databases or subsequent assessments.

### A quick cheat sheet

| What you see | What to consider |
|---|---|
| Large `PotentialLeafMiB` and substantial scan activity | Investigate whether fewer pages would materially reduce workload resource consumption. |
| Large `ReservePotentialLeafMiB` | Consider reorganizing or rebuilding while retaining the existing fill factor, if benefits justify the cost. |
| Large `AdditionalPotentialMiB` or `REVIEW FILL FACTOR` | Review the existing fill factor and whether the workload uses the reserved space. |
| High fragmentation but little density improvement available | Investigate whether fragmentation is causing inefficient physical I/O. |
| Low density and frequent modifications throughout the key range | Determine whether reserved free space is beneficial before removing it. |
| Significant `StatsModifications` or `StatsModificationPct` | Investigate cardinality estimates and whether updating statistics alone would help. |
| Little expected benefit, or benefits unlikely to persist | Consider doing nothing. |

`allow_page_locks = 0` precludes reorganizing an index. Changing fill factor or restoring free space on already-full pages requires a rebuild. Consider locking, available space, logging, availability requirements, and maintenance costs when choosing an operation.

These are investigation guidelines, not automatic maintenance rules. In particular, `NULL` is not zero, and an empty candidate list is not proof that nothing needs attention.

### The review candidate result set

The procedure uses the following configurable **screening criteria**. All five thresholds can be overridden through input parameters; see [Parameters](#parameters) for their default values. These criteria identify opportunities for review, not maintenance operations to perform.

| Action | Screening criteria |
|---|---|
| `REVIEW INDEX MAINTENANCE` | Estimated reserve-aware leaf space savings of at least `@MinPotentialMiB`, **or** logical fragmentation of at least `@MinFragmentationPct` with a positive `range_scan_count`. |
| `REVIEW FILL FACTOR` | Additional estimated savings of at least `@MinPotentialMiB` (`PotentialLeafPages - ReservePotentialLeafPages`, converted to MiB). |
| `REVIEW STATISTICS UPDATE` | At least `@MinStatsModifications` modifications, **and** at least one of: a modification percentage of at least `@MinStatsModificationPct`, a modification count of at least `@LargeStatsModifications`, or zero rows in the statistics properties. Temporary statistics are excluded. |

The physical maintenance and fill factor screening criteria are evaluated per selected partition, not per index. The same `@MinPotentialMiB` threshold applies separately to reserve-aware savings and additional potential fill factor savings. The absolute modification count threshold (`@LargeStatsModifications`) bypasses the percentage requirement, not the minimum modification count requirement. One index partition can generate both index review actions, and its statistics may independently qualify for review. The list contains review candidates, not maintenance commands or a unique list of objects to maintain.

`PotentialMiB` and `PotentialReductionPct` depend on the action:

| Action | Meaning of the potential savings columns |
|---|---|
| `REVIEW INDEX MAINTENANCE` | Estimated reserve-aware leaf space savings. |
| `REVIEW FILL FACTOR` | The incremental savings above the reserve-aware estimate (the difference between the two packing scenarios). |
| `REVIEW STATISTICS UPDATE` | `NULL`; physical page savings are not estimated for statistics updates. |

Both percentages use the current measured leaf page count as the denominator. Use the detailed index assessment to see both packing scenarios together.

A fill factor review does not imply that free space is unnecessary or that the fill factor should be increased. The rule identifies opportunities to investigate targeting higher density; it does not identify every index that might benefit from a lower fill factor. Consider insert patterns, row expansion, page splits, and the persistence of any maintenance benefits. Also note that counters can reset or be unavailable, and a scan counter does not quantify the number of pages accessed.

The screening criteria are intended to reduce the amount of output to review; they are not replacements for traditional fragmentation-based maintenance thresholds.

### Understanding the page savings estimates

For a selected partition, the hypothetical number of leaf pages after packing is:

```text
Estimated leaf pages = CEILING(current leaf pages × current density / target density)
Potential leaf pages = MAX(0, current leaf pages − estimated leaf pages)
```

The procedure calculates two scenarios:

- `PotentialLeafPages` / `PotentialLeafMiB`: savings at the requested hypothetical target density, regardless of the existing fill factor.
- `ReservePotentialLeafPages` / `ReservePotentialLeafMiB`: savings at the lesser of the requested target density and the effective nominal fill factor (a fill factor of 0 is treated as 100).

`AdditionalPotentialMiB` is the difference between these two estimates. It can help identify indexes where the fill factor itself warrants investigation.

For example, consider an index containing 1,000,000 leaf pages, at 70% density, with a fill factor of 80. At a target density of 95%, the hypothetical savings are:

| Scenario | Potential leaf pages eliminated | Potential MiB |
|---|---:|---:|
| Target density of 95% | 263,157 | 2,055.91 |
| Reserve-aware target of 80% | 125,000 | 976.56 |

The difference is approximately 1,079 MiB. With the default screening thresholds, this partition would qualify for both `REVIEW INDEX MAINTENANCE` and `REVIEW FILL FACTOR`. Whether that additional space should be reclaimed depends on why it is free and whether the workload benefits from it.

The estimates are approximate. Fill factor is not the same as achievable density; actual packing depends on row size, compression, and page layout. Zero reserve-aware savings does not rule out useful physical maintenance. These are estimates of space within an index/database, not reductions in database file size or guarantees of memory or elapsed time savings.

## Parameters

| Parameter | Default | Description |
|---|---|---|
| `@DBName` | Required | Accessible, online user database on the local instance. |
| `@SchemaName` | `NULL` | Optional schema filter; also applies to statistics. |
| `@TableName` | `NULL` | Optional table filter; also applies to statistics. |
| `@IndexName` | `NULL` | Optional index name filter for the index assessment only. |
| `@MinLeafPages` | `1000` | Minimum metadata in-row leaf page count for inclusion in the index assessment. |
| `@MaxPartitions` | `100` | Maximum eligible partitions selected, largest first. `NULL` removes the count limit. |
| `@TargetDensity` | `95.00` | Hypothetical density used to estimate savings (greater than 0 and at most 100). Not a recommended fill factor or maintenance threshold. |
| `@ScanMode` | `'SAMPLED'` | `SAMPLED` or `DETAILED`. Sampled inspection can fall back to detailed inspection for smaller indexes or partitions. |
| `@OutputMode` | `0` | `0`: all four result sets; `1`: append review candidates to a caller-created `#AIMActionOutput` table, with no result sets; `2`: return only review candidates. |
| `@IncludePhysicalStats` | `1` | Set to `0` to skip physical inspection. Metadata, workload counters, and statistics are still collected within their respective scopes. |
| `@AllowReadableSecondary` | `0` | Set to `1` to permit physical inspection on a readable AG secondary. Not required when physical inspection is disabled. |
| `@MinPotentialMiB` | `128` | Minimum estimated MiB savings per partition for density or fill factor review, applied separately to each estimate. |
| `@MinFragmentationPct` | `30` | Minimum logical fragmentation percentage for review when range or table scans have been observed (`range_scan_count > 0`). |
| `@MinStatsModifications` | `1000` | Minimum modification count required for any statistics review candidate. |
| `@MinStatsModificationPct` | `5` | Modification percentage threshold for statistics review, relative to the row count at the last statistics update. |
| `@LargeStatsModifications` | `100000` | Absolute modification count threshold for statistics review regardless of modification percentage, subject to `@MinStatsModifications`. |

The parameters serve different purposes: collection limits and filters determine the scope of the assessment; `@TargetDensity` defines a hypothetical packing assumption; and the five screening thresholds determine which objects qualify for the review candidate list. None of these parameters instructs the procedure to perform maintenance.

For interactive use, choose `@OutputMode = 0` or `2`. Mode `1` is intended for the future wrapper and requires the caller to create a compatible `#AIMActionOutput` table in the same session before execution. It appends rows and does not clear the caller's table. The integration contract is subject to change; a consumer must distinguish the action categories and consolidate overlapping review rows before selecting maintenance. Execute outside explicit and implicit transactions.

`@LargeStatsModifications` must be greater than or equal to `@MinStatsModifications`. If you increase the latter beyond 100,000, you must also override the former.

## Requirements and permissions

Designed for the SQL Server Database Engine. The supporting experiments were performed on SQL Server 2025; the procedure has not been certified here against every version or edition. The `CREATE OR ALTER PROCEDURE` deployment syntax requires SQL Server 2016 SP1 or later; that is a syntax floor, not a tested compatibility guarantee. Azure SQL Database and other SQL platforms are not currently documented deployment targets.

Installation requires permission to create or alter the procedure in the administrative database. Execution requires permission to execute it, access the target database, and query the underlying catalogs and dynamic management views/functions. It runs as the caller, with no permission elevation. There is no requirement to enable `TRUSTWORTHY` or cross-database ownership chaining.

For comprehensive DMV access, review the following permissions as appropriate for your SQL Server version and security policy:

| Scope | SQL Server 2016–2019 | SQL Server 2022 and later |
|---|---|---|
| Server-level performance DMVs | `VIEW SERVER STATE` | `VIEW SERVER PERFORMANCE STATE` |
| Target database partition metadata | `VIEW DATABASE STATE`, `VIEW DEFINITION` | `VIEW DATABASE PERFORMANCE STATE`, `VIEW SECURITY DEFINITION` |

This is not a complete least-privilege grant script. Additional metadata visibility and statistics-column permissions may be required, including permissions for AG role discovery. In particular, `sys.dm_db_stats_properties` requires applicable permissions on the statistics columns or qualifying ownership/role membership. Validate with the actual account that will execute the procedure rather than relying solely on a `sysadmin` test. Limited metadata visibility may produce incomplete results.

See the Microsoft documentation for [physical stats](https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-db-index-physical-stats-transact-sql), [partition stats](https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-db-partition-stats-transact-sql), [index usage stats](https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-db-index-usage-stats-transact-sql), [operational stats](https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-db-index-operational-stats-transact-sql), and [statistics properties](https://learn.microsoft.com/en-us/sql/relational-databases/system-dynamic-management-views/sys-dm-db-stats-properties-transact-sql).

## Scope and limitations

- The index assessment is limited to in-row leaf pages of enabled, disk-based rowstore clustered and nonclustered indexes on user tables. It does not assess heaps, columnstore indexes, indexed views, memory-optimized indexes, or LOB/row-overflow compaction. The independent statistics report can include statistics on disk-based user tables outside the physical assessment scope.
- Metadata leaf counts are used to select the largest eligible partitions before inspection. The selected partitions are not necessarily those offering the greatest potential savings across the database.
- `SAMPLED` measurements are estimates; smaller objects can be inspected in detail even when sampling was requested. Avoid concurrent schema changes and index maintenance during collection where possible. The reports are not a transactionally consistent snapshot.
- Index usage counters and index statistics properties repeat across partitions; do not sum them across partitions. Operational counters are partition-specific and can have different reset lifetimes. Server startup time is context, not proof of when every counter began accumulating.
- The counters report activity, not necessarily its cost. Collect observations over representative intervals and account for resets. Missing usage counters do not establish inactivity. `leaf_allocation_count` is intentionally omitted because it did not behave as expected in the supporting experiments.
- Statistics modification counts concern changes to the leading statistics column, not necessarily distinct rows modified. Low sampling percentages or high modification counts do not prove inaccurate estimates. Incremental statistics are reported at the statistics-object level, not per partition. Temporary statistics are identified in the detailed statistics report.
- The assessment is local to the specified instance. Readable secondary measurements and primary measurements may differ. Reassess before using older observations to make maintenance decisions.

## Reproducing the experiments

The scripts used in the supporting article are available in the [experiments](experiments/) folder, along with setup instructions, execution order, and guidance for reproducing the results.

You do not need to run these experiments to use the assessment procedure. They are intended for dedicated test environments, not production systems.

## Where this is going

The objective is not to replace [Ola Hallengren's SQL Server Maintenance Solution](https://ola.hallengren.com/). `IndexOptimize` already provides a great deal of useful maintenance execution logic.

The next step is to develop a wrapper that consumes the assessment, consolidates potentially overlapping review candidates, and decides which indexes and statistics warrant attention and what to ask `IndexOptimize` to do. That work will be covered separately, using real-world examples in addition to the controlled experiments behind this procedure.

## Version history

### 0.1.1

- Exposed the five previously internal screening thresholds as optional input parameters: `@MinPotentialMiB`, `@MinFragmentationPct`, `@MinStatsModifications`, `@MinStatsModificationPct`, and `@LargeStatsModifications`.
- Retained the original default threshold values and candidate-selection logic. Existing calls using named parameters retain their previous screening behavior when the new parameters are omitted.
- Added documentation and an example demonstrating how to customize the review criteria.
- Added the effective screening thresholds to the collection coverage result set.
- Reordered the existing input parameters to group database, schema, table, and index filters together. Callers should always use named parameters.
  
### 0.1.0

- Initial version of `dbo.AssessIndexMaintenance`.

## Issues and feedback

Feedback and reproducible examples are welcome. When reporting an issue, include:

- SQL Server version, edition, and database compatibility level.
- Procedure version or GitHub commit, parameters used, and the exact error message (if applicable).
- Whether the target is standalone, an AG primary, or a readable secondary, and whether physical inspection was enabled.
- Relevant, sanitized coverage and assessment results, and a minimal reproduction if possible.

Please remove customer names, server/database names, sensitive filter definitions, and any other confidential information before posting results publicly.
