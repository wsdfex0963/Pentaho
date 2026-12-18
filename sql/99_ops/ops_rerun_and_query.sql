/* =====================================================================
   ops_rerun_and_query.sql  日常維運小抄（重跑 / 補跑 / 手動指定日期 / 查 Log / 重寄信）
   ---------------------------------------------------------------------
   ★ 使用方式：反白要用的那一段再按 F5（整檔按 F5 不會執行任何東西）
   JOB_CODE：B360_S360_D / H360_CUSTGROUP_KPI / H360_MONTH_CHECK
   ===================================================================== */
USE [H360_WORK];
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
SET NOEXEC ON;   -- 防呆：整檔執行時只編譯不執行（最後一行會再打開）
GO


/* =====================================================================
   A. 每天看一眼：每支 Job 最近一次結果
   ===================================================================== */
SELECT * FROM dbo.vw_ETL_LAST_RUN ORDER BY JOB_CODE;
GO


/* =====================================================================
   B. 重跑 / 補跑
   ---------------------------------------------------------------------
   B1. 照今天重跑（跟排程跑的一模一樣，會寄信）
   ===================================================================== */
EXEC dbo.usp_ETL_Run @JobCode = 'B360_S360_D';
GO

/* B2. 假裝是某一天跑（補跑歷史）：@RunDate = 當時「排程那天」的日期
       例：補 11/20（週五）那次月檔檢核 → 推出 CUT_MONTH = 202610 */
EXEC dbo.usp_ETL_Run @JobCode = 'H360_MONTH_CHECK', @RunDate = '2026-11-20';
GO

/* B3. 只跑不寄信（測試 / 驗證用），跑完看 RUN_ID */
DECLARE @RunId bigint;
EXEC dbo.usp_ETL_Run @JobCode = 'H360_CUSTGROUP_KPI', @SendMail = 0, @RunId = @RunId OUTPUT;
SELECT @RunId AS RUN_ID;
GO

/* B4. 透過 SQL Agent 立刻跑一次（等同排程觸發，TRIGGER_TYPE 會記 AGENT） */
EXEC msdb.dbo.sp_start_job @job_name = N'ETL_B360_S360_D';
GO


/* =====================================================================
   C. 手動指定日期參數（自動推算不對、或要指定某一天時）
   ---------------------------------------------------------------------
   規則：MANUAL_VALUE 有值且 MANUAL_VALID_UNTIL >= 今天 → 用手動值，過期自動回到自動推算
         所以「忘了清」也只會影響到 MANUAL_VALID_UNTIL 那天為止
   ===================================================================== */
-- C1. 看某支 Job 有哪些日期參數、規則是什麼
SELECT JOB_CODE, SORT_NO, PARAM_NAME, PARAM_RULE, RULE_ARG, MANUAL_VALUE, MANUAL_VALID_UNTIL, DESCRIPTION
FROM   dbo.ETL_DATE_PARAM
WHERE  JOB_CODE = 'B360_S360_D'
ORDER BY SORT_NO;
GO

-- C2. 指定今天有效的手動值 → 跑 → 清掉
UPDATE dbo.ETL_DATE_PARAM
SET    MANUAL_VALUE = '20261210', MANUAL_VALID_UNTIL = CAST(GETDATE() AS date),
       UPDATED_BY = SUSER_SNAME(), UPDATED_AT = SYSDATETIME()
WHERE  JOB_CODE = 'B360_S360_D' AND PARAM_NAME = 'CUR_DATE';

EXEC dbo.usp_ETL_Run @JobCode = 'B360_S360_D';

UPDATE dbo.ETL_DATE_PARAM
SET    MANUAL_VALUE = NULL, MANUAL_VALID_UNTIL = NULL,
       UPDATED_BY = SUSER_SNAME(), UPDATED_AT = SYSDATETIME()
WHERE  JOB_CODE = 'B360_S360_D' AND PARAM_NAME = 'CUR_DATE';
GO

-- C3. 找出目前還有效的手動值（避免有人設了忘記）
SELECT JOB_CODE, PARAM_NAME, MANUAL_VALUE, MANUAL_VALID_UNTIL, UPDATED_BY, UPDATED_AT
FROM   dbo.ETL_DATE_PARAM
WHERE  MANUAL_VALUE IS NOT NULL;
GO


/* =====================================================================
   D. 查某一次執行的全部紀錄（把 RUN_ID 換掉）
   ===================================================================== */
DECLARE @RunId bigint = (SELECT MAX(RUN_ID) FROM dbo.ETL_RUN_LOG);   -- 預設最近一次

SELECT * FROM dbo.ETL_RUN_LOG    WHERE RUN_ID = @RunId;      -- 摘要 / 錯誤 / 寄信狀態
SELECT * FROM dbo.ETL_RUN_DETAIL WHERE RUN_ID = @RunId       -- 明細：PARAM 日期參數 → STEP 步驟 → CHECK 檢核
ORDER BY CASE ITEM_TYPE WHEN 'PARAM' THEN 1 WHEN 'STEP' THEN 2 ELSE 3 END, ITEM_GROUP, SORT_NO;
GO

-- D2. 最近 30 次執行（含失敗原因）
SELECT TOP (30) RUN_ID, JOB_CODE, RUN_DATE, TRIGGER_TYPE, STATUS, DURATION_SEC, WARN_CNT,
       SUMMARY_MSG, ERROR_MSG, MAIL_STATUS, RUN_BY
FROM   dbo.ETL_RUN_LOG
ORDER BY RUN_ID DESC;
GO

-- D3. 最近一次的 WARN 項目
SELECT r.RUN_ID, r.JOB_CODE, d.ITEM_GROUP, d.ITEM_NAME, d.DIM2, d.DIM3, d.DIM4, d.DIM5,
       d.CUR_VALUE, d.PRE_VALUE, d.DIFF_VALUE, d.DIFF_PCT, d.MSG
FROM   dbo.vw_ETL_LAST_RUN r
JOIN   dbo.ETL_RUN_DETAIL d ON d.RUN_ID = r.RUN_ID
WHERE  d.ITEM_TYPE = 'CHECK' AND d.STATUS = 'WARN'
ORDER BY r.JOB_CODE, d.ITEM_GROUP, d.SORT_NO;
GO


/* =====================================================================
   E. 趨勢：同一個檢核項目歷次的數字（資料品質追蹤）
   ---------------------------------------------------------------------
   ITEM_GROUP ：B360_S360_D       → S360_KPI / B360_KPI / DAILY_CNT
                H360_CUSTGROUP_KPI→ KPI_DAY_VS_MONTHEND / KPI_CONSISTENCY
                H360_MONTH_CHECK  → MONTH_CNT
   ===================================================================== */
SELECT l.RUN_ID, l.RUN_DATE, l.STATUS AS RUN_STATUS, d.DATA_DATE, d.PRE_DATA_DATE,
       d.ITEM_NAME, d.CUR_VALUE, d.PRE_VALUE, d.DIFF_PCT, d.STATUS
FROM   dbo.ETL_RUN_DETAIL d
JOIN   dbo.ETL_RUN_LOG l ON l.RUN_ID = d.RUN_ID
WHERE  l.JOB_CODE   = 'H360_MONTH_CHECK'
  AND  d.ITEM_TYPE  = 'CHECK'
  AND  d.ITEM_GROUP = 'MONTH_CNT'
  AND  l.STATUS IN ('SUCCESS', 'WARN')
ORDER BY d.ITEM_NAME, d.DATA_DATE DESC;
GO


/* =====================================================================
   F. 信件
   ===================================================================== */
-- F1. 預覽某次的信（不寄）：回傳主旨 + HTML，HTML 可存成 .html 用瀏覽器開
EXEC dbo.usp_ETL_SendMail @RunId = 123, @Preview = 1;
GO

-- F2. 重寄某次的信（例如當時 Database Mail 掛掉）
EXEC dbo.usp_ETL_SendMail @RunId = 123;
GO

-- F3. 信到底有沒有寄出去（Database Mail 佇列狀態）
SELECT TOP (30) l.RUN_ID, l.JOB_CODE, l.MAIL_SUBJECT, l.MAIL_STATUS,
       m.sent_status, m.sent_date, m.recipients, lg.description AS mail_error
FROM   dbo.ETL_RUN_LOG l
LEFT JOIN msdb.dbo.sysmail_allitems m ON m.mailitem_id = l.MAIL_ITEM_ID
LEFT JOIN msdb.dbo.sysmail_event_log lg ON lg.mailitem_id = l.MAIL_ITEM_ID AND lg.event_type = 'error'
ORDER BY l.RUN_ID DESC;
GO


/* =====================================================================
   G. 改設定（不用改程式，改表就好）
   ===================================================================== */
-- G1. 改收件人 / 只在失敗時寄信
UPDATE dbo.ETL_JOB_CONFIG
SET    MAIL_TO = N'<收件人1>;<收件人2>', MAIL_CC = NULL,
       MAIL_ON_SUCCESS = 1, MAIL_ON_FAIL = 1,
       UPDATED_BY = SUSER_SNAME(), UPDATED_AT = SYSDATETIME()
WHERE  JOB_CODE = 'B360_S360_D';
GO

-- G2. 設定變動警示門檻：本期 vs 前期 變動超過 ±20% 標 WARN（NULL = 不判斷變動%）
UPDATE dbo.ETL_JOB_CONFIG
SET    WARN_DIFF_PCT = 20, UPDATED_BY = SUSER_SNAME(), UPDATED_AT = SYSDATETIME()
WHERE  JOB_CODE = 'B360_S360_D';
GO

-- G3. 暫停某支 Job（usp_ETL_Run 會直接報錯，不會跑）
UPDATE dbo.ETL_JOB_CONFIG
SET    IS_ENABLED = 0, UPDATED_BY = SUSER_SNAME(), UPDATED_AT = SYSDATETIME()
WHERE  JOB_CODE = 'H360_MONTH_CHECK';
GO


/* =====================================================================
   H. SQL Agent 端
   ===================================================================== */
-- H1. Agent Job 歷程（step_id = 1 那筆的 message 會帶 RUN_ID=n：錯誤原因）
SELECT TOP (30) j.name, j.enabled,
       msdb.dbo.agent_datetime(h.run_date, h.run_time) AS run_at,
       CASE h.run_status WHEN 1 THEN 'OK' WHEN 0 THEN 'FAIL' ELSE CAST(h.run_status AS varchar(10)) END AS run_status,
       h.message
FROM   msdb.dbo.sysjobhistory h
JOIN   msdb.dbo.sysjobs j ON j.job_id = h.job_id
WHERE  j.name LIKE N'ETL[_]%' AND h.step_id = 1
ORDER BY h.instance_id DESC;
GO

-- H2. 啟用 / 停用排程（也可以改 90_agent\create_agent_jobs.sql 的 @EnableJobs 重跑）
EXEC msdb.dbo.sp_update_job @job_name = N'ETL_B360_S360_D', @enabled = 1;
GO


SET NOEXEC OFF;
GO
