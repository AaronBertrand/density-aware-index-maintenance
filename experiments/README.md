# Index Density Lab

These scripts accompany the blog post [**Death to Defrag! Long Live Defrag!**](https://sqlblog.org/2026/12/14/death-to-defrag-long-live-defrag). They are intended to help reproduce the experiments in the post and explore the relationships between page density, logical fragmentation, fill factor, statistics, and the cost and benefit of index maintenance.

You do not need to run these experiments to use `dbo.AssessIndexMaintenance`. See the [main repository README](../README.md) for installation and usage instructions.

> [!WARNING]
> These scripts are for a dedicated, disposable SQL Server test instance only. They create and modify tables, rebuild and reorganize indexes, update statistics, and can consume substantial CPU, I/O, and disk space. The optional cold-buffer-pool tests clear clean buffers **instance-wide**, not just for the lab database. Do not run them in production or on an instance shared with important workloads.

## Test environment

The experiments in the article were performed on SQL Server 2025 CU7, with four logical CPUs, 32 GB of memory, and database compatibility level 170. The lab database is named `IndexDensityLab`.

Before getting started:

- Review the data and log file paths in the database creation script and adjust them for your instance. The original configuration allocates 16 GiB for data and 8 GiB for the log, with additional space needed for growth and potentially tempdb.
- Exclude the lab database from scheduled index and statistics maintenance. To reproduce the original logging conditions, also exclude it from scheduled database backups: the original experiments used FULL recovery without an initial database backup (pseudo-simple recovery). This is not a production recovery recommendation.
- Use an account with the necessary database, DMV, and Extended Events permissions. Some experiments require server-level permissions.
- Run the scripts in autocommit mode, without an open transaction. Keep each script in the same connection and execute complete batches, respecting any `GO` separators.
- Disable actual execution plan capture during timed experiments. Inspect plans separately where appropriate.

## Scripts and execution order

Run the first two scripts in order. The subsequent experiments use the lab created by those scripts and can generally be run independently. Preserve the original seed and read-test tables.

| Script | Purpose |
|---|---|
| `00-create-database.sql` | Create `IndexDensityLab` and configure the database. |
| `01-create-test-indexes.sql` | Create the seed and four equivalent data sets with different physical layouts. Verify the resulting page density and logical fragmentation. |
| `02-measure-workload.sql` | Compare full scans, ordered full scans, range seeks, and batched point seeks across the four index layouts. |
| `03-maintenance-costs.sql` | Compare independent maintenance treatments, measuring both query performance before and after maintenance and the resources consumed by maintenance itself. |
| `03-reset-maintenance.sql` | Remove only the seven maintenance experiment tables so the preceding experiment can be repeated. |
| `04-fill-factor.sql` | Compare fill factors of 100, 90, and 80 under append-only and interleaved insert patterns, tracking page usage, row-moving splits, and read/write performance. |
| `05-statistics.sql` | Demonstrate how updating statistics alone can improve a query plan without changing the physical characteristics of an index. |

### 02 – Measuring workload performance

The default configuration runs seven randomized trials with a warm SQL Server buffer pool. Save the result sets, including the physical characteristics, individual trials, and summary statistics.

To repeat the experiment with a cold SQL Server buffer pool, explicitly enable both of these options at the top of the script:

```sql
@Cold                         bit = 1,
@AllowInstanceWideBufferFlush bit = 1
```

A cold SQL Server buffer pool does not imply cold operating system or storage caches. A warm run that incurs physical reads is not an entirely memory-resident test.

### 03 – Maintenance costs and benefits

The seven treatments are independent, not cumulative. Each starts with a newly constructed copy and freshly updated index statistics. Compare each treatment with its own baseline.

The safe default is seven warm-buffer-pool trials. To reproduce the initial experiment in the article, use:

```sql
@Trials                       int = 7,
@RunCold                      bit = 1,
@AllowInstanceWideBufferFlush bit = 1
```

The two subsequent runs in the article focused on maintenance cost repeatability, using one warm trial (`@Trials = 1`, `@RunCold = 0`, `@AllowInstanceWideBufferFlush = 0`). Save all results and run `03-reset-maintenance.sql` before each repetition.

Note that the rebuilds are offline, nonresumable, and single-threaded. File I/O counters measure file activity; they do not directly measure the volume of transaction log records generated.

### 04 – The fill factor complication

The default experiment performs three repetitions, starting with 500,000 rows per table and inserting another 100,000 rows in ten committed batches. It measures row-moving split events across all B-tree levels.

The script also contains an optional configuration for a separate leaf-only validation run (`@LeafOnly = 1`). Keep the results of this validation separate from the primary experiment, particularly when comparing timings.

### 05 – The statistics complication

This experiment deliberately creates stale statistics to demonstrate how a poor cardinality estimate can affect plan selection. It is not intended to suggest that automatic statistics updates normally fail.

Save the result grids, execution plans, and `SET STATISTICS IO/TIME` messages as appropriate. The script expects its experiment-specific table not to exist before it runs.

## Assessing the lab

Once you have created the test indexes, you can use the assessment procedure from the root of this repository to explore the results. Install it in a writable administrative database, then run (substituting the installation database if necessary):

```sql
EXEC DBMaintenance.dbo.AssessIndexMaintenance
     @DBName = N'IndexDensityLab',
     @MinLeafPages = 1000,
     @MaxPartitions = NULL,
     @SchemaName = N'dbo',
     @TargetDensity = 95.00,
     @ScanMode = 'DETAILED';
```

The default screening thresholds may exclude some deliberately small lab examples. Review the detailed results as well as the condensed list. You can lower `@MinPotentialMiB` for the lab without changing the estimates themselves. See the [main README](../README.md#parameters) for the available parameters and their defaults.

## Interpreting and preserving results

Your results will vary with SQL Server version, hardware, storage, configuration, and concurrent activity. The objective is to isolate the effects of individual characteristics and operations, not to reproduce the exact timings in the article.

Save the environment details, physical measurements, raw trials, summaries, and relevant plans before resetting or dropping any experiment tables. Check that the data sets and query results are equivalent, that the measured layouts match the intended comparisons, and that invalid trials are excluded from summaries. Compare both the benefits of maintenance and what it costs to obtain them.

These experiments isolate individual operations; they do not simulate a busy, concurrent production workload. Use the results to inform further testing, not to establish universal maintenance thresholds.

## Cleanup

After saving your results, verify that no experiment-specific Extended Events sessions remain running. If you no longer need the lab, drop the `IndexDensityLab` database after confirming that it contains only disposable test data. The assessment procedure, if installed in a separate administrative database, is not part of the lab cleanup.
