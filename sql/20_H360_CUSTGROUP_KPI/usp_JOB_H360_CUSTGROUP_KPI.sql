/* =====================================================================
   H360 客群統計檢核（原 Pentaho：test_H360_CustGroup_KPI）
   來源：2026KPI_20261027_v5_月資料完整保留+只留最新日與上月底日版.sql
   ---------------------------------------------------------------------
   usp_H360_KPI_BuildDM        建立某一天的 DM（ODS_B/ODS_S → DW → DM）
                               原 SQL「最新日」「上月底日」各貼一份 → 收斂成一支，呼叫兩次
   usp_JOB_H360_CUSTGROUP_KPI  主流程：
       日統計 + 月統計 → 先寫 #STG（暫存表，欄位同 H360_SUMMARY）
       → 檢核 OK → 一個交易內更新正式表 H360_SUMMARY
       → 最新日 vs 上月底日 13 項指標寫入 ETL_RUN_DETAIL → 信件內容
       （每次算出來的完整數字也留在 ETL_RUN_LOG.MAIL_BODY_HTML，可追溯）
   業務邏輯（客群判斷、HS_SV、同意數…）與原 SQL 相同，只調整結構
   執行：EXEC dbo.usp_ETL_Run @JobCode = 'H360_CUSTGROUP_KPI';
   ===================================================================== */
USE [H360_WORK];
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* ---------------------------------------------------------------------
   usp_H360_KPI_BuildDM
   @DataDate   ：要建的資料日（YYYYMMDD）
   @B360MTable ：停滯戶記號來源月檔（B360_archive 內的表名）
   可重跑：DM 先刪該日再寫入（同一個交易）
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.usp_H360_KPI_BuildDM
    @RunId      bigint,
    @StepNo     int,
    @DataDate   char(8),
    @B360MTable sysname
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @SQL nvarchar(max), @Rows bigint, @StepName nvarchar(100), @Msg nvarchar(2000);
    DECLARE @B_D nvarchar(300) = N'[B360_archive].[dbo].' + QUOTENAME(N'B360_D_' + @DataDate);
    DECLARE @S_D nvarchar(300) = N'[S360].[dbo].'         + QUOTENAME(N'S360_D_' + @DataDate);
    DECLARE @B_M nvarchar(300) = N'[B360_archive].[dbo].' + QUOTENAME(@B360MTable);

    SET @StepName = N'建立 DM（' + @DataDate + N'）';
    EXEC dbo.usp_ETL_StepLog @RunId, @StepNo, @StepName, 'START';

    /* ODS Layer（同原邏輯） */
    SET @SQL = N'
    IF OBJECT_ID(''H360_WORK.dbo.ODS_B'') IS NOT NULL DROP TABLE H360_WORK.dbo.ODS_B;
    IF OBJECT_ID(''H360_WORK.dbo.ODS_S'') IS NOT NULL DROP TABLE H360_WORK.dbo.ODS_S;

    SELECT
        D.資料日期_日 AS YYYYMMDD,
        CASE
            WHEN LEN(D.[身分證字號_日]) = 11 AND SUBSTRING(D.[身分證字號_日],11,1) = ''0''
                THEN SUBSTRING(D.[身分證字號_日],1,10)
            WHEN LEN(D.[身分證字號_日]) = 9  AND SUBSTRING(D.[身分證字號_日],9,1)  = ''0''
                THEN SUBSTRING(D.[身分證字號_日],1,8)
            ELSE D.[身分證字號_日]
        END AS ID,
        D.公司戶記號_日     AS 公司戶記號,
        D.存款記號_日       AS 存款記號,
        D.信用卡記號_日     AS 信用卡記號,
        D.放款記號_日       AS 放款記號,
        D.信貸記號_日       AS 信貸記號,
        D.人身保險記號_日   AS 人身保險記號,
        D.[產險記號_日]     AS 產險記號,
        ISNULL(M.[停滯戶記號],0) AS 停滯戶記號,
        D.[網路會員記號_日] AS 網路會員記號,
        D.[數位帳戶記號_日] AS 數位帳戶記號
    INTO H360_WORK.dbo.ODS_B
    FROM ' + @B_D + N' D
    LEFT JOIN ' + @B_M + N' M
      ON D.身分證字號_日 = M.身分證字號
    WHERE (LEN(D.[身分證字號_日]) = 9  AND SUBSTRING(D.[身分證字號_日],9,1)  = ''0'')
       OR (LEN(D.[身分證字號_日]) = 11 AND SUBSTRING(D.[身分證字號_日],11,1) = ''0'');

    SELECT
        資料基準時間 AS YYYYMMDD,
        去識別化ID,
        是否自然人,
        複委託靜止狀態, 現貨靜止狀態, 期貨靜止狀態, 基金靜止狀態,
        現貨帳戶數, 複委託帳戶數, 期貨帳戶數, 信託基金帳戶數, 集保基金帳戶數,
        是否現貨電子戶, 是否複委託電子戶,
        複委託現有大戶投線上開戶數, 現貨現有大戶投線上開戶數
    INTO H360_WORK.dbo.ODS_S
    FROM ' + @S_D + N';';

    EXEC sys.sp_executesql @SQL;

    /* DW Layer（同原邏輯） */
    IF OBJECT_ID(N'H360_WORK.dbo.DW') IS NOT NULL DROP TABLE H360_WORK.dbo.DW;

    SELECT
        ISNULL(OB.YYYYMMDD, OS.YYYYMMDD) AS YYYYMMDD,
        ISNULL(OB.ID, OS.去識別化ID)     AS ID,
        (CASE WHEN OB.[公司戶記號] = 0 THEN '自然人'
              WHEN OB.[公司戶記號] = 1 THEN '法人'
              ELSE '無' END) AS B_客戶身分,
        (CASE WHEN OB.停滯戶記號 = 0 THEN '有交易'
              WHEN OB.停滯戶記號 = 1 THEN '無交易'
              ELSE '無' END) AS B_客戶交易狀態,
        CASE WHEN OB.存款記號 > 0 OR OB.信用卡記號 > 0 OR OB.放款記號 > 0
               OR OB.信貸記號 > 0 OR OB.人身保險記號 > 0 OR OB.產險記號 > 0
             THEN 1 ELSE 0 END AS [B_有效戶記號(數金)],
        (CASE WHEN OB.[網路會員記號] = '1' THEN 1 ELSE 0 END) AS B_數位客戶,
        (CASE WHEN OS.是否自然人 = '1' THEN '自然人'
              WHEN OS.是否自然人 = '0' THEN '法人'
              ELSE '無' END) AS S_客戶身分,
        (CASE WHEN OS.複委託靜止狀態 IN ('1','0','6') OR OS.現貨靜止狀態 IN ('1','0','6')
                OR OS.期貨靜止狀態   IN ('1','0','6') OR OS.基金靜止狀態 IN ('1','0','6') THEN '有交易'
              WHEN OS.複委託靜止狀態 IN ('2','3','4','5') OR OS.現貨靜止狀態 IN ('2','3','4','5')
                OR OS.期貨靜止狀態   IN ('2','3','4','5') OR OS.基金靜止狀態 IN ('2','3','4','5') THEN '無交易'
              WHEN OS.複委託靜止狀態 = '-1' OR OS.現貨靜止狀態 = '-1'
                OR OS.期貨靜止狀態   = '-1' OR OS.基金靜止狀態 = '-1' THEN '無帳戶'
              ELSE '無' END) AS S_客戶交易狀態,
        (CASE WHEN OS.[現貨帳戶數] > 0 OR OS.[複委託帳戶數] > 0
                OR OS.[期貨帳戶數] > 0 OR OS.[信託基金帳戶數] > 0
                OR OS.[集保基金帳戶數] > 0 THEN 1 ELSE 0 END) AS S_有效戶記號,
        CASE WHEN (OS.是否現貨電子戶 + OS.[是否複委託電子戶]) >= 1 THEN 1 ELSE 0 END AS S_數位客戶,
        (CASE WHEN (OS.[現貨現有大戶投線上開戶數] + OS.[複委託現有大戶投線上開戶數] > 0)
               AND OB.[數位帳戶記號] IN (1,2,3) THEN 1
              ELSE 0 END) AS HS_大戶x大戶投客群註記,
        數位帳戶記號, 現貨現有大戶投線上開戶數, 複委託現有大戶投線上開戶數
    INTO H360_WORK.dbo.DW
    FROM H360_WORK.dbo.ODS_B OB
    FULL JOIN H360_WORK.dbo.ODS_S OS
      ON OB.ID = OS.去識別化ID;

    /* DM Layer（同原邏輯）：先刪該日再寫入，同一個交易 → 可重跑、不會半套 */
    BEGIN TRANSACTION;

        DELETE FROM dbo.DM WHERE YYYYMMDD = @DataDate;

        INSERT INTO dbo.DM
        (
            YYYYMMDD, ID, HS_SV, HS_大戶x大戶投客群註記, HS_數位客戶,
            共同戶大戶, 共同戶大戶投, [共同戶大戶or大戶投]
        )
        SELECT DISTINCT
            @DataDate,   -- 直接用本次資料日，確保「刪除 / 統計」用的日期鍵一致
            ID,
            (CASE WHEN IIF(([B_客戶身分]='自然人' AND [B_客戶交易狀態]='有交易' AND [B_有效戶記號(數金)] = 1), 1, 0) = 1
                   AND IIF(([S_客戶身分]='自然人' AND [S_客戶交易狀態]='有交易' AND [S_有效戶記號] = 1), 1, 0) = 1 THEN 'H'
                  WHEN IIF(([B_客戶身分]='自然人' AND [B_客戶交易狀態]='有交易' AND [B_有效戶記號(數金)] = 1), 1, 0) = 1
                   AND IIF(([S_客戶身分]='自然人' AND [S_客戶交易狀態]='有交易' AND [S_有效戶記號] = 1), 1, 0) = 0 THEN 'B'
                  WHEN IIF(([B_客戶身分]='自然人' AND [B_客戶交易狀態]='有交易' AND [B_有效戶記號(數金)] = 1), 1, 0) = 0
                   AND IIF(([S_客戶身分]='自然人' AND [S_客戶交易狀態]='有交易' AND [S_有效戶記號] = 1), 1, 0) = 1 THEN 'S'
                  ELSE '無' END) AS HS_SV,
            HS_大戶x大戶投客群註記,
            (CASE WHEN ([B_數位客戶] = 1 OR [S_數位客戶] = 1) THEN 1 ELSE 0 END) AS HS_數位客戶,
            (CASE WHEN ([B_客戶身分]='自然人' AND [B_客戶交易狀態]='有交易' AND [B_有效戶記號(數金)]=1
                    AND [S_客戶身分]='自然人' AND [S_客戶交易狀態]='有交易' AND [S_有效戶記號]=1
                    AND [數位帳戶記號] IN (1,2,3)
                    AND NOT ([現貨現有大戶投線上開戶數] > 0 OR [複委託現有大戶投線上開戶數] > 0)) THEN 1 ELSE 0 END) AS 共同戶大戶,
            (CASE WHEN ([B_客戶身分]='自然人' AND [B_客戶交易狀態]='有交易' AND [B_有效戶記號(數金)]=1
                    AND [S_客戶身分]='自然人' AND [S_客戶交易狀態]='有交易' AND [S_有效戶記號]=1
                    AND ([現貨現有大戶投線上開戶數] > 0 OR [複委託現有大戶投線上開戶數] > 0)
                    AND NOT ([數位帳戶記號] IN (1,2,3))) THEN 1 ELSE 0 END) AS 共同戶大戶投,
            (CASE WHEN ([B_客戶身分]='自然人' AND [B_客戶交易狀態]='有交易' AND [B_有效戶記號(數金)]=1
                    AND [S_客戶身分]='自然人' AND [S_客戶交易狀態]='有交易' AND [S_有效戶記號]=1
                    AND ([數位帳戶記號] IN (1,2,3) OR [現貨現有大戶投線上開戶數] > 0 OR [複委託現有大戶投線上開戶數] > 0)) THEN 1 ELSE 0 END) AS [共同戶大戶or大戶投]
        FROM H360_WORK.dbo.DW;

        SET @Rows = @@ROWCOUNT;

    COMMIT TRANSACTION;

    SET @Msg = N'來源 ' + @B_D + N' + ' + @S_D + N'；停滯戶記號取自 ' + @B_M;
    EXEC dbo.usp_ETL_StepLog @RunId, @StepNo, NULL, 'END', @Rows, @Msg;
END;
GO

/* ---------------------------------------------------------------------
   usp_JOB_H360_CUSTGROUP_KPI  主流程
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.usp_JOB_H360_CUSTGROUP_KPI
    @RunId bigint
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @DATA_DATE    char(8)     = dbo.fn_ETL_Param(@RunId, 'DATA_DATE');
    DECLARE @BASE_DATE    char(8)     = dbo.fn_ETL_Param(@RunId, 'BASE_DATE');
    DECLARE @B360_M_TABLE sysname     = dbo.fn_ETL_Param(@RunId, 'B360_M_TABLE');
    DECLARE @DSM_TABLE    sysname     = dbo.fn_ETL_Param(@RunId, 'DSM_TABLE');
    DECLARE @KPI_START_YM char(6)     = dbo.fn_ETL_Param(@RunId, 'KPI_START_YM');
    DECLARE @SQL nvarchar(max), @Tpl nvarchar(max), @Rows bigint, @Msg nvarchar(2000),
            @Html nvarchar(max), @YM varchar(8);

    /* -----------------------------------------------------------------
       Step 10. 檢查來源表（缺什麼一次列出來）
       ----------------------------------------------------------------- */
    EXEC dbo.usp_ETL_StepLog @RunId, 10, N'檢查來源表', 'START';

    SET @Msg = N''
        + CASE WHEN OBJECT_ID(N'S360.dbo.S360_D_' + @DATA_DATE, N'U') IS NULL THEN N'、S360_D_' + @DATA_DATE ELSE N'' END
        + CASE WHEN OBJECT_ID(N'B360_archive.dbo.B360_D_' + @DATA_DATE, N'U') IS NULL THEN N'、B360_D_' + @DATA_DATE ELSE N'' END
        + CASE WHEN OBJECT_ID(N'S360.dbo.S360_D_' + @BASE_DATE, N'U') IS NULL THEN N'、S360_D_' + @BASE_DATE ELSE N'' END
        + CASE WHEN OBJECT_ID(N'B360_archive.dbo.B360_D_' + @BASE_DATE, N'U') IS NULL THEN N'、B360_D_' + @BASE_DATE ELSE N'' END
        + CASE WHEN OBJECT_ID(N'B360_archive.dbo.' + QUOTENAME(@B360_M_TABLE), N'U') IS NULL THEN N'、B360_archive.' + ISNULL(@B360_M_TABLE, N'B360_M_?') ELSE N'' END
        + CASE WHEN OBJECT_ID(N'HDS.dbo.' + QUOTENAME(@DSM_TABLE), N'U') IS NULL THEN N'、HDS.' + ISNULL(@DSM_TABLE, N'H360_DSM_?') ELSE N'' END
        + CASE WHEN OBJECT_ID(N'H360_WORK.dbo.A16_DW_BASE_EX_ACU') IS NULL THEN N'、A16_DW_BASE_EX_ACU' ELSE N'' END
        + CASE WHEN OBJECT_ID(N'H360_WORK.dbo.A15_DW_BASE_ACU') IS NULL THEN N'、A15_DW_BASE_ACU' ELSE N'' END
        + CASE WHEN OBJECT_ID(N'H360_WORK.dbo.ASV01_M_DW_VIEW_SV') IS NULL THEN N'、ASV01_M_DW_VIEW_SV' ELSE N'' END;
    IF @Msg <> N''
    BEGIN
        SET @Msg = N'來源表不存在：' + STUFF(@Msg, 1, 1, N'');
        THROW 52001, @Msg, 1;
    END;

    SET @Msg = N'最新日 ' + @DATA_DATE + N'、上月底日 ' + @BASE_DATE + N'、' + @B360_M_TABLE + N'、' + @DSM_TABLE;
    EXEC dbo.usp_ETL_StepLog @RunId, 10, NULL, 'END', NULL, @Msg;

    /* -----------------------------------------------------------------
       Step 20 / 30. 建立 DM：最新日、上月底日（同一天就只建一次）
       ----------------------------------------------------------------- */
    EXEC dbo.usp_H360_KPI_BuildDM @RunId, 20, @DATA_DATE, @B360_M_TABLE;
    IF @BASE_DATE <> @DATA_DATE
        EXEC dbo.usp_H360_KPI_BuildDM @RunId, 30, @BASE_DATE, @B360_M_TABLE;

    /* -----------------------------------------------------------------
       Step 40. 日統計 → 暫存表（原本 13 個子查詢 × 2 份，改成一次 GROUP BY，結果相同）
       ----------------------------------------------------------------- */
    EXEC dbo.usp_ETL_StepLog @RunId, 40, N'日統計（最新日 + 上月底日）→ 暫存表', 'START';

    -- 暫存表：這次算出來的日資料 + 月資料，檢核 OK 才整批換進 H360_SUMMARY
    CREATE TABLE #STG
    (
        YYYYMM                   char(8) COLLATE DATABASE_DEFAULT NOT NULL PRIMARY KEY,  -- 6 碼 = 月資料；8 碼 = 日資料
        [銀證自然人共同戶]       int NULL,
        [總人數]                 int NULL,
        [純銀行客戶人數]         int NULL,
        [純證券客戶人數]         int NULL,
        [銀證共同戶_數位戶_大戶投] int NULL,
        [H360數位客戶]           int NULL,
        [純銀行網銀會員]         int NULL,
        [純證券電子戶]           int NULL,
        [銀證共同戶同意筆數]     int NULL,
        [共同戶大戶]             int NULL,
        [共同戶大戶投]           int NULL,
        [共同戶大戶or大戶投]     int NULL,
        [同意數]                 int NULL
    );

    CREATE TABLE #AGREE (ID nvarchar(20) COLLATE DATABASE_DEFAULT NOT NULL PRIMARY KEY);
    SET @SQL = N'INSERT INTO #AGREE (ID)
                 SELECT DISTINCT customer FROM HDS.dbo.' + QUOTENAME(@DSM_TABLE) + N'
                 WHERE IsAgree = ''1'' AND customer IS NOT NULL;';
    EXEC sys.sp_executesql @SQL;

    INSERT INTO #STG
    (
        YYYYMM, 銀證自然人共同戶, 總人數, 純銀行客戶人數, 純證券客戶人數, 銀證共同戶_數位戶_大戶投,
        H360數位客戶, 純銀行網銀會員, 純證券電子戶, 銀證共同戶同意筆數,
        共同戶大戶, 共同戶大戶投, [共同戶大戶or大戶投], 同意數
    )
    SELECT
        D.YYYYMMDD,
        COUNT(DISTINCT CASE WHEN D.HS_SV = 'H'                                    THEN D.ID END),  -- 銀證自然人共同戶
        COUNT(DISTINCT CASE WHEN D.HS_SV IN ('B','S','H')                         THEN D.ID END),  -- 總人數
        COUNT(DISTINCT CASE WHEN D.HS_SV = 'B'                                    THEN D.ID END),  -- 純銀行客戶人數
        COUNT(DISTINCT CASE WHEN D.HS_SV = 'S'                                    THEN D.ID END),  -- 純證券客戶人數
        COUNT(DISTINCT CASE WHEN D.HS_SV = 'H' AND D.HS_大戶x大戶投客群註記 = 1   THEN D.ID END),  -- 銀證共同戶_數位戶_大戶投
        COUNT(DISTINCT CASE WHEN D.HS_SV = 'H' AND D.HS_數位客戶 = 1              THEN D.ID END),  -- H360數位客戶
        COUNT(DISTINCT CASE WHEN D.HS_SV = 'B' AND D.HS_數位客戶 = 1              THEN D.ID END),  -- 純銀行網銀會員
        COUNT(DISTINCT CASE WHEN D.HS_SV = 'S' AND D.HS_數位客戶 = 1              THEN D.ID END),  -- 純證券電子戶
        COUNT(DISTINCT CASE WHEN D.HS_SV = 'H' AND A.ID IS NOT NULL               THEN D.ID END),  -- 銀證共同戶同意筆數
        COUNT(DISTINCT CASE WHEN D.共同戶大戶 = 1                                 THEN D.ID END),  -- 共同戶大戶
        COUNT(DISTINCT CASE WHEN D.共同戶大戶投 = 1                               THEN D.ID END),  -- 共同戶大戶投
        COUNT(DISTINCT CASE WHEN D.[共同戶大戶or大戶投] = 1                       THEN D.ID END),  -- 共同戶大戶or大戶投
        COUNT(DISTINCT CASE WHEN D.[共同戶大戶or大戶投] = 1 AND A.ID IS NOT NULL  THEN D.ID END)   -- 同意數
    FROM dbo.DM D
    LEFT JOIN #AGREE A
      ON A.ID = D.ID
    WHERE D.YYYYMMDD IN (@DATA_DATE, @BASE_DATE)
    GROUP BY D.YYYYMMDD
    HAVING COUNT(DISTINCT CASE WHEN D.HS_SV = 'H' THEN D.ID END) > 0;   -- 同原 SQL：沒有共同戶就不產生該日資料
    SET @Rows = @@ROWCOUNT;

    SET @Msg = N'同意名單 ' + @DSM_TABLE + N'（IsAgree=1）共 '
             + FORMAT((SELECT COUNT_BIG(*) FROM #AGREE), N'N0', N'en-US') + N' 人';
    EXEC dbo.usp_ETL_StepLog @RunId, 40, NULL, 'END', @Rows, @Msg;

    /* -----------------------------------------------------------------
       Step 50. 月統計 → 暫存表
       a~h：A16_DW_BASE_EX_ACU 一次 GROUP BY（原本 8 個子查詢）
       同意數：每月對應 HDS.H360_DSM_YYYYMM（原本用 FOR XML 拼一大段 UNION ALL → 改為逐月執行，好除錯）
       ----------------------------------------------------------------- */
    EXEC dbo.usp_ETL_StepLog @RunId, 50, N'月統計（A16/A15 + DSM 月表）→ 暫存表', 'START';

    CREATE TABLE #M
    (
        YYYYMM varchar(8) COLLATE DATABASE_DEFAULT NOT NULL PRIMARY KEY,
        銀證自然人共同戶 int, 總人數 int, 純銀行客戶人數 int, 純證券客戶人數 int,
        銀證共同戶_數位戶_大戶投 int, H360數位客戶 int, 純銀行網銀會員 int, 純證券電子戶 int
    );

    INSERT INTO #M
    SELECT
        YYYYMM,
        COUNT(DISTINCT CASE WHEN HS_SV = 'H'                                  THEN ID END),
        COUNT(DISTINCT CASE WHEN HS_SV IN ('B','S','H')                       THEN ID END),
        COUNT(DISTINCT CASE WHEN HS_SV = 'B'                                  THEN ID END),
        COUNT(DISTINCT CASE WHEN HS_SV = 'S'                                  THEN ID END),
        COUNT(DISTINCT CASE WHEN HS_SV = 'H' AND HS_大戶x大戶投客群註記 = 1   THEN ID END),
        COUNT(DISTINCT CASE WHEN HS_SV = 'H' AND HS_數位客戶 = '1'            THEN ID END),
        COUNT(DISTINCT CASE WHEN HS_SV = 'B' AND HS_數位客戶 = '1'            THEN ID END),
        COUNT(DISTINCT CASE WHEN HS_SV = 'S' AND HS_數位客戶 = '1'            THEN ID END)
    FROM H360_WORK.dbo.A16_DW_BASE_EX_ACU
    WHERE YYYYMM >= @KPI_START_YM
    GROUP BY YYYYMM
    HAVING COUNT(DISTINCT CASE WHEN HS_SV = 'H' THEN ID END) > 0;   -- 同原 SQL：以有共同戶的月份為主

    -- 每個月份都要有對應的 DSM 月表，缺哪幾個月一次列出
    SET @Msg = STUFF((SELECT N'、H360_DSM_' + YYYYMM FROM #M
                      WHERE OBJECT_ID(N'HDS.dbo.' + QUOTENAME(N'H360_DSM_' + YYYYMM), N'U') IS NULL
                      ORDER BY YYYYMM FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 1, N'');
    IF @Msg IS NOT NULL
    BEGIN
        SET @Msg = N'缺少月份同意名單表：HDS.' + @Msg;
        THROW 52002, @Msg, 1;
    END;

    CREATE TABLE #AGREE_M
    (
        YYYYMM varchar(8) COLLATE DATABASE_DEFAULT NOT NULL PRIMARY KEY,
        銀證共同戶同意筆數 int, 共同戶大戶 int, 共同戶大戶投 int, [共同戶大戶or大戶投] int, 同意數 int
    );

    -- 每月同意數（邏輯同原 Step 8，只把月份改成參數 @YM、DSM 表名改成 {DSM}）
    SET @Tpl = N'
    INSERT INTO #AGREE_M (YYYYMM, 銀證共同戶同意筆數, 共同戶大戶, 共同戶大戶投, [共同戶大戶or大戶投], 同意數)
    SELECT
        @YM,
        (
            SELECT COUNT(DISTINCT Customer)
            FROM HDS.dbo.{DSM}
            WHERE IsAgree = ''1''
              AND Customer IN
              (
                  SELECT ID
                  FROM H360_WORK.dbo.ASV01_M_DW_VIEW_SV
                  WHERE HS_SV = ''H''
                    AND YYYYMM = @YM
              )
        ),
        SUM(CASE WHEN IsVIP = 1 AND IsVIPInvest = 0 THEN 1 ELSE 0 END),
        SUM(CASE WHEN IsVIP = 0 AND IsVIPInvest = 1 THEN 1 ELSE 0 END),
        SUM(CASE WHEN IsVIP = 1 OR  IsVIPInvest = 1 THEN 1 ELSE 0 END),
        (
            SELECT COUNT(DISTINCT D.Customer)
            FROM HDS.dbo.{DSM} D
            WHERE D.IsAgree = ''1''
              AND EXISTS
              (
                  SELECT 1
                  FROM H360_WORK.dbo.A15_DW_BASE_ACU X
                  WHERE X.YYYYMM = @YM
                    AND X.ID = D.Customer
                    AND X.[B_客戶身分] = ''自然人''
                    AND X.[B_客戶交易狀態] = ''有交易''
                    AND X.[B_有效戶記號(數金)] = 1
                    AND X.[S_客戶身分] = ''自然人''
                    AND X.[S_客戶交易狀態] = ''有交易''
                    AND X.[S_有效戶記號] = 1
                    AND (X.[B_數位帳戶記號] IN (1,2,3)
                         OR X.[S_M_現貨現有大戶投線上開戶數] > 0
                         OR X.[S_M_複委託現有大戶投線上開戶數] > 0)
              )
        )
    FROM
    (
        SELECT
            CASE WHEN [B_數位帳戶記號] IN (1,2,3) THEN 1 ELSE 0 END AS IsVIP,
            CASE WHEN [S_M_現貨現有大戶投線上開戶數] > 0
                   OR [S_M_複委託現有大戶投線上開戶數] > 0 THEN 1 ELSE 0 END AS IsVIPInvest
        FROM H360_WORK.dbo.A15_DW_BASE_ACU
        WHERE YYYYMM = @YM
          AND [B_客戶身分] = ''自然人''
          AND [B_客戶交易狀態] = ''有交易''
          AND [B_有效戶記號(數金)] = 1
          AND [S_客戶身分] = ''自然人''
          AND [S_客戶交易狀態] = ''有交易''
          AND [S_有效戶記號] = 1
    ) A;';

    DECLARE mcur CURSOR LOCAL FAST_FORWARD FOR SELECT YYYYMM FROM #M ORDER BY YYYYMM;
    OPEN mcur;
    FETCH NEXT FROM mcur INTO @YM;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @SQL = REPLACE(@Tpl, N'{DSM}', QUOTENAME(N'H360_DSM_' + @YM));
        EXEC sys.sp_executesql @SQL, N'@YM varchar(8)', @YM = @YM;
        FETCH NEXT FROM mcur INTO @YM;
    END;
    CLOSE mcur;
    DEALLOCATE mcur;

    INSERT INTO #STG
    (
        YYYYMM, 銀證自然人共同戶, 總人數, 純銀行客戶人數, 純證券客戶人數, 銀證共同戶_數位戶_大戶投,
        H360數位客戶, 純銀行網銀會員, 純證券電子戶, 銀證共同戶同意筆數,
        共同戶大戶, 共同戶大戶投, [共同戶大戶or大戶投], 同意數
    )
    SELECT
        M.YYYYMM, M.銀證自然人共同戶, M.總人數, M.純銀行客戶人數, M.純證券客戶人數, M.銀證共同戶_數位戶_大戶投,
        M.H360數位客戶, M.純銀行網銀會員, M.純證券電子戶,
        ISNULL(A.銀證共同戶同意筆數, 0), ISNULL(A.共同戶大戶, 0), ISNULL(A.共同戶大戶投, 0),
        ISNULL(A.[共同戶大戶or大戶投], 0), ISNULL(A.同意數, 0)
    FROM #M M
    LEFT JOIN #AGREE_M A
      ON A.YYYYMM = M.YYYYMM;
    SET @Rows = @@ROWCOUNT;

    SELECT @Msg = N'月份 ' + MIN(YYYYMM) + N' ~ ' + MAX(YYYYMM) + N'，共 ' + CAST(COUNT(*) AS nvarchar(10)) + N' 個月' FROM #M;
    EXEC dbo.usp_ETL_StepLog @RunId, 50, NULL, 'END', @Rows, @Msg;

    /* -----------------------------------------------------------------
       Step 60. 暫存表檢核 → OK 才更新正式表 H360_SUMMARY（同一個交易）
       原邏輯：月資料全部重算、日資料只留「最新日 + 上月底日」→ 等同整批換新
       ----------------------------------------------------------------- */
    EXEC dbo.usp_ETL_StepLog @RunId, 60, N'暫存表檢核 → 更新 H360_SUMMARY', 'START';

    IF NOT EXISTS (SELECT 1 FROM #STG WHERE YYYYMM = @DATA_DATE)
    BEGIN
        SET @Msg = N'最新日 ' + @DATA_DATE + N' 沒有算出銀證共同戶（0 人），正式表不更新，請檢查 S360_D_ / B360_D_ 日檔內容';
        THROW 52003, @Msg, 1;
    END;
    IF NOT EXISTS (SELECT 1 FROM #STG WHERE LEN(YYYYMM) = 6)
        THROW 52004, N'月資料 0 筆（A16_DW_BASE_EX_ACU 沒有起始年月之後的資料），正式表不更新', 1;

    BEGIN TRANSACTION;

        DELETE FROM dbo.H360_SUMMARY
        WHERE LEN(CAST(YYYYMM AS varchar(20))) IN (6, 8);

        INSERT INTO dbo.H360_SUMMARY
        (
            YYYYMM, 銀證自然人共同戶, 總人數, 純銀行客戶人數, 純證券客戶人數, 銀證共同戶_數位戶_大戶投,
            H360數位客戶, 純銀行網銀會員, 純證券電子戶, 銀證共同戶同意筆數,
            共同戶大戶, 共同戶大戶投, [共同戶大戶or大戶投], 同意數
        )
        SELECT
            YYYYMM, 銀證自然人共同戶, 總人數, 純銀行客戶人數, 純證券客戶人數, 銀證共同戶_數位戶_大戶投,
            H360數位客戶, 純銀行網銀會員, 純證券電子戶, 銀證共同戶同意筆數,
            共同戶大戶, 共同戶大戶投, [共同戶大戶or大戶投], 同意數
        FROM #STG;
        SET @Rows = @@ROWCOUNT;

    COMMIT TRANSACTION;

    EXEC dbo.usp_ETL_StepLog @RunId, 60, NULL, 'END', @Rows, N'H360_SUMMARY 已更新（月資料 + 最新日 + 上月底日）';

    /* -----------------------------------------------------------------
       Step 70. 檢核結果
       KPI_DAY_VS_MONTHEND：最新日 vs 上月底日，13 項指標
       KPI_CONSISTENCY    ：總人數 是否 = 純銀行 + 純證券 + 共同戶（不相等代表同一 ID 被分到多類）
       ----------------------------------------------------------------- */
    EXEC dbo.usp_ETL_StepLog @RunId, 70, N'寫入檢核結果', 'START';

    DELETE FROM dbo.ETL_RUN_DETAIL WHERE RUN_ID = @RunId AND ITEM_TYPE = 'CHECK';

    INSERT INTO dbo.ETL_RUN_DETAIL
           (RUN_ID, ITEM_TYPE, ITEM_GROUP, SORT_NO, DATA_DATE, PRE_DATA_DATE, ITEM_NAME, CUR_VALUE, PRE_VALUE, STATUS)
    SELECT @RunId, 'CHECK', 'KPI_DAY_VS_MONTHEND', V.SORT_NO, @DATA_DATE, @BASE_DATE, V.METRIC, V.CUR_V, V.PRE_V, 'INFO'
    FROM      (SELECT * FROM #STG WHERE YYYYMM = @DATA_DATE) C
    LEFT JOIN (SELECT * FROM #STG WHERE YYYYMM = @BASE_DATE) P ON 1 = 1
    CROSS APPLY (VALUES
        ( 1, N'銀證自然人共同戶',         C.銀證自然人共同戶,         P.銀證自然人共同戶),
        ( 2, N'總人數',                   C.總人數,                   P.總人數),
        ( 3, N'純銀行客戶人數',           C.純銀行客戶人數,           P.純銀行客戶人數),
        ( 4, N'純證券客戶人數',           C.純證券客戶人數,           P.純證券客戶人數),
        ( 5, N'銀證共同戶_數位戶_大戶投', C.銀證共同戶_數位戶_大戶投, P.銀證共同戶_數位戶_大戶投),
        ( 6, N'H360數位客戶',             C.H360數位客戶,             P.H360數位客戶),
        ( 7, N'純銀行網銀會員',           C.純銀行網銀會員,           P.純銀行網銀會員),
        ( 8, N'純證券電子戶',             C.純證券電子戶,             P.純證券電子戶),
        ( 9, N'銀證共同戶同意筆數',       C.銀證共同戶同意筆數,       P.銀證共同戶同意筆數),
        (10, N'共同戶大戶',               C.共同戶大戶,               P.共同戶大戶),
        (11, N'共同戶大戶投',             C.共同戶大戶投,             P.共同戶大戶投),
        (12, N'共同戶大戶or大戶投',       C.[共同戶大戶or大戶投],     P.[共同戶大戶or大戶投]),
        (13, N'同意數',                   C.同意數,                   P.同意數)
    ) V (SORT_NO, METRIC, CUR_V, PRE_V);

    INSERT INTO dbo.ETL_RUN_DETAIL
           (RUN_ID, ITEM_TYPE, ITEM_GROUP, SORT_NO, DATA_DATE, ITEM_NAME, CUR_VALUE, PRE_VALUE, STATUS, MSG)
    SELECT @RunId, 'CHECK', 'KPI_CONSISTENCY',
           ROW_NUMBER() OVER (ORDER BY LEN(RTRIM(YYYYMM)) DESC, YYYYMM DESC),
           RTRIM(YYYYMM), RTRIM(YYYYMM),
           總人數,
           ISNULL(純銀行客戶人數, 0) + ISNULL(純證券客戶人數, 0) + ISNULL(銀證自然人共同戶, 0),
           CASE WHEN 總人數 = ISNULL(純銀行客戶人數, 0) + ISNULL(純證券客戶人數, 0) + ISNULL(銀證自然人共同戶, 0)
                THEN 'INFO' ELSE 'WARN' END,
           CASE WHEN 總人數 = ISNULL(純銀行客戶人數, 0) + ISNULL(純證券客戶人數, 0) + ISNULL(銀證自然人共同戶, 0)
                THEN N'一致' ELSE N'不一致：同一 ID 可能被分到多個客群' END
    FROM #STG;

    SELECT @Rows = COUNT(*) FROM dbo.ETL_RUN_DETAIL WHERE RUN_ID = @RunId AND ITEM_TYPE = 'CHECK';
    EXEC dbo.usp_ETL_StepLog @RunId, 70, NULL, 'END', @Rows, N'KPI_DAY_VS_MONTHEND + KPI_CONSISTENCY';

    /* -----------------------------------------------------------------
       Step 80. 共用檢核規則 + 重點摘要 + 信件內容
       ----------------------------------------------------------------- */
    EXEC dbo.usp_ETL_StepLog @RunId, 80, N'檢核評估與信件內容', 'START';

    EXEC dbo.usp_ETL_EvalCheck @RunId;

    SELECT @Msg = N'最新日 ' + @DATA_DATE + N'：銀證自然人共同戶 ' + FORMAT(C.銀證自然人共同戶, N'N0', N'en-US')
                + N'、總人數 ' + FORMAT(C.總人數, N'N0', N'en-US')
                + N'、同意數 ' + FORMAT(C.同意數, N'N0', N'en-US')
                + N'；上月底 ' + @BASE_DATE + N'：銀證自然人共同戶 ' + ISNULL(FORMAT(P.銀證自然人共同戶, N'N0', N'en-US'), N'-')
                + N'；月資料 ' + (SELECT MIN(RTRIM(YYYYMM)) + N'~' + MAX(RTRIM(YYYYMM))
                                  FROM #STG WHERE LEN(YYYYMM) = 6)
    FROM      (SELECT * FROM #STG WHERE YYYYMM = @DATA_DATE) C
    LEFT JOIN (SELECT * FROM #STG WHERE YYYYMM = @BASE_DATE) P ON 1 = 1;

    -- 客群統計大表（與原 Pentaho 信件相同欄位，日資料在上、月資料在下）
    DECLARE @TH  nvarchar(200) = N'<th style="border:1px solid #d9d9d9;padding:4px 8px;background:#f2f2f2;">';
    DECLARE @TDR nvarchar(200) = N'<td style="border:1px solid #d9d9d9;padding:4px 8px;text-align:right;">';

    SET @Html =
          N'<p style="margin:18px 0 6px 0;"><b>(一) H360 客群統計（H360_WORK.dbo.H360_SUMMARY）</b></p>'
        + N'<table style="border-collapse:collapse;font-family:''Microsoft JhengHei'',Arial,sans-serif;font-size:13px;"><tr>'
        + @TH + N'資料期間</th>' + @TH + N'銀證自然人共同戶</th>' + @TH + N'總人數</th>' + @TH + N'純銀行客戶人數</th>'
        + @TH + N'純證券客戶人數</th>' + @TH + N'銀證共同戶_數位戶_大戶投</th>' + @TH + N'H360數位客戶</th>'
        + @TH + N'純銀行網銀會員</th>' + @TH + N'純證券電子戶</th>' + @TH + N'銀證共同戶同意筆數</th>'
        + @TH + N'共同戶大戶</th>' + @TH + N'共同戶大戶投</th>' + @TH + N'共同戶大戶or大戶投</th>' + @TH + N'同意數</th></tr>'
        + ISNULL((
            SELECT CASE WHEN LEN(YYYYMM) = 8 THEN N'<tr style="background:#eef5ff;">' ELSE N'<tr>' END
                 + REPLACE(@TDR, N'text-align:right;', N'') + RTRIM(YYYYMM) + N'</td>'
                 + @TDR + ISNULL(FORMAT(銀證自然人共同戶,         N'N0', N'en-US'), N'') + N'</td>'
                 + @TDR + ISNULL(FORMAT(總人數,                   N'N0', N'en-US'), N'') + N'</td>'
                 + @TDR + ISNULL(FORMAT(純銀行客戶人數,           N'N0', N'en-US'), N'') + N'</td>'
                 + @TDR + ISNULL(FORMAT(純證券客戶人數,           N'N0', N'en-US'), N'') + N'</td>'
                 + @TDR + ISNULL(FORMAT(銀證共同戶_數位戶_大戶投, N'N0', N'en-US'), N'') + N'</td>'
                 + @TDR + ISNULL(FORMAT(H360數位客戶,             N'N0', N'en-US'), N'') + N'</td>'
                 + @TDR + ISNULL(FORMAT(純銀行網銀會員,           N'N0', N'en-US'), N'') + N'</td>'
                 + @TDR + ISNULL(FORMAT(純證券電子戶,             N'N0', N'en-US'), N'') + N'</td>'
                 + @TDR + ISNULL(FORMAT(銀證共同戶同意筆數,       N'N0', N'en-US'), N'') + N'</td>'
                 + @TDR + ISNULL(FORMAT(共同戶大戶,               N'N0', N'en-US'), N'') + N'</td>'
                 + @TDR + ISNULL(FORMAT(共同戶大戶投,             N'N0', N'en-US'), N'') + N'</td>'
                 + @TDR + ISNULL(FORMAT([共同戶大戶or大戶投],     N'N0', N'en-US'), N'') + N'</td>'
                 + @TDR + ISNULL(FORMAT(同意數,                   N'N0', N'en-US'), N'') + N'</td></tr>'
            FROM #STG
            ORDER BY YYYYMM DESC
            FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), N'')
        + N'</table><p style="font-size:12px;color:#888888;">藍底 = 日資料（最新日、上月底日）；其餘為月資料</p>'
        + dbo.fn_ETL_ResultHtml(@RunId, 'KPI_DAY_VS_MONTHEND',
              N'(二) 最新日 ' + @DATA_DATE + N' vs 上月底日 ' + @BASE_DATE,
              N'指標', N'最新日', N'上月底日')
        + CASE WHEN EXISTS (SELECT 1 FROM dbo.ETL_RUN_DETAIL
                            WHERE RUN_ID = @RunId AND ITEM_TYPE = 'CHECK' AND ITEM_GROUP = 'KPI_CONSISTENCY' AND STATUS = 'WARN')
               THEN dbo.fn_ETL_ResultHtml(@RunId, 'KPI_CONSISTENCY',
                        N'(三) 一致性檢核：總人數 = 純銀行 + 純證券 + 共同戶（有不一致，黃底）',
                        N'資料期間', N'總人數', N'三類加總')
               ELSE N'<p style="margin:18px 0 6px 0;"><b>(三) 一致性檢核：總人數 = 純銀行 + 純證券 + 共同戶</b>　'
                  + N'全部 ' + CAST((SELECT COUNT(*) FROM dbo.ETL_RUN_DETAIL
                                     WHERE RUN_ID = @RunId AND ITEM_TYPE = 'CHECK' AND ITEM_GROUP = 'KPI_CONSISTENCY') AS nvarchar(10))
                  + N' 期一致 ✔</p>'
          END;

    UPDATE dbo.ETL_RUN_LOG
       SET SUMMARY_MSG    = @Msg,
           MAIL_BODY_HTML = @Html
     WHERE RUN_ID = @RunId;

    EXEC dbo.usp_ETL_StepLog @RunId, 80, NULL, 'END', NULL, @Msg;
END;
GO
