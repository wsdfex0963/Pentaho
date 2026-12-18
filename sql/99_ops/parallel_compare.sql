/* =====================================================================
   parallel_compare.sql  新舊並行比對（停掉 Pentaho 排程前，建議至少跑一輪）
   ---------------------------------------------------------------------
   H360 客群統計（有寫目標表 H360_SUMMARY / DM）：
     1. 週三 Pentaho 照常跑完 → 馬上執行【Step 1】把 Pentaho 的結果備份起來
     2. 執行【Step 2】新流程跑一次（不寄信），它會覆蓋 H360_SUMMARY / DM 同一批日期
     3. 執行【Step 3】兩邊 EXCEPT 互比，兩個結果都是 0 筆 = 完全一致
   B360_S360 日檔 / H360 月檔（只檢核、不寫目標表）：
     → 執行【Step 4】列出新流程的檢核數字，跟同一天 Pentaho 寄的信逐項對
   全部對完 → 【Step 5】清掉備份表

   ★ 反白一段一段執行（整檔按 F5 不會執行任何東西）
   ===================================================================== */
USE [H360_WORK];
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO
SET NOEXEC ON;   -- 防呆：整檔執行時只編譯不執行（最後一行會再打開）
GO


/* =====================================================================
   Step 1. 備份 Pentaho 跑出來的結果（Pentaho 跑完後、新流程跑之前執行）
   ===================================================================== */
DROP TABLE IF EXISTS dbo.CMP_H360_SUMMARY_PENTAHO;
DROP TABLE IF EXISTS dbo.CMP_DM_PENTAHO;

SELECT * INTO dbo.CMP_H360_SUMMARY_PENTAHO FROM dbo.H360_SUMMARY;

SELECT d.* INTO dbo.CMP_DM_PENTAHO
FROM   dbo.DM d
WHERE  d.YYYYMMDD IN (SELECT YYYYMMDD FROM dbo.H360_SUMMARY WHERE LEN(YYYYMMDD) = 8);   -- 日資料那幾天

SELECT N'H360_SUMMARY' AS 備份, COUNT(*) AS 筆數 FROM dbo.CMP_H360_SUMMARY_PENTAHO
UNION ALL
SELECT N'DM', COUNT(*) FROM dbo.CMP_DM_PENTAHO;
GO


/* =====================================================================
   Step 2. 新流程跑一次（不寄信）
   ===================================================================== */
DECLARE @RunId bigint;
EXEC dbo.usp_ETL_Run @JobCode = 'H360_CUSTGROUP_KPI', @SendMail = 0, @RunId = @RunId OUTPUT;

SELECT RUN_ID, STATUS, SUMMARY_MSG FROM dbo.ETL_RUN_LOG WHERE RUN_ID = @RunId;
SELECT ITEM_NAME AS PARAM_NAME, ITEM_VALUE AS PARAM_VALUE, STATUS AS SOURCE FROM dbo.ETL_RUN_DETAIL WHERE RUN_ID = @RunId AND ITEM_TYPE = 'PARAM' ORDER BY SORT_NO;
-- ↑ 先確認 DATA_DATE / BASE_DATE / B360_M_TABLE / DSM_TABLE 跟 Pentaho 那次用的一樣，不一樣比了也會不同
GO


/* =====================================================================
   Step 3. 比對（兩邊互相 EXCEPT，0 筆 = 一致）
   ===================================================================== */
-- 3-1 H360_SUMMARY
SELECT N'只有新流程有' AS 差異, x.* FROM (SELECT * FROM dbo.H360_SUMMARY EXCEPT SELECT * FROM dbo.CMP_H360_SUMMARY_PENTAHO) x
UNION ALL
SELECT N'只有 Pentaho 有',     y.* FROM (SELECT * FROM dbo.CMP_H360_SUMMARY_PENTAHO EXCEPT SELECT * FROM dbo.H360_SUMMARY) y
ORDER BY 2, 1;

-- 3-2 DM（只比 Step 1 備份的那幾天）
SELECT N'只有新流程有' AS 差異, COUNT(*) AS 筆數
FROM  (SELECT * FROM dbo.DM WHERE YYYYMMDD IN (SELECT DISTINCT YYYYMMDD FROM dbo.CMP_DM_PENTAHO)
       EXCEPT SELECT * FROM dbo.CMP_DM_PENTAHO) x
UNION ALL
SELECT N'只有 Pentaho 有', COUNT(*)
FROM  (SELECT * FROM dbo.CMP_DM_PENTAHO
       EXCEPT SELECT * FROM dbo.DM WHERE YYYYMMDD IN (SELECT DISTINCT YYYYMMDD FROM dbo.CMP_DM_PENTAHO)) y;
GO


/* =====================================================================
   Step 4. 只檢核的 Job：列出新流程數字，跟 Pentaho 信件對
   ---------------------------------------------------------------------
   先跑：EXEC dbo.usp_ETL_Run @JobCode = 'B360_S360_D', @SendMail = 0;
         EXEC dbo.usp_ETL_Run @JobCode = 'H360_MONTH_CHECK', @SendMail = 0;
   對的時候注意（新版刻意的差異，詳見 README）：
   - S360「較上月差額」舊版是 前期/本期 的比值，新版是 本期−前期，另外多一欄 變動%
   - 前期有、本期沒有的組合，新版也會列出來（本期 = 0，標 WARN）
   ===================================================================== */
DECLARE @JobCode varchar(50) = 'B360_S360_D';   -- 或 H360_MONTH_CHECK

SELECT d.ITEM_GROUP, d.DATA_DATE, d.PRE_DATA_DATE, d.ITEM_NAME, d.DIM2, d.DIM3, d.DIM4, d.DIM5,
       d.CUR_VALUE, d.PRE_VALUE, d.DIFF_VALUE, d.DIFF_PCT, d.STATUS
FROM   dbo.ETL_RUN_DETAIL d
WHERE  d.RUN_ID = (SELECT MAX(RUN_ID) FROM dbo.ETL_RUN_LOG WHERE JOB_CODE = @JobCode AND STATUS IN ('SUCCESS', 'WARN'))
  AND  d.ITEM_TYPE = 'CHECK'
ORDER BY d.ITEM_GROUP, d.SORT_NO;
GO


/* =====================================================================
   Step 5. 對完清掉備份表
   ===================================================================== */
DROP TABLE IF EXISTS dbo.CMP_H360_SUMMARY_PENTAHO;
DROP TABLE IF EXISTS dbo.CMP_DM_PENTAHO;
GO


SET NOEXEC OFF;
GO
