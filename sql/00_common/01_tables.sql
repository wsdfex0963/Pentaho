/* =====================================================================
   01_tables.sql  共用控制表 / Log 表 / 檢核結果表 / Stage 表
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
    KEEP_DAYS       int            NOT NULL CONSTRAINT DF_ETL_JOB_CONFIG_KEEP DEFAULT (400),  -- Log/結果保留天數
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
    WARN_CNT        int            NULL,                  -- 檢核結果中 WARN 的筆數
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
   4. ETL_RUN_STEP_LOG  步驟 Log（哪一步、幾筆、花多久、失敗在哪）
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.ETL_RUN_STEP_LOG', N'U') IS NULL
CREATE TABLE dbo.ETL_RUN_STEP_LOG
(
    RUN_ID          bigint         NOT NULL,
    STEP_NO         int            NOT NULL,
    STEP_NAME       nvarchar(100)  NOT NULL,
    STATUS          varchar(10)    NOT NULL,              -- RUNNING / OK / FAIL
    START_TIME      datetime2(0)   NOT NULL,
    END_TIME        datetime2(0)   NULL,
    DURATION_SEC    AS (DATEDIFF(SECOND, START_TIME, END_TIME)),
    ROW_CNT         bigint         NULL,
    MSG             nvarchar(2000) NULL,
    CONSTRAINT PK_ETL_RUN_STEP_LOG PRIMARY KEY (RUN_ID, STEP_NO)
);
GO

/* ---------------------------------------------------------------------
   5. ETL_RUN_PARAM  執行當下的日期參數 / 實際使用的來源表（資料血緣）
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.ETL_RUN_PARAM', N'U') IS NULL
CREATE TABLE dbo.ETL_RUN_PARAM
(
    RUN_ID          bigint         NOT NULL,
    PARAM_NAME      varchar(50)    NOT NULL,
    SORT_NO         int            NOT NULL CONSTRAINT DF_ETL_RUN_PARAM_SORT DEFAULT (900),
    PARAM_VALUE     nvarchar(200)  NULL,
    VALUE_SOURCE    varchar(10)    NOT NULL,              -- AUTO（規則推算）/ MANUAL（手動指定）/ DERIVED（Job 執行中找到的來源表）
    PARAM_RULE      varchar(50)    NULL,
    DESCRIPTION     nvarchar(200)  NULL,
    CREATED_AT      datetime2(0)   NOT NULL CONSTRAINT DF_ETL_RUN_PARAM_CA DEFAULT (SYSDATETIME()),
    CONSTRAINT PK_ETL_RUN_PARAM PRIMARY KEY (RUN_ID, PARAM_NAME)
);
GO

/* ---------------------------------------------------------------------
   6. ETL_CHECK_RESULT  檢核結果（所有 Job 共用，長表格式）
      - DIM1~DIM5：分組維度（例如 客戶身分、交易狀態…）
      - CUR / PRE：本期 / 前期數值；差額與變動% 由計算欄自動算，口徑一致
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.ETL_CHECK_RESULT', N'U') IS NULL
CREATE TABLE dbo.ETL_CHECK_RESULT
(
    RUN_ID          bigint         NOT NULL,
    JOB_CODE        varchar(50)    NOT NULL,
    CHECK_GROUP     varchar(50)    NOT NULL,              -- 檢核群組，例如 S360_KPI / DAILY_CNT / MONTH_CNT
    SORT_NO         int            NOT NULL,
    DATA_DATE       varchar(8)     NULL,                  -- 本期資料日（YYYYMMDD 或 YYYYMM）
    PRE_DATA_DATE   varchar(8)     NULL,                  -- 前期資料日
    DIM1            nvarchar(100)  NULL,
    DIM2            nvarchar(100)  NULL,
    DIM3            nvarchar(100)  NULL,
    DIM4            nvarchar(100)  NULL,
    DIM5            nvarchar(100)  NULL,
    CUR_VALUE       bigint         NULL,
    PRE_VALUE       bigint         NULL,
    DIFF_VALUE      AS (CUR_VALUE - PRE_VALUE),
    DIFF_PCT        AS (CASE WHEN PRE_VALUE <> 0
                             THEN CONVERT(decimal(19,2), (CUR_VALUE - PRE_VALUE) * 100.0 / PRE_VALUE) END),
    CHECK_STATUS    varchar(10)    NOT NULL CONSTRAINT DF_ETL_CHECK_RESULT_CS DEFAULT ('INFO'),  -- INFO / WARN
    CHECK_MSG       nvarchar(400)  NULL,
    CREATED_AT      datetime2(0)   NOT NULL CONSTRAINT DF_ETL_CHECK_RESULT_CA DEFAULT (SYSDATETIME()),
    CONSTRAINT PK_ETL_CHECK_RESULT PRIMARY KEY (RUN_ID, CHECK_GROUP, SORT_NO)
);
GO
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_ETL_CHECK_RESULT_TREND' AND object_id = OBJECT_ID(N'dbo.ETL_CHECK_RESULT'))
    CREATE INDEX IX_ETL_CHECK_RESULT_TREND ON dbo.ETL_CHECK_RESULT (JOB_CODE, CHECK_GROUP, DATA_DATE) INCLUDE (DIM1, CUR_VALUE);
GO

/* ---------------------------------------------------------------------
   7. STG_H360_SUMMARY  H360 客群統計暫存表
      先把這次算好的結果寫進來 → 檢核 OK → 一個交易內更新正式表 H360_SUMMARY
      依 RUN_ID 留存，可追溯「某次執行算出來的數字」
   --------------------------------------------------------------------- */
IF OBJECT_ID(N'dbo.STG_H360_SUMMARY', N'U') IS NULL
CREATE TABLE dbo.STG_H360_SUMMARY
(
    RUN_ID                   bigint   NOT NULL,
    YYYYMM                   char(8)  NOT NULL,           -- 6 碼 = 月資料；8 碼 = 日資料（同 H360_SUMMARY）
    [銀證自然人共同戶]       int      NULL,
    [總人數]                 int      NULL,
    [純銀行客戶人數]         int      NULL,
    [純證券客戶人數]         int      NULL,
    [銀證共同戶_數位戶_大戶投] int    NULL,
    [H360數位客戶]           int      NULL,
    [純銀行網銀會員]         int      NULL,
    [純證券電子戶]           int      NULL,
    [銀證共同戶同意筆數]     int      NULL,
    [共同戶大戶]             int      NULL,
    [共同戶大戶投]           int      NULL,
    [共同戶大戶or大戶投]     int      NULL,
    [同意數]                 int      NULL,
    CREATED_AT               datetime2(0) NOT NULL CONSTRAINT DF_STG_H360_SUMMARY_CA DEFAULT (SYSDATETIME()),
    CONSTRAINT PK_STG_H360_SUMMARY PRIMARY KEY (RUN_ID, YYYYMM)
);
GO

/* ---------------------------------------------------------------------
   8. 既有正式表（原 Pentaho 流程已在用）：不存在才建立，欄位與原本相同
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
   9. vw_ETL_LAST_RUN  每支 Job 最近一次執行狀況（每天看這個就好）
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
