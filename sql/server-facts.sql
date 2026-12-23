-- ============================================================================
-- server-facts.sql - read-only snapshot of SQL Server facts relevant to
--                    1C:Enterprise workloads. Requires VIEW SERVER STATE and
--                    read access to msdb for the backup/jobs sections.
-- Output: single result set (section, fact_key, fact_value). Every section is
--         a separate GO batch, so one failing section does not kill the rest.
-- ============================================================================

SET NOCOUNT ON;

IF OBJECT_ID('tempdb..#snap') IS NOT NULL DROP TABLE #snap;
CREATE TABLE #snap (section NVARCHAR(50), fact_key NVARCHAR(120), fact_value NVARCHAR(MAX));
GO

-- ---------------------------------------------------------------------------
-- 1. Server identity and start time
-- ---------------------------------------------------------------------------
BEGIN TRY
    INSERT #snap VALUES
        ('server', 'sql_version',  CAST(SERVERPROPERTY('ProductVersion') AS NVARCHAR(120))),
        ('server', 'sql_edition',  CAST(COALESCE(CAST(SERVERPROPERTY('EditionName') AS NVARCHAR(120)), CAST(SERVERPROPERTY('Edition') AS NVARCHAR(120))) AS NVARCHAR(120))),
        ('server', 'sql_patch',    CAST(SERVERPROPERTY('ProductLevel')     AS NVARCHAR(60)));

    INSERT #snap
    SELECT 'server', 'cpu_count', CAST(cpu_count AS NVARCHAR(20))
    FROM sys.dm_os_sys_info;

    INSERT #snap
    SELECT 'server', 'physical_memory_mb', CAST(CAST(physical_memory_kb AS BIGINT) / 1024 AS NVARCHAR(20))
    FROM sys.dm_os_sys_info;

    INSERT #snap
    SELECT 'server', 'sql_start',
           CAST(CONVERT(NVARCHAR(19), sqlserver_start_time, 120) AS NVARCHAR(40))
    FROM sys.dm_os_sys_info;
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- 2. Instance configuration (the knobs that matter for 1C)
-- ---------------------------------------------------------------------------
BEGIN TRY
    INSERT #snap
    SELECT 'config', 'max_memory_mb', CAST(value_in_use AS NVARCHAR(30))
    FROM sys.configurations WHERE name = N'max server memory (MB)';

    INSERT #snap
    SELECT 'config', 'min_memory_mb', CAST(value_in_use AS NVARCHAR(30))
    FROM sys.configurations WHERE name = N'min server memory (MB)';

    INSERT #snap
    SELECT 'config', 'maxdop', CAST(value_in_use AS NVARCHAR(30))
    FROM sys.configurations WHERE name = N'max degree of parallelism';

    INSERT #snap
    SELECT 'config', 'cost_threshold', CAST(value_in_use AS NVARCHAR(30))
    FROM sys.configurations WHERE name = N'cost threshold for parallelism';
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- 3. tempdb layout
-- ---------------------------------------------------------------------------
BEGIN TRY
    INSERT #snap
    SELECT 'tempdb', 'tempdb_files', CAST(COUNT(*) AS NVARCHAR(10))
    FROM tempdb.sys.database_files
    WHERE type_desc = N'ROWS' AND state_desc <> N'OFFLINE';

    INSERT #snap
    SELECT 'tempdb', 'tempdb_files_equal',
           CASE WHEN COUNT(DISTINCT size) <= 1 THEN '1' ELSE '0' END
    FROM tempdb.sys.database_files
    WHERE type_desc = N'ROWS' AND state_desc <> N'OFFLINE';

    INSERT #snap
    SELECT 'tempdb', 'tempdb_size_mb',
           CAST(CAST(SUM(CAST(size AS BIGINT)) * 8 / 1024 AS BIGINT) AS NVARCHAR(20))
    FROM tempdb.sys.database_files
    WHERE state_desc <> N'OFFLINE';

    INSERT #snap
    SELECT 'tempdb', 'tempdb_percent_growth_files',
           CAST(SUM(CASE WHEN is_percent_growth = 1 THEN 1 ELSE 0 END) AS NVARCHAR(10))
    FROM tempdb.sys.database_files
    WHERE state_desc <> N'OFFLINE';
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- 4. Buffer pool: page life expectancy
-- ---------------------------------------------------------------------------
BEGIN TRY
    INSERT #snap
    SELECT 'server', 'page_life_expectancy', CAST(cntr_value AS NVARCHAR(20))
    FROM sys.dm_os_performance_counters
    WHERE counter_name = N'Page life expectancy' AND instance_name = N'';
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- 5. Wait statistics (shares of the significant total)
-- ---------------------------------------------------------------------------
BEGIN TRY
    -- Benign waits excluded from the denominator (common practice set)
    DECLARE @waits TABLE (wait_type NVARCHAR(120), wait_time_ms BIGINT);
    INSERT @waits
    SELECT wait_type, wait_time_ms
    FROM sys.dm_os_wait_stats
    WHERE wait_time_ms > 0
      AND wait_type NOT IN (
            N'BROKER_TASK_STOP', N'BROKER_TO_FLUSH', N'BROKER_EVENTHANDLER',
            N'BROKER_RECEIVE_WAITFOR', N'BROKER_TRANSMITTER', N'CLR_AUTO_EVENT',
            N'CLR_MANUAL_EVENT', N'DIRTY_PAGE_POLL', N'DISPATCHER_QUEUE_SEMAPHORE',
            N'HADR_CLUSAPI_CALL', N'HADR_FILESTREAM_IOMGR_IOCOMPLETION',
            N'HADR_LOGCAPTURE_WAIT', N'HADR_TIMER_TASK', N'LAZYWRITER_SLEEP',
            N'LOGMGR_QUEUE', N'ONDEMAND_TASK_QUEUE', N'QDS_ASYNC_QUEUE',
            N'QDS_CLEANUP_STALE_QUERIES_TASK_MAIN_LOOP_SLEEP',
            N'QDS_PERSIST_TASK_MAIN_LOOP_SLEEP', N'QDS_SHUTDOWN_QUEUE',
            N'REQUEST_FOR_DEADLOCK_SEARCH', N'RESOURCE_QUEUE',
            N'SERVER_IDLE_CHECK_POLL', N'SLEEP_BPOOL_FLUSH', N'SLEEP_DBSTARTUP',
            N'SLEEP_DCOM_STARTUP', N'SLEEP_SYSTEMTASK', N'SLEEP_TASK',
            N'SLEEP_TEMPDB_STARTUP', N'SOS_WORK_DISPATCHER',
            N'SP_SERVER_DIAGNOSTICS_SLEEP', N'SQLTRACE_BUFFER_FLUSH',
            N'SQLTRACE_INCREMENTAL_FLUSH_SLEEP', N'SQLTRACE_WAIT_ENTRIES',
            N'UCS_SESSION_REGISTRATION', N'WAIT_FOR_RESULTS', N'WAITFOR',
            N'XE_DISPATCHER_WAIT', N'XE_LIVE_TARGET_TVF', N'XE_TIMER_EVENT');

    DECLARE @total BIGINT = (SELECT SUM(wait_time_ms) FROM @waits);

    INSERT #snap
    SELECT 'waits', 'waits_cxpacket_pct',
           CAST(CAST(SUM(wait_time_ms) * 100.0 / NULLIF(@total, 0) AS INT) AS NVARCHAR(20))
    FROM @waits WHERE wait_type = N'CXPACKET';

    INSERT #snap
    SELECT 'waits', 'waits_pageiolatch_pct',
           CAST(CAST(SUM(wait_time_ms) * 100.0 / NULLIF(@total, 0) AS INT) AS NVARCHAR(20))
    FROM @waits WHERE wait_type IN (N'PAGEIOLATCH_SH', N'PAGEIOLATCH_EX', N'PAGEIOLATCH_UP');
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- 6. File I/O latency (user databases, aggregated per database)
--    Each insert carries its own CTE - a second insert cannot reuse one.
-- ---------------------------------------------------------------------------
BEGIN TRY
    ;WITH fs AS (
        SELECT vfs.database_id,
               SUM(vfs.io_stall_read_ms)  AS stall_r,
               SUM(vfs.num_of_reads)      AS nr,
               SUM(vfs.io_stall_write_ms) AS stall_w,
               SUM(vfs.num_of_writes)     AS nw
        FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS vfs
        WHERE vfs.database_id > 4
          AND (vfs.num_of_reads + vfs.num_of_writes) > 0
        GROUP BY vfs.database_id
    )
    INSERT #snap
    SELECT 'files', 'file_read_stall_max_ms',
           CAST(CAST(ISNULL(MAX(stall_r * 1.0 / NULLIF(nr, 0)), -1) AS INT) AS NVARCHAR(20))
    FROM fs;
END TRY
BEGIN CATCH END CATCH;

BEGIN TRY
    ;WITH fs AS (
        SELECT vfs.database_id,
               SUM(vfs.io_stall_write_ms) AS stall_w,
               SUM(vfs.num_of_writes)     AS nw
        FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS vfs
        WHERE vfs.database_id > 4
          AND vfs.num_of_writes > 0
        GROUP BY vfs.database_id
    )
    INSERT #snap
    SELECT 'files', 'file_write_stall_max_ms',
           CAST(CAST(ISNULL(MAX(stall_w * 1.0 / NULLIF(nw, 0)), -1) AS INT) AS NVARCHAR(20))
    FROM fs;
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- 7. User database settings (aggregated counts)
-- ---------------------------------------------------------------------------
BEGIN TRY
    INSERT #snap
    SELECT 'perdb', 'db_count', CAST(COUNT(*) AS NVARCHAR(10))
    FROM sys.databases WHERE database_id > 4 AND source_database_id IS NULL;

    INSERT #snap
    SELECT 'perdb', 'db_recovery_simple_count', CAST(COUNT(*) AS NVARCHAR(10))
    FROM sys.databases
    WHERE database_id > 4 AND source_database_id IS NULL AND recovery_model_desc = N'SIMPLE';

    INSERT #snap
    SELECT 'perdb', 'db_autoshrink_on_count', CAST(COUNT(*) AS NVARCHAR(10))
    FROM sys.databases
    WHERE database_id > 4 AND source_database_id IS NULL AND is_auto_shrink_on = 1;

    INSERT #snap
    SELECT 'perdb', 'db_autoclose_on_count', CAST(COUNT(*) AS NVARCHAR(10))
    FROM sys.databases
    WHERE database_id > 4 AND source_database_id IS NULL AND is_auto_close_on = 1;

    INSERT #snap
    SELECT 'perdb', 'db_autoupdstats_off_count', CAST(COUNT(*) AS NVARCHAR(10))
    FROM sys.databases
    WHERE database_id > 4 AND source_database_id IS NULL AND is_auto_update_stats_on = 0;

    INSERT #snap
    SELECT 'perdb', 'db_percent_growth_files_count',
           CAST(SUM(CASE WHEN mf.is_percent_growth = 1 THEN 1 ELSE 0 END) AS NVARCHAR(10))
    FROM sys.master_files AS mf
    WHERE mf.database_id > 4;
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- 8. Backup freshness (msdb; skipped silently when msdb is not readable)
-- ---------------------------------------------------------------------------
BEGIN TRY
    ;WITH lastb AS (
        SELECT bs.database_name,
               MAX(CASE WHEN bs.type = 'D' THEN bs.backup_finish_date END) AS full_dt,
               MAX(CASE WHEN bs.type = 'L' THEN bs.backup_finish_date END) AS log_dt
        FROM msdb.dbo.backupset AS bs
        WHERE bs.database_name IN (
            SELECT name FROM sys.databases
            WHERE database_id > 4 AND source_database_id IS NULL)
        GROUP BY bs.database_name
    ),
    dbs AS (
        SELECT name, recovery_model_desc
        FROM sys.databases
        WHERE database_id > 4 AND source_database_id IS NULL
    )
    INSERT #snap
    SELECT 'perdb', 'db_full_backup_age_max_h',
           CAST(CAST(ISNULL(MAX(
               CASE WHEN b.full_dt IS NULL THEN 100000.0
                    ELSE DATEDIFF(HOUR, b.full_dt, GETDATE()) * 1.0 END), 100000.0) AS INT)
           AS NVARCHAR(20))
    FROM dbs AS d LEFT JOIN lastb AS b ON b.database_name = d.name;
END TRY
BEGIN CATCH END CATCH;

BEGIN TRY
    ;WITH lastb AS (
        SELECT bs.database_name,
               MAX(CASE WHEN bs.type = 'L' THEN bs.backup_finish_date END) AS log_dt
        FROM msdb.dbo.backupset AS bs
        WHERE bs.database_name IN (
            SELECT name FROM sys.databases
            WHERE database_id > 4 AND source_database_id IS NULL)
        GROUP BY bs.database_name
    ),
    dbs AS (
        SELECT name, recovery_model_desc
        FROM sys.databases
        WHERE database_id > 4 AND source_database_id IS NULL
    )
    INSERT #snap
    SELECT 'perdb', 'db_log_backup_age_max_h',
           CAST(CAST(ISNULL(MAX(
               CASE WHEN d.recovery_model_desc = N'FULL'
                     THEN CASE WHEN b.log_dt IS NULL THEN 100000.0
                               ELSE DATEDIFF(HOUR, b.log_dt, GETDATE()) * 1.0 END
               END), -1) AS INT)
           AS NVARCHAR(20))
    FROM dbs AS d LEFT JOIN lastb AS b ON b.database_name = d.name;
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- 9. Last successful DBCC CHECKDB (SQL Agent history; best effort)
-- ---------------------------------------------------------------------------
BEGIN TRY
    ;WITH ckdt AS (
        SELECT CAST(
                   CAST(jh.run_date AS CHAR(8)) + ' ' +
                   STUFF(STUFF(RIGHT('000000' + CAST(jh.run_time AS VARCHAR(6)), 6), 3, 0, ':'), 6, 0, ':')
                   AS DATETIME) AS finished
        FROM msdb.dbo.sysjobs AS j
        JOIN msdb.dbo.sysjobsteps    AS st ON st.job_id = j.job_id
        JOIN msdb.dbo.sysjobhistory  AS jh ON jh.job_id = j.job_id AND jh.step_id = st.step_id
        WHERE jh.run_status = 1
          AND (st.command LIKE '%CHECKDB%' OR jh.message LIKE '%CHECKDB%')
    )
    INSERT #snap
    SELECT 'perdb', 'db_checkdb_age_max_h',
           CAST(CAST(ISNULL(MAX(DATEDIFF(HOUR, finished, GETDATE())), 100000.0) AS INT) AS NVARCHAR(20))
    FROM ckdt;
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- ---------------------------------------------------------------------------
-- 10. Extended: trace flags
-- ---------------------------------------------------------------------------
BEGIN TRY
    DECLARE @tf TABLE (TraceFlag INT, Status INT, [Global] INT, [Session] INT);
    INSERT @tf EXEC ('DBCC TRACESTATUS(-1) WITH NO_INFOMSGS');

    INSERT #snap
    SELECT 'ext', 'x_trace_flags', CAST(COUNT(*) AS NVARCHAR(10)) FROM @tf;

    INSERT #snap
    SELECT 'ext', 'x_trace_flags_list',
           ISNULL(STUFF((SELECT ', TF' + CAST(TraceFlag AS NVARCHAR(10))
                         FROM @tf ORDER BY TraceFlag
                         FOR XML PATH('')), 1, 2, ''), '');
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- 11. Extended: memory pressure (buffer pool vs target, memory grants)
-- ---------------------------------------------------------------------------
BEGIN TRY
    INSERT #snap
    SELECT 'ext', 'x_total_memory_mb', CAST(CAST(cntr_value / 1024 AS BIGINT) AS NVARCHAR(20))
    FROM sys.dm_os_performance_counters
    WHERE counter_name = N'Total Server Memory (KB)' AND instance_name = N'';
END TRY
BEGIN CATCH END CATCH;

BEGIN TRY
    INSERT #snap
    SELECT 'ext', 'x_target_memory_mb', CAST(CAST(cntr_value / 1024 AS BIGINT) AS NVARCHAR(20))
    FROM sys.dm_os_performance_counters
    WHERE counter_name = N'Target Server Memory (KB)' AND instance_name = N'';
END TRY
BEGIN CATCH END CATCH;

BEGIN TRY
    ;WITH mem AS (
        SELECT
            SUM(CASE WHEN counter_name = N'Total Server Memory (KB)' THEN cntr_value END) AS tot,
            SUM(CASE WHEN counter_name = N'Target Server Memory (KB)' THEN cntr_value END) AS tgt
        FROM sys.dm_os_performance_counters
        WHERE counter_name IN (N'Total Server Memory (KB)', N'Target Server Memory (KB)')
          AND instance_name = N''
    )
    INSERT #snap
    SELECT 'ext', 'x_buffer_pool_pct',
           CAST(CAST(tot * 100.0 / NULLIF(tgt, 0) AS DECIMAL(5, 1)) AS NVARCHAR(20))
    FROM mem;
END TRY
BEGIN CATCH END CATCH;

BEGIN TRY
    INSERT #snap
    SELECT 'ext', 'x_memory_grants_pending', CAST(cntr_value AS NVARCHAR(20))
    FROM sys.dm_os_performance_counters
    WHERE counter_name = N'Memory Grants Pending' AND instance_name = N'';
END TRY
BEGIN CATCH END CATCH;

BEGIN TRY
    INSERT #snap
    SELECT 'ext', 'x_memory_grants_outstanding', CAST(cntr_value AS NVARCHAR(20))
    FROM sys.dm_os_performance_counters
    WHERE counter_name = N'Memory Grants Outstanding' AND instance_name = N'';
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- 12. Extended: runtime snapshot (blocking, long queries, sessions)
-- ---------------------------------------------------------------------------
BEGIN TRY
    INSERT #snap
    SELECT 'ext', 'x_blocked_requests', CAST(COUNT(*) AS NVARCHAR(10))
    FROM sys.dm_exec_requests WHERE blocking_session_id <> 0;

    INSERT #snap
    SELECT 'ext', 'x_max_blocking_wait_ms', CAST(CAST(ISNULL(MAX(wait_time), 0) AS INT) AS NVARCHAR(20))
    FROM sys.dm_exec_requests WHERE blocking_session_id <> 0;

    INSERT #snap
    SELECT 'ext', 'x_long_queries_5s', CAST(COUNT(*) AS NVARCHAR(10))
    FROM sys.dm_exec_requests
    WHERE elapsed_time > 5000 AND session_id <> @@SPID;

    INSERT #snap
    SELECT 'ext', 'x_user_sessions', CAST(COUNT(*) AS NVARCHAR(10))
    FROM sys.dm_exec_sessions WHERE is_user_process = 1;
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- 13. Extended: database properties sweep
-- ---------------------------------------------------------------------------
BEGIN TRY
    INSERT #snap
    SELECT 'ext', 'x_page_verify_nonchecksum_count', CAST(COUNT(*) AS NVARCHAR(10))
    FROM sys.databases
    WHERE database_id > 4 AND source_database_id IS NULL
      AND page_verify_option_desc <> N'CHECKSUM';
END TRY
BEGIN CATCH END CATCH;

BEGIN TRY
    INSERT #snap
    SELECT 'ext', 'x_collation_mismatch_count', CAST(COUNT(*) AS NVARCHAR(10))
    FROM sys.databases
    WHERE database_id > 4 AND source_database_id IS NULL
      AND collation_name <> CAST(SERVERPROPERTY('Collation') AS NVARCHAR(150));
END TRY
BEGIN CATCH END CATCH;

BEGIN TRY
    INSERT #snap
    SELECT 'ext', 'x_compat_outdated_count', CAST(COUNT(*) AS NVARCHAR(10))
    FROM sys.databases
    WHERE database_id > 4 AND source_database_id IS NULL
      AND compatibility_level < 120;
END TRY
BEGIN CATCH END CATCH;

BEGIN TRY
    INSERT #snap
    SELECT 'ext', 'x_trustworthy_on_count', CAST(COUNT(*) AS NVARCHAR(10))
    FROM sys.databases
    WHERE database_id > 4 AND source_database_id IS NULL
      AND is_trustworthy_on = 1;
END TRY
BEGIN CATCH END CATCH;

BEGIN TRY
    INSERT #snap
    SELECT 'ext', 'x_stats_async_off_count', CAST(COUNT(*) AS NVARCHAR(10))
    FROM sys.databases
    WHERE database_id > 4 AND source_database_id IS NULL
      AND is_auto_update_stats_async_on = 0;
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- 14. Extended: query store (SQL Server 2016+; silently skipped on older)
-- ---------------------------------------------------------------------------
BEGIN TRY
    INSERT #snap
    SELECT 'ext', 'x_qstore_off_count', CAST(COUNT(*) AS NVARCHAR(10))
    FROM sys.databases
    WHERE database_id > 4 AND source_database_id IS NULL
      AND is_query_store_on = 0;
END TRY
BEGIN CATCH END CATCH;
GO

-- ---------------------------------------------------------------------------
-- Result
-- ---------------------------------------------------------------------------
SELECT section, fact_key, fact_value
FROM #snap
ORDER BY section, fact_key;
