/* =====================================================================
   usp_JOB_B360_S360_D  B360_S360 日檔檢核（原 Pentaho：test_B360_S360_D_mail）
   ---------------------------------------------------------------------
   取代原本 3 支 SQL：
     S360關鍵指標v3.sql      → Step 20
     B360關鍵指標v3.sql      → Step 30
     B360_S360日檔檢核v3.sql → Step 40（用分組加總算筆數，不再重掃大表）
   日期參數：CUR_DATE / PRE_DATE（由 usp_ETL_ResolveDateParam 依 ETL_DATE_PARAM 推算）
   產出    ：ETL_RUN_DETAIL 檢核結果（S360_KPI / B360_KPI / DAILY_CNT）+ 信件內容
   只讀來源、不改任何正式表 → 隨時可重跑
   執行    ：EXEC dbo.usp_ETL_Run @JobCode = 'B360_S360_D';（不要直接呼叫本 SP）
   ===================================================================== */
USE [H360_WORK];
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.usp_JOB_B360_S360_D
    @RunId bigint
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @CUR_DATE char(8)     = dbo.fn_ETL_Param(@RunId, 'CUR_DATE');
    DECLARE @PRE_DATE char(8)     = dbo.fn_ETL_Param(@RunId, 'PRE_DATE');
    DECLARE @SQL nvarchar(max), @Tpl nvarchar(max), @Rows bigint, @Msg nvarchar(2000), @Html nvarchar(max);

    /* -----------------------------------------------------------------
       Step 10. 檢查來源表（自動推算時已確認；手動指定日期時這裡再擋一次）
       ----------------------------------------------------------------- */
    EXEC dbo.usp_ETL_StepLog @RunId, 10, N'檢查來源日檔', 'START';

    IF @CUR_DATE <= @PRE_DATE
    BEGIN
        SET @Msg = N'本期日期 ' + @CUR_DATE + N' 必須晚於前期日期 ' + @PRE_DATE;
        THROW 51001, @Msg, 1;
    END;

    SET @Msg = N''
        + CASE WHEN OBJECT_ID(N'S360.dbo.S360_D_' + @CUR_DATE, N'U') IS NULL THEN N'、S360.dbo.S360_D_' + @CUR_DATE ELSE N'' END
        + CASE WHEN OBJECT_ID(N'S360.dbo.S360_D_' + @PRE_DATE, N'U') IS NULL THEN N'、S360.dbo.S360_D_' + @PRE_DATE ELSE N'' END
        + CASE WHEN OBJECT_ID(N'B360_archive.dbo.B360_D_' + @CUR_DATE, N'U') IS NULL THEN N'、B360_archive.dbo.B360_D_' + @CUR_DATE ELSE N'' END
        + CASE WHEN OBJECT_ID(N'B360_archive.dbo.B360_D_' + @PRE_DATE, N'U') IS NULL THEN N'、B360_archive.dbo.B360_D_' + @PRE_DATE ELSE N'' END;
    IF @Msg <> N''
    BEGIN
        SET @Msg = N'來源日檔不存在：' + STUFF(@Msg, 1, 1, N'');
        THROW 51002, @Msg, 1;
    END;

    SET @Msg = N'本期 ' + @CUR_DATE + N'／前期 ' + @PRE_DATE + N'，S360_D_ 與 B360_D_ 共 4 張表皆存在';
    EXEC dbo.usp_ETL_StepLog @RunId, 10, NULL, 'END', 4, @Msg;

    -- 分組計數暫存：SRC（S360/B360）× PERIOD（CUR/PRE）× 5 個維度
    CREATE TABLE #KPI
    (
        SRC    varchar(10)  NOT NULL,
        PERIOD char(3)      NOT NULL,
        DIM1   nvarchar(50) COLLATE DATABASE_DEFAULT NOT NULL,
        DIM2   nvarchar(50) COLLATE DATABASE_DEFAULT NOT NULL,
        DIM3   nvarchar(50) COLLATE DATABASE_DEFAULT NOT NULL,
        DIM4   nvarchar(50) COLLATE DATABASE_DEFAULT NOT NULL,
        DIM5   nvarchar(50) COLLATE DATABASE_DEFAULT NOT NULL,
        CNT    bigint       NOT NULL
    );

    /* -----------------------------------------------------------------
       Step 20. S360 關鍵指標（邏輯同 S360關鍵指標v3.sql）
       本期、前期共用同一段 SQL，只換 {TABLE} → 規則只要改一個地方
       ----------------------------------------------------------------- */
    EXEC dbo.usp_ETL_StepLog @RunId, 20, N'S360 關鍵指標分組計數', 'START';

    SET @Tpl = N'
    INSERT INTO #KPI (SRC, PERIOD, DIM1, DIM2, DIM3, DIM4, DIM5, CNT)
    SELECT ''S360'', @PERIOD, S_客戶身分, S_客戶交易狀態, S_有效戶記號, S_數位客戶, 大戶投客群註記, COUNT_BIG(*)
    FROM
    (
        SELECT
            CASE WHEN OS.[是否自然人] = ''1'' THEN N''自然人''
                 WHEN OS.[是否自然人] = ''0'' THEN N''法人''
                 ELSE N''無'' END AS S_客戶身分,

            CASE WHEN OS.複委託靜止狀態 IN (''1'',''0'',''6'')
                   OR OS.現貨靜止狀態   IN (''1'',''0'',''6'')
                   OR OS.期貨靜止狀態   IN (''1'',''0'',''6'')
                   OR OS.基金靜止狀態   IN (''1'',''0'',''6'') THEN N''有交易''
                 WHEN OS.複委託靜止狀態 IN (''2'',''3'',''4'',''5'')
                   OR OS.現貨靜止狀態   IN (''2'',''3'',''4'',''5'')
                   OR OS.期貨靜止狀態   IN (''2'',''3'',''4'',''5'')
                   OR OS.基金靜止狀態   IN (''2'',''3'',''4'',''5'') THEN N''無交易''
                 WHEN OS.複委託靜止狀態 = ''-1''
                   OR OS.現貨靜止狀態   = ''-1''
                   OR OS.期貨靜止狀態   = ''-1''
                   OR OS.基金靜止狀態   = ''-1'' THEN N''無帳戶''
                 ELSE N''無'' END AS S_客戶交易狀態,

            CASE WHEN OS.[現貨帳戶數] > 0 OR OS.[複委託帳戶數] > 0 OR OS.[期貨帳戶數] > 0
                   OR OS.[信託基金帳戶數] > 0 OR OS.[集保基金帳戶數] > 0
                 THEN 1 ELSE 0 END AS S_有效戶記號,

            CASE WHEN ISNULL(OS.[是否現貨電子戶], 0) + ISNULL(OS.[是否複委託電子戶], 0) >= 1
                 THEN 1 ELSE 0 END AS S_數位客戶,

            CASE WHEN ISNULL(OS.[現貨現有大戶投線上開戶數], 0) + ISNULL(OS.[複委託現有大戶投線上開戶數], 0) > 0
                 THEN 1 ELSE 0 END AS 大戶投客群註記
        FROM S360.dbo.{TABLE} OS
    ) X
    GROUP BY S_客戶身分, S_客戶交易狀態, S_有效戶記號, S_數位客戶, 大戶投客群註記;';

    SET @SQL = REPLACE(@Tpl, N'{TABLE}', QUOTENAME(N'S360_D_' + @CUR_DATE));
    EXEC sys.sp_executesql @SQL, N'@PERIOD char(3)', @PERIOD = 'CUR';
    SET @SQL = REPLACE(@Tpl, N'{TABLE}', QUOTENAME(N'S360_D_' + @PRE_DATE));
    EXEC sys.sp_executesql @SQL, N'@PERIOD char(3)', @PERIOD = 'PRE';

    SELECT @Rows = COUNT(*) FROM #KPI WHERE SRC = 'S360';
    EXEC dbo.usp_ETL_StepLog @RunId, 20, NULL, 'END', @Rows, N'分組列數（本期+前期）';

    /* -----------------------------------------------------------------
       Step 30. B360 關鍵指標（邏輯同 B360關鍵指標v3.sql）
       ----------------------------------------------------------------- */
    EXEC dbo.usp_ETL_StepLog @RunId, 30, N'B360 關鍵指標分組計數', 'START';

    SET @Tpl = N'
    INSERT INTO #KPI (SRC, PERIOD, DIM1, DIM2, DIM3, DIM4, DIM5, CNT)
    SELECT ''B360'', @PERIOD, B_客戶身分, B_客戶交易狀態, B_有效戶記號, B_數位客戶, B_大咖客群, COUNT_BIG(*)
    FROM
    (
        SELECT
            CASE WHEN [公司戶記號_日] = N''1'' THEN N''公司戶''
                 WHEN [公司戶記號_日] = N''0'' THEN N''個人戶''
                 ELSE N''無'' END AS B_客戶身分,

            CASE WHEN [最近交易日_日] IS NOT NULL
                   OR [存款最近交易日_日] IS NOT NULL
                   OR [證券最近交易日_日] IS NOT NULL
                   OR [放款最近交易日_日] IS NOT NULL
                   OR [信託最近交易日_日] IS NOT NULL THEN N''有交易''
                 WHEN [存款記號_日] = N''1'' OR [信用卡記號_日] = N''1''
                   OR [放款記號_日] = N''1'' OR [信貸記號_日] = N''1''
                   OR [人身保險記號_日] = N''1'' OR [產險記號_日] = N''1''
                   OR [網路會員記號_日] = N''1'' THEN N''無交易''
                 WHEN ISNULL([存款記號_日], N''0'') <> N''1''
                  AND ISNULL([信用卡記號_日], N''0'') <> N''1''
                  AND ISNULL([放款記號_日], N''0'') <> N''1''
                  AND ISNULL([信貸記號_日], N''0'') <> N''1''
                  AND ISNULL([人身保險記號_日], N''0'') <> N''1''
                  AND ISNULL([產險記號_日], N''0'') <> N''1'' THEN N''無帳戶''
                 ELSE N''無'' END AS B_客戶交易狀態,

            CASE WHEN [存款記號_日] = N''1'' OR [信用卡記號_日] = N''1''
                   OR [放款記號_日] = N''1'' OR [信貸記號_日] = N''1''
                   OR [人身保險記號_日] = N''1'' OR [產險記號_日] = N''1''
                   OR [網路會員記號_日] = N''1''
                 THEN 1 ELSE 0 END AS B_有效戶記號,

            CASE WHEN [數位帳戶記號_日] = 1 OR [網路服務記號_日] = 1
                   OR [網路會員記號_日] = N''1'' OR [Line_綁定狀態_日] = 1
                 THEN 1 ELSE 0 END AS B_數位客戶,

            CASE WHEN [大咖_綁定狀態_日] = 1 OR [大咖_登入狀態_日] = 1
                 THEN 1 ELSE 0 END AS B_大咖客群
        FROM B360_archive.dbo.{TABLE}
    ) X
    GROUP BY B_客戶身分, B_客戶交易狀態, B_有效戶記號, B_數位客戶, B_大咖客群;';

    SET @SQL = REPLACE(@Tpl, N'{TABLE}', QUOTENAME(N'B360_D_' + @CUR_DATE));
    EXEC sys.sp_executesql @SQL, N'@PERIOD char(3)', @PERIOD = 'CUR';
    SET @SQL = REPLACE(@Tpl, N'{TABLE}', QUOTENAME(N'B360_D_' + @PRE_DATE));
    EXEC sys.sp_executesql @SQL, N'@PERIOD char(3)', @PERIOD = 'PRE';

    SELECT @Rows = COUNT(*) FROM #KPI WHERE SRC = 'B360';
    EXEC dbo.usp_ETL_StepLog @RunId, 30, NULL, 'END', @Rows, N'分組列數（本期+前期）';

    /* -----------------------------------------------------------------
       Step 40. 寫入檢核結果（可重跑：先刪本次 RUN_ID 的結果）
       - S360_KPI / B360_KPI：本期、前期依維度對齊（前期有、本期沒有的分組也會列出）
       - DAILY_CNT：各分組加總 = 整張日檔筆數（每筆只落在一個分組），等同原本 COUNT(*)
       ----------------------------------------------------------------- */
    EXEC dbo.usp_ETL_StepLog @RunId, 40, N'寫入檢核結果', 'START';

    DELETE FROM dbo.ETL_RUN_DETAIL WHERE RUN_ID = @RunId AND ITEM_TYPE = 'CHECK';

    INSERT INTO dbo.ETL_RUN_DETAIL
           (RUN_ID, ITEM_TYPE, ITEM_GROUP, SORT_NO, DATA_DATE, PRE_DATA_DATE,
            ITEM_NAME, DIM2, DIM3, DIM4, DIM5, CUR_VALUE, PRE_VALUE, STATUS)
    SELECT @RunId, 'CHECK', K.SRC + '_KPI',
           ROW_NUMBER() OVER (PARTITION BY K.SRC ORDER BY K.DIM1, K.DIM2, K.DIM3, K.DIM4, K.DIM5),
           @CUR_DATE, @PRE_DATE,
           K.DIM1, K.DIM2, K.DIM3, K.DIM4, K.DIM5, K.CUR_CNT, K.PRE_CNT, 'INFO'
    FROM
    (
        SELECT SRC, DIM1, DIM2, DIM3, DIM4, DIM5,
               SUM(CASE WHEN PERIOD = 'CUR' THEN CNT ELSE 0 END) AS CUR_CNT,
               SUM(CASE WHEN PERIOD = 'PRE' THEN CNT ELSE 0 END) AS PRE_CNT
        FROM   #KPI
        GROUP BY SRC, DIM1, DIM2, DIM3, DIM4, DIM5
    ) K;

    INSERT INTO dbo.ETL_RUN_DETAIL
           (RUN_ID, ITEM_TYPE, ITEM_GROUP, SORT_NO, DATA_DATE, PRE_DATA_DATE, ITEM_NAME, DIM2, CUR_VALUE, PRE_VALUE, STATUS)
    SELECT @RunId, 'CHECK', 'DAILY_CNT',
           CASE SRC WHEN 'S360' THEN 1 ELSE 2 END,
           @CUR_DATE, @PRE_DATE,
           SRC + N'_D_' + @CUR_DATE,
           SRC + N'_D_' + @PRE_DATE,
           SUM(CASE WHEN PERIOD = 'CUR' THEN CNT ELSE 0 END),
           SUM(CASE WHEN PERIOD = 'PRE' THEN CNT ELSE 0 END),
           'INFO'
    FROM   #KPI
    GROUP BY SRC;

    SELECT @Rows = COUNT(*) FROM dbo.ETL_RUN_DETAIL WHERE RUN_ID = @RunId AND ITEM_TYPE = 'CHECK';
    EXEC dbo.usp_ETL_StepLog @RunId, 40, NULL, 'END', @Rows, N'S360_KPI + B360_KPI + DAILY_CNT';

    /* -----------------------------------------------------------------
       Step 50. 共用檢核規則 + 重點摘要 + 信件內容
       ----------------------------------------------------------------- */
    EXEC dbo.usp_ETL_StepLog @RunId, 50, N'檢核評估與信件內容', 'START';

    EXEC dbo.usp_ETL_EvalCheck @RunId;

    SET @Msg = STUFF((
        SELECT N'；' + ITEM_NAME + N' ' + FORMAT(CUR_VALUE, N'N0', N'en-US') + N' 筆（前期 '
             + FORMAT(PRE_VALUE, N'N0', N'en-US') + N'，'
             + ISNULL(CASE WHEN DIFF_PCT > 0 THEN N'+' ELSE N'' END + FORMAT(DIFF_PCT, N'0.##', N'en-US') + N'%', N'-') + N'）'
        FROM  dbo.ETL_RUN_DETAIL
        WHERE RUN_ID = @RunId AND ITEM_TYPE = 'CHECK' AND ITEM_GROUP = 'DAILY_CNT'
        ORDER BY SORT_NO
        FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 1, N'');

    SET @Html =
          dbo.fn_ETL_ResultHtml(@RunId, 'S360_KPI',
              N'(一) S360 關鍵指標　本期 ' + @CUR_DATE + N' vs 前期 ' + @PRE_DATE,
              N'S_客戶身分|S_客戶交易狀態|S_有效戶記號|S_數位客戶|大戶投客群註記', N'本月客戶數', N'上月客戶數')
        + dbo.fn_ETL_ResultHtml(@RunId, 'B360_KPI',
              N'(二) B360 關鍵指標　本期 ' + @CUR_DATE + N' vs 前期 ' + @PRE_DATE,
              N'B_客戶身分|B_客戶交易狀態|B_有效戶記號|B_數位客戶|B_大咖客群', N'本月客戶數', N'上月客戶數')
        + dbo.fn_ETL_ResultHtml(@RunId, 'DAILY_CNT',
              N'(三) B360_S360 日檔筆數檢驗',
              N'本期日檔|前期日檔', N'本月筆數', N'上月筆數');

    UPDATE dbo.ETL_RUN_LOG
       SET SUMMARY_MSG    = @Msg,
           MAIL_BODY_HTML = @Html
     WHERE RUN_ID = @RunId;

    EXEC dbo.usp_ETL_StepLog @RunId, 50, NULL, 'END', NULL, @Msg;
END;
GO
