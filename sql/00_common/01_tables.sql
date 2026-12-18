/* =====================================================================
   01_tables.sql  共用表（設定 2 張 + Log 2 張）
   ---------------------------------------------------------------------
   設定：ETL_JOB_CONFIG（一支 Job 一筆）、ETL_DATE_PARAM（一個日期參數一筆）
   Log ：ETL_RUN_LOG（一次執行一筆）、ETL_RUN_DETAIL（一次執行的參數 / 步驟 / 檢核明細）
   ---------------------------------------------------------------------
   放置資料庫：H360_WORK（要換 DB 只改下面 USE 這一行）
   可重複執行：每張表都是「不存在才建立」，不會清掉既有資料
   需求版本 ：SQL Server 2016 SP1 以上（CREATE OR ALTER）
   ===================================================================== */
USE [H360_WORK];
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* ---------------------------------------------------------------------
   1. ETL_JOB_CONFIG  Job 主檔（一支 Job 一筆）
      要改收件人、門檻、停用 Job → 直接 UPDATE 這張表，不用改程式
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.ETL_JOB_CONFIG', N'U') IS NULL
CREATE TABLE dbo.ETL_JOB_CONFIG
(
    JOB_CODE        varchar(50)    NOT NULL CONSTRAINT PK_ETL_JOB_CONFIG PRIMARY KEY,
    JOB_NAME        nvarchar(100)  NOT NULL,              -- 中文名稱（信件標題用）
    SP_NAME         sysname        NOT NULL,              -- 這支 Job 實際執行的 SP
    MAIN_PARAM      varchar(50)    NULL,                  -- 信件標題要顯示的主要日期參數
    SCHEDULE_DESC   nvarchar(100)  NULL,                  -- 排程說明（實際排程在 SQL Agent）
    MAIL_PROFILE    sysname        NULL,                  -- Database Mail 設定檔名稱
    MAIL_TO         nvarchar(1000) NULL,                  -- 收件人，多人用 ; 分隔
    MAIL_CC         nvarchar(1000) NULL,
    MAIL_ON_SUCCESS bit            NOT NULL CONSTRAINT DF_ETL_JOB_CONFIG_MOS DEFAULT (1),
    MAIL_ON_FAIL    bit            NOT NULL CONSTRAINT DF_ETL_JOB_CONFIG_MOF DEFAULT (1),
    WARN_DIFF_PCT   decimal(9,2)   NULL,                  -- 本期 vs 前期 變動%(絕對值) >= 此值就標 WARN；NULL = 不判斷
    KEEP_DAYS       int            NOT NULL CONSTRAINT DF_ETL_JOB_CONFIG_KEEP DEFAULT (400),  -- Log 保留天數
    IS_ENABLED      bit            NOT NULL CONSTRAINT DF_ETL_JOB_CONFIG_EN DEFAULT (1),
    REMARK          nvarchar(400)  NULL,
    UPDATED_BY      sysname        NOT NULL CONSTRAINT DF_ETL_JOB_CONFIG_UB DEFAULT (SUSER_SNAME()),
    UPDATED_AT      datetime2(0)   NOT NULL CONSTRAINT DF_ETL_JOB_CONFIG_UA DEFAULT (SYSDATETIME())
);
GO

/* ---------------------------------------------------------------------
   2. ETL_DATE_PARAM  共用日期參數表（日期規則集中管理）
      - 平常：依 PARAM_RULE 自動推算（規則寫在 usp_ETL_ResolveDateParam）
      - 補跑：填 MANUAL_VALUE + MANUAL_VALID_UNTIL，過期自動失效，不怕忘記改回來
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.ETL_DATE_PARAM', N'U') IS NULL
CREATE TABLE dbo.ETL_DATE_PARAM
(
    JOB_CODE           varchar(50)   NOT NULL,
    PARAM_NAME         varchar(50)   NOT NULL,            -- 例如 CUR_DATE / DATA_DATE / CUT_MONTH
    SORT_NO            int           NOT NULL CONSTRAINT DF_ETL_DATE_PARAM_SORT DEFAULT (10),
    PARAM_RULE         varchar(50)   NOT NULL,            -- 規則代碼（見 usp_ETL_ResolveDateParam）
    RULE_ARG           nvarchar(100) NULL,                -- 規則參數，例如 FIXED 的固定值
    MANUAL_VALUE       nvarchar(100) NULL,                -- 手動指定值（補跑用）
    MANUAL_VALID_UNTIL date          NULL,                -- 手動值有效到哪天（含），過期就回到自動規則
    IS_REQUIRED        bit           NOT NULL CONSTRAINT DF_ETL_DATE_PARAM_REQ DEFAULT (1),  -- 算不出來就讓 Job 失敗
    DESCRIPTION        nvarchar(200) NULL,
    UPDATED_BY         sysname       NOT NULL CONSTRAINT DF_ETL_DATE_PARAM_UB DEFAULT (SUSER_SNAME()),
    UPDATED_AT         datetime2(0)  NOT NULL CONSTRAINT DF_ETL_DATE_PARAM_UA DEFAULT (SYSDATETIME()),
    CONSTRAINT PK_ETL_DATE_PARAM PRIMARY KEY (JOB_CODE, PARAM_NAME),
    CONSTRAINT UQ_ETL_DATE_PARAM_SORT UNIQUE (JOB_CODE, SORT_NO),   -- 同一支 Job 的排序不可重複
    CONSTRAINT CK_ETL_DATE_PARAM_MANUAL CHECK (MANUAL_VALUE IS NULL OR MANUAL_VALID_UNTIL IS NOT NULL)
);
GO

/* ---------------------------------------------------------------------
   3. ETL_RUN_LOG  執行主 Log（每執行一次一筆，含重點摘要與信件內容）
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.ETL_RUN_LOG', N'U') IS NULL
CREATE TABLE dbo.ETL_RUN_LOG
(
    RUN_ID          bigint IDENTITY(1,1) NOT NULL CONSTRAINT PK_ETL_RUN_LOG PRIMARY KEY,
    JOB_CODE        varchar(50)    NOT NULL,
    RUN_DATE        date           NOT NULL,              -- 推算日期參數用的「基準今天」（補跑時可指定）
    TRIGGER_TYPE    varchar(10)    NOT NULL,              -- AGENT（排程）/ MANUAL（手動）
    STATUS          varchar(10)    NOT NULL,              -- RUNNING / SUCCESS / WARN / FAIL
    START_TIME      datetime2(0)   NOT NULL CONSTRAINT DF_ETL_RUN_LOG_ST DEFAULT (SYSDATETIME()),
    END_TIME        datetime2(0)   NULL,
    DURATION_SEC    AS (DATEDIFF(SECOND, START_TIME, END_TIME)),
    SUMMARY_MSG     nvarchar(2000) NULL,                  -- 重點摘要（各 Job 自己寫）
    WARN_CNT        int            NULL,                  -- ETL_RUN_DETAIL 中 CHECK = WARN 的筆數
    ERROR_NUMBER    int            NULL,
    ERROR_LINE      int            NULL,
    ERROR_PROC      nvarchar(128)  NULL,
    ERROR_MSG       nvarchar(4000) NULL,
    MAIL_SUBJECT    nvarchar(255)  NULL,
    MAIL_BODY_HTML  nvarchar(max)  NULL,                  -- Job 產生的結果明細 HTML（留存，可重寄）
    MAIL_ITEM_ID    int            NULL,                  -- msdb.dbo.sysmail_allitems.mailitem_id
    MAIL_STATUS     nvarchar(200)  NULL,
    RUN_BY          nvarchar(128)  NOT NULL CONSTRAINT DF_ETL_RUN_LOG_RB DEFAULT (SUSER_SNAME()),
    RUN_HOST        nvarchar(128)  NULL     CONSTRAINT DF_ETL_RUN_LOG_HN DEFAULT (HOST_NAME())
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ETL_RUN_LOG_JOB' AND object_id = OBJECT_ID(N'dbo.ETL_RUN_LOG'))
    CREATE INDEX IX_ETL_RUN_LOG_JOB ON dbo.ETL_RUN_LOG (JOB_CODE, RUN_ID DESC) INCLUDE (STATUS, START_TIME);
GO

/* ---------------------------------------------------------------------
   4. ETL_RUN_DETAIL  執行明細（每次執行的「參數 / 步驟 / 檢核結果」都在這張）
      用 ITEM_TYPE 區分，查某一次執行：SELECT * FROM ETL_RUN_DETAIL WHERE RUN_ID = n
      PARAM：ITEM_NAME 參數名、ITEM_VALUE 參數值、STATUS = AUTO / MANUAL / DERIVED
      STEP ：ITEM_NAME 步驟名、CUR_VALUE 處理筆數、STATUS = RUNNING / OK / FAIL
      CHECK：ITEM_NAME + DIM2~DIM5 維度、CUR_VALUE / PRE_VALUE 本期 / 前期、STATUS = INFO / WARN
      CHECK 的差額、變動% 由計算欄自動算，所有 Job 口徑一致
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.ETL_RUN_DETAIL', N'U') IS NULL
CREATE TABLE dbo.ETL_RUN_DETAIL
(
    RUN_ID          bigint         NOT NULL,
    ITEM_TYPE       varchar(10)    NOT NULL,              -- PARAM / STEP / CHECK
    ITEM_GROUP      varchar(50)    NOT NULL,              -- PARAM、STEP：同 ITEM_TYPE；CHECK：檢核群組（S360_KPI / MONTH_CNT…）
    SORT_NO         int            NOT NULL,              -- PARAM：排序；STEP：步驟編號；CHECK：排序
    ITEM_NAME       nvarchar(100)  NULL,                  -- PARAM：參數名；STEP：步驟名；CHECK：第 1 個維度
    DIM2            nvarchar(100)  NULL,                  -- CHECK：第 2~5 個維度（例如 交易狀態、有效戶…）
    DIM3            nvarchar(100)  NULL,
    DIM4            nvarchar(100)  NULL,
    DIM5            nvarchar(100)  NULL,
    ITEM_VALUE      nvarchar(200)  NULL,                  -- PARAM：參數值（日期 / 表名）
    DATA_DATE       varchar(8)     NULL,                  -- CHECK：本期資料日（YYYYMMDD 或 YYYYMM）
    PRE_DATA_DATE   varchar(8)     NULL,                  -- CHECK：前期資料日
    CUR_VALUE       bigint         NULL,                  -- CHECK：本期值；STEP：處理筆數
    PRE_VALUE       bigint         NULL,                  -- CHECK：前期值
    DIFF_VALUE      AS (CUR_VALUE - PRE_VALUE),
    DIFF_PCT        AS (CASE WHEN PRE_VALUE <> 0
                             THEN CONVERT(decimal(19,2), (CUR_VALUE - PRE_VALUE) * 100.0 / PRE_VALUE) END),
    STATUS          varchar(10)    NOT NULL,
    MSG             nvarchar(2000) NULL,                  -- PARAM：規則與說明；STEP：訊息；CHECK：檢核說明
    START_TIME      datetime2(0)   NULL,                  -- STEP
    END_TIME        datetime2(0)   NULL,                  -- STEP
    DURATION_SEC    AS (DATEDIFF(SECOND, START_TIME, END_TIME)),
    CREATED_AT      datetime2(0)   NOT NULL CONSTRAINT DF_ETL_RUN_DETAIL_CA DEFAULT (SYSDATETIME()),
    CONSTRAINT PK_ETL_RUN_DETAIL PRIMARY KEY (RUN_ID, ITEM_TYPE, ITEM_GROUP, SORT_NO),
    CONSTRAINT CK_ETL_RUN_DETAIL_TYPE CHECK (ITEM_TYPE IN ('PARAM', 'STEP', 'CHECK'))
);
GO
-- 趨勢查詢用：同一個檢核項目歷次的數字（例如月檔檢核取上個月的筆數）
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ETL_RUN_DETAIL_TREND' AND object_id = OBJECT_ID(N'dbo.ETL_RUN_DETAIL'))
    CREATE INDEX IX_ETL_RUN_DETAIL_TREND ON dbo.ETL_RUN_DETAIL (ITEM_GROUP, ITEM_NAME, DATA_DATE) INCLUDE (CUR_VALUE, STATUS);
GO

/* ---------------------------------------------------------------------
   5. 既有正式表（原 Pentaho 流程已在用）：不存在才建立，欄位與原本相同
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.H360_SUMMARY', N'U') IS NULL
CREATE TABLE dbo.H360_SUMMARY
(
    YYYYMM                   char(8)  NOT NULL,
    [銀證自然人共同戶]       int,
    [總人數]                 int,
    [純銀行客戶人數]         int,
    [純證券客戶人數]         int,
    [銀證共同戶_數位戶_大戶投] int,
    [H360數位客戶]           int,
    [純銀行網銀會員]         int,
    [純證券電子戶]           int,
    [銀證共同戶同意筆數]     int,
    [共同戶大戶]             int,
    [共同戶大戶投]           int,
    [共同戶大戶or大戶投]     int,
    [同意數]                 int
);
GO
IF OBJECT_ID(N'dbo.DM', N'U') IS NULL
CREATE TABLE dbo.DM
(
    YYYYMMDD                 char(8)      NOT NULL,
    ID                       nvarchar(20) NOT NULL,
    HS_SV                    nvarchar(2)  NULL,
    [HS_大戶x大戶投客群註記] int          NULL,
    [HS_數位客戶]            int          NULL,
    [共同戶大戶]             int          NULL,
    [共同戶大戶投]           int          NULL,
    [共同戶大戶or大戶投]     int          NULL
);
GO

/* ---------------------------------------------------------------------
   6. vw_ETL_LAST_RUN  每支 Job 最近一次執行狀況（每天看這個就好）
   --------------------------------------------------------------------- */
CREATE OR ALTER VIEW dbo.vw_ETL_LAST_RUN
AS
SELECT  c.JOB_CODE,
        c.JOB_NAME,
        c.SCHEDULE_DESC,
        c.IS_ENABLED,
        r.RUN_ID,
        r.RUN_DATE,
        r.TRIGGER_TYPE,
        r.STATUS,
        r.START_TIME,
        r.END_TIME,
        r.DURATION_SEC,
        r.WARN_CNT,
        r.SUMMARY_MSG,
        r.ERROR_MSG,
        r.MAIL_STATUS
FROM    dbo.ETL_JOB_CONFIG c
OUTER APPLY
(
    SELECT TOP (1) *
    FROM   dbo.ETL_RUN_LOG l
    WHERE  l.JOB_CODE = c.JOB_CODE
    ORDER BY l.RUN_ID DESC
) r;
GO

/* ---------------------------------------------------------------------
   若曾部署過第一版（有 ETL_RUN_STEP_LOG / ETL_RUN_PARAM / ETL_CHECK_RESULT / STG_H360_SUMMARY），
   這 4 張已併入 ETL_RUN_DETAIL 或改成 #暫存表，確認不需要舊紀錄後可手動刪除：
   DROP TABLE IF EXISTS dbo.ETL_RUN_STEP_LOG, dbo.ETL_RUN_PARAM, dbo.ETL_CHECK_RESULT, dbo.STG_H360_SUMMARY;
   --------------------------------------------------------------------- */
