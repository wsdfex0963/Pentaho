/* =====================================================================
   create_agent_jobs.sql  把 Pentaho 排程搬到 SQL Server Agent
   ---------------------------------------------------------------------
   對照 Manage_Schedules.xlsx：
   ┌──────────────────────────┬───────────────────────────┬────────────────────────────┐
   │ SQL Agent Job            │ 原 Pentaho Schedule       │ 頻率                       │
   ├──────────────────────────┼───────────────────────────┼────────────────────────────┤
   │ ETL_B360_S360_D          │ test_B360_S360_D_mail     │ 每週六 08:30               │
   │ ETL_H360_CUSTGROUP_KPI   │ test_H360_CustGroup_KPI   │ 每週三 08:00               │
   │ ETL_H360_MONTH_CHECK     │ test_B360M_S360M_T360_L360│ 每月第四個週五 08:00       │
   └──────────────────────────┴───────────────────────────┴────────────────────────────┘
   每支 Job 只有 1 個步驟：EXEC H360_WORK.dbo.usp_ETL_Run @JobCode = '...';
   成功 / 失敗信由 usp_ETL_Run 寄；@Operator 有填的話，Job 失敗時 Agent 也會再通知一次（寄信失敗時的備援）

   可重複執行：同名 Job 會先刪掉再建（歷程會一起清掉）
   ★ 預設建立為「停用」：手動測試 OK、Pentaho 排程停掉後，再把 @EnableJobs 改 1 重跑本檔
   ===================================================================== */
USE [msdb];
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

DECLARE @EnableJobs bit     = 0;              -- 0 = 先建立但停用；1 = 啟用
DECLARE @Owner      sysname = SUSER_SNAME();  -- 建議改成固定的服務帳號或 sa，避免人員異動後 Job 失效
DECLARE @Operator   sysname = NULL;           -- msdb.dbo.sysoperators.name，沒有就留 NULL
DECLARE @Database   sysname = N'H360_WORK';
DECLARE @NotifyLevel int    = CASE WHEN @Operator IS NULL THEN 0 ELSE 2 END;   -- 2 = 失敗時通知 Operator

DECLARE @Jobs TABLE
(
    JOB_NAME      sysname,
    JOB_CODE      varchar(50),
    DESCR         nvarchar(500),
    SCHED_NAME    sysname,
    FREQ_TYPE     int,   -- 8 = 每週、32 = 每月(相對)
    FREQ_INTERVAL int,   -- 每週：1日 2一 4二 8三 16四 32五 64六；每月相對：1日 2一 … 6五 7六
    FREQ_RELATIVE int,   -- 每月相對：1 第一、2 第二、4 第三、8 第四、16 最後
    START_TIME    int    -- HHMMSS
);

INSERT INTO @Jobs VALUES
 (N'ETL_B360_S360_D',        'B360_S360_D',        N'B360_S360日檔檢核（原 Pentaho：test_B360_S360_D_mail）',     N'ETL_每週六_0830',          8, 64, 0, 83000),
 (N'ETL_H360_CUSTGROUP_KPI', 'H360_CUSTGROUP_KPI', N'H360客群統計檢核（原 Pentaho：test_H360_CustGroup_KPI）',     N'ETL_每週三_0800',          8,  8, 0, 80000),
 (N'ETL_H360_MONTH_CHECK',   'H360_MONTH_CHECK',   N'H360月檔檢核（原 Pentaho：test_B360M_S360M_T360_L360）',      N'ETL_每月第四個週五_0800', 32,  6, 8, 80000);

DECLARE @JobName sysname, @JobCode varchar(50), @Descr nvarchar(500), @SchedName sysname,
        @FreqType int, @FreqInterval int, @FreqRelative int, @StartTime int,
        @Cmd nvarchar(max), @StepName sysname, @ScheduleId int;

DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT * FROM @Jobs;
OPEN c;
FETCH NEXT FROM c INTO @JobName, @JobCode, @Descr, @SchedName, @FreqType, @FreqInterval, @FreqRelative, @StartTime;

WHILE @@FETCH_STATUS = 0
BEGIN
    IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @JobName)
        EXEC msdb.dbo.sp_delete_job @job_name = @JobName, @delete_unused_schedule = 1;

    EXEC msdb.dbo.sp_add_job
         @job_name                   = @JobName,
         @enabled                    = @EnableJobs,
         @description                = @Descr,
         @owner_login_name           = @Owner,
         @notify_level_eventlog      = 2,                                   -- 失敗寫 Windows 事件檢視器
         @notify_level_email         = @NotifyLevel,
         @notify_email_operator_name = @Operator;

    SET @StepName = N'執行 usp_ETL_Run ' + @JobCode;
    SET @Cmd      = N'EXEC dbo.usp_ETL_Run @JobCode = N''' + @JobCode + N''';';

    EXEC msdb.dbo.sp_add_jobstep
         @job_name          = @JobName,
         @step_id           = 1,
         @step_name         = @StepName,
         @subsystem         = N'TSQL',
         @database_name     = @Database,
         @command           = @Cmd,
         @on_success_action = 1,      -- 成功：結束並回報成功
         @on_fail_action    = 2,      -- 失敗：結束並回報失敗
         @retry_attempts    = 0;

    EXEC msdb.dbo.sp_add_schedule
         @schedule_name          = @SchedName,
         @enabled                = 1,
         @freq_type              = @FreqType,
         @freq_interval          = @FreqInterval,
         @freq_subday_type       = 1,           -- 只在指定時間跑一次
         @freq_relative_interval = @FreqRelative,
         @freq_recurrence_factor = 1,           -- 每 1 週 / 每 1 個月
         @active_start_time      = @StartTime,
         @schedule_id            = @ScheduleId OUTPUT;

    EXEC msdb.dbo.sp_attach_schedule @job_name = @JobName, @schedule_id = @ScheduleId;
    EXEC msdb.dbo.sp_add_jobserver   @job_name = @JobName, @server_name = N'(local)';

    FETCH NEXT FROM c INTO @JobName, @JobCode, @Descr, @SchedName, @FreqType, @FreqInterval, @FreqRelative, @StartTime;
END;

CLOSE c;
DEALLOCATE c;

/* 確認：Job、排程、下次執行時間 */
SELECT  j.name           AS JOB_NAME,
        j.enabled        AS JOB_ENABLED,
        s.name           AS SCHEDULE_NAME,
        js.next_run_date AS NEXT_RUN_DATE,
        js.next_run_time AS NEXT_RUN_TIME,
        st.command       AS STEP_COMMAND
FROM    msdb.dbo.sysjobs j
JOIN    msdb.dbo.sysjobschedules js ON js.job_id = j.job_id
JOIN    msdb.dbo.sysschedules s     ON s.schedule_id = js.schedule_id
JOIN    msdb.dbo.sysjobsteps st     ON st.job_id = j.job_id AND st.step_id = 1
WHERE   j.name LIKE N'ETL[_]%'
ORDER BY j.name;
GO
