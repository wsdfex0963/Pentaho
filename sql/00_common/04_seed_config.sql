/* =====================================================================
   04_seed_config.sql  Job 設定 + 日期參數（初始值）
   ---------------------------------------------------------------------
   ★ 執行前請先改下面 3 個變數（Database Mail 設定檔、收件人、副本）
   可重複執行：已存在的設定「不會被覆蓋」（避免蓋掉你後來改過的值）
              要改設定請直接 UPDATE ETL_JOB_CONFIG / ETL_DATE_PARAM
   ===================================================================== */
USE [H360_WORK];
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

DECLARE @MailProfile sysname        = N'<請填 Database Mail 設定檔名稱>';   -- msdb.dbo.sysmail_profile.name
DECLARE @MailTo      nvarchar(1000) = N'<請填收件人，多人用分號隔開>';
DECLARE @MailCc      nvarchar(1000) = NULL;

/* ---------------------------------------------------------------------
   1. Job 主檔
   --------------------------------------------------------------------- */
INSERT INTO dbo.ETL_JOB_CONFIG
       (JOB_CODE, JOB_NAME, SP_NAME, MAIN_PARAM, SCHEDULE_DESC, MAIL_PROFILE, MAIL_TO, MAIL_CC, WARN_DIFF_PCT, REMARK)
SELECT s.JOB_CODE, s.JOB_NAME, s.SP_NAME, s.MAIN_PARAM, s.SCHEDULE_DESC, @MailProfile, @MailTo, @MailCc, NULL, s.REMARK
FROM (VALUES
    ('B360_S360_D',        N'B360_S360日檔檢核',  N'dbo.usp_JOB_B360_S360_D',        'CUR_DATE',  N'每週六 08:30',
     N'原 Pentaho 排程 test_B360_S360_D_mail；來源 B360_S360日檔檢核v3 / B360關鍵指標v3 / S360關鍵指標v3'),
    ('H360_CUSTGROUP_KPI', N'H360客群統計檢核',   N'dbo.usp_JOB_H360_CUSTGROUP_KPI', 'DATA_DATE', N'每週三 08:00',
     N'原 Pentaho 排程 test_H360_CustGroup_KPI；來源 2026KPI_20261027_v5'),
    ('H360_MONTH_CHECK',   N'H360月檔檢核',       N'dbo.usp_JOB_H360_MONTH_CHECK',   'CUT_MONTH', N'每月第四個週五 08:00',
     N'原 Pentaho 排程 test_B360M_S360M_T360_L360；來源 H360 月檔檢核.sql')
) s (JOB_CODE, JOB_NAME, SP_NAME, MAIN_PARAM, SCHEDULE_DESC, REMARK)
WHERE NOT EXISTS (SELECT 1 FROM dbo.ETL_JOB_CONFIG c WHERE c.JOB_CODE = s.JOB_CODE);

/* ---------------------------------------------------------------------
   2. 日期參數（規則說明見 03_procs.sql 的 usp_ETL_ResolveDateParam）
   --------------------------------------------------------------------- */
INSERT INTO dbo.ETL_DATE_PARAM (JOB_CODE, PARAM_NAME, SORT_NO, PARAM_RULE, RULE_ARG, IS_REQUIRED, DESCRIPTION)
SELECT s.JOB_CODE, s.PARAM_NAME, s.SORT_NO, s.PARAM_RULE, s.RULE_ARG, s.IS_REQUIRED, s.DESCRIPTION
FROM (VALUES
    /* B360_S360 日檔：本期 = 上週五附近的營業日，前期 = 4 週前週五附近的營業日 */
    ('B360_S360_D', 'CUR_BASE_DATE', 10, 'LAST_FRI',                NULL, 1, N'本期基準：上一個週五'),
    ('B360_S360_D', 'PRE_BASE_DATE', 20, 'LAST_FRI_4W',             NULL, 1, N'前期基準：上一個週五往前 28 天'),
    ('B360_S360_D', 'CUR_DATE',      30, 'BIZDAY_NEAR_LAST_FRI',    NULL, 1, N'本期日檔：基準日起找營業日且 S360_D_/B360_D_ 都存在（先往後、找不到再往前）'),
    ('B360_S360_D', 'PRE_DATE',      40, 'BIZDAY_NEAR_LAST_FRI_4W', NULL, 1, N'前期日檔：同上，基準為前期基準日'),

    /* H360 客群統計：最新日 + 上月底日 + 月資料 */
    ('H360_CUSTGROUP_KPI', 'DATA_DATE',    10, 'BIZDAY_LATEST',         NULL,     1, N'最新日：今天以前最近一個營業日且 S360_D_/B360_D_ 都存在'),
    ('H360_CUSTGROUP_KPI', 'BASE_DATE',    20, 'BIZDAY_PREV_MONTH_END', NULL,     1, N'上月底日：上月底（含）以前最近一個營業日且兩張日檔都存在'),
    ('H360_CUSTGROUP_KPI', 'B360_M_TABLE', 30, 'LATEST_B360_M_TABLE',   NULL,     1, N'停滯戶記號來源：B360_archive 最新 B360_M_ 月檔'),
    ('H360_CUSTGROUP_KPI', 'DSM_TABLE',    40, 'LATEST_DSM_TABLE',      NULL,     1, N'日統計同意名單：HDS 最新 H360_DSM_ 表'),
    ('H360_CUSTGROUP_KPI', 'KPI_START_YM', 50, 'FIXED',                 N'202601', 1, N'月資料統計起始年月'),

    /* H360 月檔檢核：上個月 */
    ('H360_MONTH_CHECK', 'CUT_MONTH', 10, 'PREV_MONTH', NULL, 1, N'檢核月份：上個月')
) s (JOB_CODE, PARAM_NAME, SORT_NO, PARAM_RULE, RULE_ARG, IS_REQUIRED, DESCRIPTION)
WHERE NOT EXISTS (SELECT 1 FROM dbo.ETL_DATE_PARAM p WHERE p.JOB_CODE = s.JOB_CODE AND p.PARAM_NAME = s.PARAM_NAME);

/* 確認 */
SELECT * FROM dbo.ETL_JOB_CONFIG ORDER BY JOB_CODE;
SELECT * FROM dbo.ETL_DATE_PARAM ORDER BY JOB_CODE, SORT_NO;
GO
