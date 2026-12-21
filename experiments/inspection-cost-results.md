# Inspection cost: issue #1

SQL Server 2025 lab results, December 21, 2026. Thanks to Erik Darling for the [original reproduction](https://github.com/AaronBertrand/density-aware-index-maintenance/issues/1).

## Reproduce

1. On an isolated test instance, install AIM 0.1.2 in `DBMaintenance` and create a disposable database named `AIM012Regression`.
2. Execute setup and baseline metadata from [test_issue_1.sql](test_issue_1.sql). Keep the tables intact; the numbered tests can also be run before the measurement experiment. Run setup only once.
3. Run [test_inspection_cost.sql](test_inspection_cost.sql) with its default warm-cache settings. The reusable script derives estimates from current metadata and primes the test tables; the original measurements used known allocation counts and already-cached data.
4. Optionally set both `@ColdCache` and `@AllowInstanceWideBufferFlush` to `1` and rerun **only on an isolated instance**. `DBCC DROPCLEANBUFFERS` affects the instance, not just the test database. This makes the SQL Server buffer pool cold, not necessarily storage caches. Checkpoint and eviction are outside the measured interval.
5. Review per-pass and aggregate outputs. Keep other activity out of the lab database. Remove the disposable objects when finished.

Each table/mode combination was measured three times per cache condition. The order of scan modes alternated by pass. The measured function call was scoped to the clustered index and first partition; only the in-row leaf result was consumed. The script uses request-level counter deltas and data file I/O counter deltas; the latter can include concurrent activity. Timings and counters include some instrumentation overhead. These are isolated function measurements, not total AIM runtime.

## Allocation metadata

| Table | Leaf pages | In-row used | LOB used | Overflow used | Total used |
|---|---:|---:|---:|---:|---:|
| LobNone | 1,053 | 1,057 | 0 | 0 | 1,057 |
| LobBig | 1,177 | 1,181 | 40,002 | 0 | 41,183 |
| OverflowData | 2,000 | 2,006 | 0 | 2,002 | 4,008 |

## Warm buffer pool (means of three passes)

| Table | Mode | Estimated pages | Logical reads | Physical reads | File read MiB | CPU ms | Elapsed ms |
|---|---|---:|---:|---:|---:|---:|---:|
| LobBig | DETAILED | 41,183 | 41,213 | 0 | 0 | 17.33 | 17.08 |
| LobBig | SAMPLED | 1,582 | 1,612 | 0 | 0 | 3.67 | 3.61 |
| LobNone | DETAILED | 1,057 | 1,071 | 0 | 0 | 1.67 | 1.26 |
| LobNone | SAMPLED | 1,057 | 1,071 | 0 | 0 | 1.00 | 1.44 |
| OverflowData | DETAILED | 4,008 | 4,036 | 0 | 0 | 2.00 | 2.00 |
| OverflowData | SAMPLED | 4,008 | 4,036 | 0 | 0 | 2.00 | 1.81 |

## Cold buffer pool (means of three passes)

| Table | Mode | Estimated pages | Logical reads | Physical reads | File read requests | File read MiB | CPU ms | Elapsed ms |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| LobBig | DETAILED | 41,183 | 41,213 | 41,192.67 | 5,163.67 | 321.82 | 388.67 | 930.92 |
| LobBig | SAMPLED | 1,582 | 1,612 | 1,593 | 564 | 12.45 | 32.67 | 51.30 |
| LobNone | DETAILED | 1,057 | 1,071 | 1,065 | 141 | 8.32 | 9.67 | 23.12 |
| LobNone | SAMPLED | 1,057 | 1,071 | 1,065 | 141 | 8.32 | 9.67 | 21.55 |
| OverflowData | DETAILED | 4,008 | 4,036 | 4,019 | 516 | 31.40 | 34.33 | 65.48 |
| OverflowData | SAMPLED | 4,008 | 4,036 | 4,019 | 520.33 | 31.43 | 31.67 | 68.87 |

Logical reads were identical across all passes for each table/mode. The estimate was within 2% of observed logical reads and 1% of cold physical pages and mean file read volume (relative to observations). Reported in-row density was invariant: LobBig 95.08%, LobNone 96.89%, OverflowData 62.28%; fragmentation was 0.00% throughout. The larger LOB allocation was sampled while the small in-row allocation was below the sampling threshold. For LobBig, cold SAMPLED reduced physical read volume by 96.1%, file read requests by 89.1%, CPU by 91.6%, and elapsed time by 94.5%.

## Functional validation

The 11 guardrail scenarios produced expected results, including independent statistics screening and mode 1/2 informational messages. An instrumented copy additionally exercised deadline expiration (one inspection completed, two skipped); it is not the release procedure. Four side-by-side comparisons with 0.1.1 and all new limits disabled returned no unexpected candidate differences, including one intentional change to fragmentation-only reason text. Existing detailed measurements and calculations matched in the tested lab.

## Limitations

These observations support the estimation model for these three objects, but are not a guaranteed error bound. Larger in-row and row-overflow allocation units, other index structures, storage systems, builds, and concurrent workloads may behave differently. The finite defaults are configurable policy choices, not validated universally safe limits. The procedure charges estimated page equivalents, not actual reads, and cannot interrupt an in-progress physical inspection.
