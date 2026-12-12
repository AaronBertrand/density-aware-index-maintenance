/* 01-create-test-indexes.sql */

IF DB_NAME() <> N'IndexDensityLab' OR @@TRANCOUNT <> 0
BEGIN;
  THROW 50001, 'Use the dedicated IndexDensityLab database.', 1;
END;

CREATE TABLE dbo.IDL_Seed
(
  id int NOT NULL PRIMARY KEY CLUSTERED
     WITH (FILLFACTOR = 100),
  filler char(200) NOT NULL
);

CREATE TABLE dbo.IDL_Dense
(
  id int NOT NULL PRIMARY KEY CLUSTERED
     WITH (FILLFACTOR = 100),
  filler char(200) NOT NULL
);

CREATE TABLE dbo.IDL_Sparse
(
  id int NOT NULL PRIMARY KEY CLUSTERED
     WITH (FILLFACTOR = 100),
  filler char(200) NOT NULL
);

CREATE TABLE dbo.IDL_Fragmented
(
  id int NOT NULL PRIMARY KEY CLUSTERED
     WITH (FILLFACTOR = 100),
  filler char(200) NOT NULL
);

CREATE TABLE dbo.IDL_Matched
(
  id int NOT NULL PRIMARY KEY CLUSTERED
     WITH (FILLFACTOR = 100),
  filler char(200) NOT NULL
);

DECLARE @Rows int = 500000, 
        @Passes int = 32;

;WITH d(n) AS
(
  SELECT n FROM (VALUES
    (0),(1),(2),(3),(4),(5),(6),(7),(8),(9)) AS v(n)
), n AS
(
  SELECT TOP (@Rows) id = CONVERT(int, 
         ROW_NUMBER() OVER (ORDER BY (SELECT NULL)))
    FROM d AS a CROSS JOIN d AS b 
   CROSS JOIN d AS c CROSS JOIN d AS e 
   CROSS JOIN d AS f CROSS JOIN d AS g
)
INSERT dbo.IDL_Seed(id, filler)
SELECT id, REPLICATE(CHAR(64 + id % 26), 200)
  FROM n OPTION (MAXDOP 1);

INSERT dbo.IDL_Dense
SELECT id, filler FROM dbo.IDL_Seed OPTION (MAXDOP 1);

INSERT dbo.IDL_Sparse
SELECT id, filler FROM dbo.IDL_Seed OPTION (MAXDOP 1);

INSERT dbo.IDL_Matched
SELECT id, filler FROM dbo.IDL_Seed OPTION (MAXDOP 1);

ALTER INDEX ALL ON dbo.IDL_Dense REBUILD
 WITH (FILLFACTOR = 100, MAXDOP = 1, DATA_COMPRESSION = NONE);

ALTER INDEX ALL ON dbo.IDL_Sparse REBUILD
 WITH (FILLFACTOR = 50, MAXDOP = 1, DATA_COMPRESSION = NONE);

/*
  Each pass introduces keys distributed throughout the existing 
  key space. No assumption is made about the final density or 
  fragmentation: the physical stats decide.
*/

DECLARE @Pass int = 0;

WHILE @Pass < @Passes
BEGIN
  INSERT dbo.IDL_Fragmented(id, filler)
  SELECT id, filler
    FROM dbo.IDL_Seed
   WHERE id % @Passes = @Pass
  OPTION (MAXDOP 1);

  SET @Pass += 1;
END;

/*
  Match the actual leaf density of the fragmented table,
  not its fill factor.
*/

DECLARE @Target         decimal(19,4),
        @Measured       decimal(19,4),
        @BestDifference decimal(19,4) = 100.0,
        @Center         int,
        @FF             int,
        @BestFF         int,
        @sql            nvarchar(max);

SELECT @Target = CONVERT(decimal(19,4), 
                 avg_page_space_used_in_percent)
  FROM sys.dm_db_index_physical_stats
       (DB_ID(), OBJECT_ID(N'dbo.IDL_Fragmented'), 
        1, 1, 'DETAILED')
 WHERE index_level = 0
   AND alloc_unit_type_desc = N'IN_ROW_DATA';

SET @Center = CONVERT(int, ROUND(@Target, 0));
SET @FF = CASE WHEN @Center < 5 THEN 1 ELSE @Center - 4 END;

WHILE @FF <= 100 AND @FF <= @Center + 4
BEGIN
  SET @sql = N'ALTER INDEX ALL ON dbo.IDL_Matched REBUILD
    WITH (FILLFACTOR = ' + CONVERT(nvarchar(3), @FF) + N',
    MAXDOP = 1, DATA_COMPRESSION = NONE);';

  EXEC sys.sp_executesql @sql;

  SELECT @Measured = CONVERT(decimal(19,4), 
                     avg_page_space_used_in_percent)
    FROM sys.dm_db_index_physical_stats
         (DB_ID(), OBJECT_ID(N'dbo.IDL_Matched'), 
          1, 1, 'DETAILED')
    WHERE index_level = 0
      AND alloc_unit_type_desc = N'IN_ROW_DATA';

  IF ABS(@Measured - @Target) < @BestDifference
  BEGIN
    SELECT @BestFF = @FF,
           @BestDifference = ABS(@Measured - @Target);
  END;

  IF @BestDifference <= 0.5 BREAK;

  SET @FF += 1;
END;

SET @sql = N'ALTER INDEX ALL ON dbo.IDL_Matched REBUILD
  WITH (FILLFACTOR = ' + CONVERT(nvarchar(3), @BestFF) + N',
  MAXDOP = 1, DATA_COMPRESSION = NONE);';

EXEC sys.sp_executesql @sql;

/*
  Equalize statistics to isolate physical layout
  (one index per table).
*/

UPDATE STATISTICS dbo.IDL_Dense      WITH FULLSCAN;
UPDATE STATISTICS dbo.IDL_Sparse     WITH FULLSCAN;
UPDATE STATISTICS dbo.IDL_Fragmented WITH FULLSCAN;
UPDATE STATISTICS dbo.IDL_Matched    WITH FULLSCAN;

/*
  Validate identical rows in both directions.
  PK uniqueness makes set equality sufficient.
  This warms the buffer pool.
*/

DECLARE @Table sysname,
        @Variants cursor;

SET @Variants = CURSOR FAST_FORWARD FOR
    SELECT [name]
      FROM sys.tables
     WHERE [schema_id] = SCHEMA_ID(N'dbo')
       AND [name] IN
       (
         N'IDL_Dense',
         N'IDL_Sparse',
         N'IDL_Fragmented',
         N'IDL_Matched'
       );

OPEN @Variants;

FETCH NEXT FROM @Variants INTO @Table;

WHILE @@FETCH_STATUS = 0
BEGIN
  SET @sql = N'IF EXISTS
  (
    SELECT id, filler FROM dbo.IDL_Seed
    EXCEPT
    SELECT id, filler FROM dbo.' + QUOTENAME(@Table) + N'
  )
  OR EXISTS
  (
    SELECT id, filler FROM dbo.' + QUOTENAME(@Table) + N'
    EXCEPT
    SELECT id, filler FROM dbo.IDL_Seed
  )
  THROW 50005, ''Data mismatch'', 1;';

  EXEC sys.sp_executesql @sql;

  FETCH NEXT FROM @Variants INTO @Table;
END;

CLOSE @Variants; DEALLOCATE @Variants;

/* Verify the resulting physical characteristics. */

SELECT [table] = t.[name], 
       i.fill_factor, 
       depth       = ips.index_depth, 
       [rows]      = ips.record_count,
       pages       = ips.page_count, 
       avg_frag    = CONVERT(decimal(5,2),
                     ips.avg_fragmentation_in_percent), 
       avg_density = CONVERT(decimal(5,2),
                     ips.avg_page_space_used_in_percent),
       avg_fragment_size = CONVERT(decimal(19,2),
                     ips.avg_fragment_size_in_pages), 
       leaf_mb     = CONVERT(decimal(19,2), 
                     ips.page_count / 128.0)
  FROM sys.tables AS t
 INNER JOIN sys.indexes AS i 
    ON i.[object_id] = t.[object_id] 
 CROSS APPLY sys.dm_db_index_physical_stats
       (DB_ID(), t.[object_id], 1, 1, 'DETAILED') AS ips
 WHERE t.[name] IN 
       (
         N'IDL_Dense', 
         N'IDL_Sparse', 
         N'IDL_Fragmented', 
         N'IDL_Matched'
       )
   AND i.index_id = 1
   AND SCHEMA_NAME(t.[schema_id]) = N'dbo'
   AND ips.index_level = 0 
   AND ips.alloc_unit_type_desc = N'IN_ROW_DATA'
 ORDER BY t.[name];
