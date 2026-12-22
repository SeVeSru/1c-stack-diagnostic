-- ============================================================================
-- deep-facts.sql - optional deep analysis of ONE selected 1C database.
-- Executed by sqlcmd with -d <database>, so the current context is the target
-- database. Read-only. Requires VIEW DEFINITION in the database.
-- Output: single result set (section, fact_key, fact_value).
-- ============================================================================

SET NOCOUNT ON;

IF OBJECT_ID('tempdb..#deep') IS NOT NULL DROP TABLE #deep;
CREATE TABLE #deep (section NVARCHAR(50), fact_key NVARCHAR(120), fact_value NVARCHAR(MAX));

DECLARE @dbid int = DB_ID();
INSERT #deep SELECT 'deep', 'deep_db_name', DB_NAME();
INSERT #deep SELECT 'deep', 'deep_compat_level', CAST(compatibility_level AS NVARCHAR(10)) FROM sys.databases WHERE database_id = @dbid;
INSERT #deep SELECT 'deep', 'deep_recovery_model', recovery_model_desc FROM sys.databases WHERE database_id = @dbid;
GO

-- ---------------------------------------------------------------------------
-- 1. Sizes
-- ---------------------------------------------------------------------------
BEGIN TRY
    INSERT #deep
    SELECT 'deep', 'deep_total_size_mb',
           CAST(CAST(SUM(reserved_page_count) * 8 / 1024 AS BIGINT) AS NVARCHAR(20))
    FROM sys.dm_db_partition_stats;

    INSERT #deep
    SELECT 'deep', 'deep_index_size_mb',
           CAST(CAST(SUM(CASE WHEN index_id > 1 THEN used_page_count ELSE 0 END) * 8 / 1024 AS BIGINT) AS NVARCHAR(20))
    FROM sys.dm_db_partition_stats;
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- 2. Index fragmentation (SAMPLED, indexes from 128 pages)
-- ---------------------------------------------------------------------------
DECLARE @dbid int = DB_ID();
BEGIN TRY
    ;WITH fr AS (
        SELECT ips.avg_fragmentation_in_percent AS frag_pct
        FROM sys.dm_db_index_physical_stats(@dbid, NULL, NULL, NULL, 'SAMPLED') AS ips
        WHERE ips.index_id > 0
          AND ips.page_count >= 128
    )
    INSERT #deep
    SELECT 'deep', 'deep_index_frag_max_pct',
           CAST(CAST(ISNULL(MAX(frag_pct), 0) AS DECIMAL(6,1)) AS NVARCHAR(20))
    FROM fr;
END TRY
BEGIN CATCH END CATCH;

BEGIN TRY
    ;WITH fr AS (
        SELECT ips.avg_fragmentation_in_percent AS frag_pct
        FROM sys.dm_db_index_physical_stats(@dbid, NULL, NULL, NULL, 'SAMPLED') AS ips
        WHERE ips.index_id > 0
          AND ips.page_count >= 128
    )
    INSERT #deep
    SELECT 'deep', 'deep_index_frag_over30_count',
           CAST(COUNT(*) AS NVARCHAR(10))
    FROM fr WHERE frag_pct > 30;
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- 3. Statistics staleness (user tables, more than 10000 rows)
-- ---------------------------------------------------------------------------
BEGIN TRY
    ;WITH st AS (
        SELECT sp.last_updated, sp.modification_counter
        FROM sys.stats AS s
        JOIN sys.objects AS o ON o.object_id = s.object_id AND o.is_ms_shipped = 0
        CROSS APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) AS sp
        WHERE sp.rows > 10000
    )
    INSERT #deep
    SELECT 'deep', 'deep_stats_stale_7d_count',
           CAST(COUNT(*) AS NVARCHAR(10))
    FROM st
    WHERE last_updated < DATEADD(DAY, -7, GETDATE())
      AND modification_counter > 0;
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- 4. Tables outside the 1C naming convention (1C tables start with '_')
-- ---------------------------------------------------------------------------
BEGIN TRY
    ;WITH nt AS (
        SELECT o.name,
               SUM(ps.reserved_page_count) * 8 / 1024 AS size_mb
        FROM sys.objects AS o
        JOIN sys.dm_db_partition_stats AS ps ON ps.object_id = o.object_id
        WHERE o.is_ms_shipped = 0
          AND LEFT(o.name, 1) <> '_'
        GROUP BY o.name
        HAVING SUM(ps.reserved_page_count) * 8 / 1024 >= 1024
    )
    INSERT #deep
    SELECT 'deep', 'deep_non1c_tables_over1gb_count', CAST(COUNT(*) AS NVARCHAR(10)) FROM nt;
END TRY
BEGIN CATCH END CATCH;

BEGIN TRY
    ;WITH nt AS (
        SELECT o.name,
               SUM(ps.reserved_page_count) * 8 / 1024 AS size_mb
        FROM sys.objects AS o
        JOIN sys.dm_db_partition_stats AS ps ON ps.object_id = o.object_id
        WHERE o.is_ms_shipped = 0
          AND LEFT(o.name, 1) <> '_'
        GROUP BY o.name
        HAVING SUM(ps.reserved_page_count) * 8 / 1024 >= 1024
    )
    INSERT #deep
    SELECT TOP (1) 'deep', 'deep_non1c_top_table',
           name + ' (' + CAST(size_mb AS NVARCHAR(20)) + ' MB)'
    FROM nt ORDER BY size_mb DESC;
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- ---------------------------------------------------------------------------
-- 5. 1C workload profile (table classification by platform naming)
-- ---------------------------------------------------------------------------
BEGIN TRY
    ;WITH by_obj AS (
        SELECT ps.object_id,
               SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.row_count ELSE 0 END) AS total_rows,
               SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.reserved_page_count ELSE 0 END) * 8 / 1024 AS data_mb,
               SUM(CASE WHEN ps.index_id > 1 THEN ps.used_page_count ELSE 0 END) * 8 / 1024 AS index_mb
        FROM sys.dm_db_partition_stats AS ps
        GROUP BY ps.object_id
    ),
    categorized AS (
        SELECT t.object_id, t.name,
               CASE
                    WHEN t.name LIKE '%\_VT%' ESCAPE '\' THEN 'tabular_section'

                    WHEN t.name LIKE '\_Reference%' ESCAPE '\'       THEN 'reference'
                    WHEN t.name LIKE '\_DocumentJournal%' ESCAPE '\' THEN 'document_journal'
                    WHEN t.name LIKE '\_Document%' ESCAPE '\'        THEN 'document'

                    WHEN t.name LIKE '\_AccumRgT%' ESCAPE '\'        THEN 'accumreg_totals'
                    WHEN t.name LIKE '\_AccumRgOpt%' ESCAPE '\'      THEN 'accumreg_totals'
                    WHEN t.name LIKE '\_AccumRgChngR%' ESCAPE '\'    THEN 'accumreg_movements'
                    WHEN t.name LIKE '\_AccumRgDl%' ESCAPE '\'       THEN 'accumreg_movements'
                    WHEN t.name LIKE '\_AccumRg%' ESCAPE '\'         THEN 'accumreg_movements'

                    WHEN t.name LIKE '\_InfoRgChngR%' ESCAPE '\'     THEN 'inforeg'
                    WHEN t.name LIKE '\_InfoRgSL%' ESCAPE '\'        THEN 'inforeg'
                    WHEN t.name LIKE '\_InfoRgSF%' ESCAPE '\'        THEN 'inforeg'
                    WHEN t.name LIKE '\_InfoRg%' ESCAPE '\'          THEN 'inforeg'

                    WHEN t.name LIKE '\_AccRgChngR%' ESCAPE '\'      THEN 'accreg'
                    WHEN t.name LIKE '\_AccRgED%' ESCAPE '\'         THEN 'accreg'
                    WHEN t.name LIKE '\_AccRgAT%' ESCAPE '\'         THEN 'accreg'
                    WHEN t.name LIKE '\_AccRgCT%' ESCAPE '\'         THEN 'accreg'
                    WHEN t.name LIKE '\_AccRg%' ESCAPE '\'           THEN 'accreg'

                    WHEN t.name LIKE '\_CalcRgChngR%' ESCAPE '\'     THEN 'calcreg'
                    WHEN t.name LIKE '\_CalcRgActPer%' ESCAPE '\'    THEN 'calcreg'
                    WHEN t.name LIKE '\_CalcRgRecalc%' ESCAPE '\'    THEN 'calcreg'
                    WHEN t.name LIKE '\_CalcRgDR%' ESCAPE '\'        THEN 'calcreg'
                    WHEN t.name LIKE '\_CalcRg%' ESCAPE '\'          THEN 'calcreg'

                    WHEN t.name LIKE '\_Chrc%' ESCAPE '\'            THEN 'chrc'
                    WHEN t.name LIKE '\_Acc%' ESCAPE '\'             THEN 'accchrt'
                    WHEN t.name LIKE '\_Enum%' ESCAPE '\'            THEN 'enum'
                    WHEN t.name LIKE '\_Const%' ESCAPE '\'           THEN 'const'

                    WHEN t.name LIKE '\_Node%' ESCAPE '\'            THEN 'platform_other'
                    WHEN t.name LIKE '\_Sequence%' ESCAPE '\'        THEN 'platform_other'
                    WHEN t.name LIKE '\_Task%' ESCAPE '\'            THEN 'platform_other'
                    WHEN t.name LIKE '\_BProc%' ESCAPE '\'           THEN 'platform_other'
                    WHEN t.name LIKE '\_BPRg%' ESCAPE '\'            THEN 'platform_other'

                    WHEN t.name LIKE '\_%' ESCAPE '\'                THEN 'platform_other'
                    ELSE 'non_1c'
               END AS category
        FROM sys.objects AS t
        WHERE t.is_ms_shipped = 0
    ),
    agg AS (
        SELECT c.category,
               COUNT(*) AS tables_count,
               ISNULL(SUM(b.total_rows), 0) AS total_rows,
               ISNULL(SUM(b.data_mb), 0) AS data_mb,
               ISNULL(SUM(b.index_mb), 0) AS index_mb
        FROM categorized AS c
        LEFT JOIN by_obj AS b ON b.object_id = c.object_id
        GROUP BY c.category
    )
    INSERT #deep
    SELECT 'deep', 'deep_1c_' + category,
           CAST(tables_count AS NVARCHAR(20)) + ' tables / '
           + CAST(total_rows AS NVARCHAR(30)) + ' rows / '
           + CAST(data_mb AS NVARCHAR(20)) + ' MB data + '
           + CAST(index_mb AS NVARCHAR(20)) + ' MB indexes'
    FROM agg;
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- Result
-- ---------------------------------------------------------------------------
SELECT section, fact_key, fact_value
FROM #deep
ORDER BY section, fact_key;
