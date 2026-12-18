/* =====================================================================
   usp_JOB_H360_MONTH_CHECK  H360 月檔檢核（原 Pentaho：test_B360M_S360M_T360_L360）
   來源：H360 月檔檢核.sql
   ---------------------------------------------------------------------
   日期參數：CUT_MONTH（上個月，ETL_DATE_PARAM 設定）
   檢核項目：B360_M、B360_S3VIP、S360_M、L360(MTB01_His)、T360(SITC360_YYYYMM)
   上月筆數：取自 ETL_RUN_DETAIL 歷史（同一支 Job 上個月的檢核結果），不用再掃一次大表
   只讀來源、不改任何正式表 → 隨時可重跑
   執行    ：EXEC dbo.usp_ETL_Run @JobCode = 'H360_MONTH_CHECK';
   ===================================================================== */
USE [H360_WORK];
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.usp_JOB_H360_MONTH_CHECK
    @RunId bigint
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @JobCode   varchar(50) = 'H360_MONTH_CHECK';
    DECLARE @CUT_MONTH char(6)     = dbo.fn_ETL_Param(@RunId, 'CUT_MONTH');
    DECLARE @PrevMonth char(6)     = CONVERT(char(6), DATEADD(MONTH, -1, CONVERT(date, @CUT_MONTH + '01')), 112);
    DECLARE @L360Key   varchar(7)  = LEFT(@CUT_MONTH, 4) + '/' + RIGHT(@CUT_MONTH, 2);   -- MTB01_His.資料日期 前 7 碼 yyyy/MM
    DECLARE @B360M sysname, @S360M sysname, @T360 sysname = N'SITC360_' + @CUT_MONTH, @T360Schema sysname,
            @SQL nvarchar(max), @Cnt bigint, @Rows bigint, @Msg nvarchar(2000), @Html nvarchar(max);

    /* -----------------------------------------------------------------
       Step 10. 找本月月檔表名（同原邏輯：在 B360 / S360 找 *_M_YYYYMM*，取最大）
       找不到直接失敗（原 SQL 會產生空的 SQL，信件變成空表，不易察覺）
       ----------------------------------------------------------------- */
    EXEC dbo.usp_ETL_StepLog @RunId, 10, N'找月檔來源表', 'START';

    SELECT @B360M = MAX(name) FROM B360.sys.tables WHERE name LIKE 'B360_M_' + @CUT_MONTH + '%';
    SELECT @S360M = MAX(name) FROM S360.sys.tables WHERE name LIKE 'S360_M_' + @CUT_MONTH + '%';
    SELECT TOP (1) @T360Schema = TABLE_SCHEMA
    FROM   T360_archive.INFORMATION_SCHEMA.TABLES
    WHERE  TABLE_NAME = @T360;

    SET @Msg = N''
        + CASE WHEN @B360M IS NULL THEN N'、B360.dbo.B360_M_' + @CUT_MONTH + N'*' ELSE N'' END
        + CASE WHEN @B360M IS NOT NULL AND OBJECT_ID(N'B360_archive.dbo.' + QUOTENAME(@B360M), N'U') IS NULL
               THEN N'、B360_archive.dbo.' + @B360M ELSE N'' END
        + CASE WHEN @S360M IS NULL THEN N'、S360.dbo.S360_M_' + @CUT_MONTH + N'*' ELSE N'' END;
    IF @Msg <> N''
    BEGIN
        SET @Msg = N'月檔不存在：' + STUFF(@Msg, 1, 1, N'') + N'（月檔可能尚未產生，產生後重跑即可）';
        THROW 53001, @Msg, 1;
    END;

    -- 實際用到的來源表也記成參數（資料血緣：之後查得到這次看的是哪張表）
    DELETE FROM dbo.ETL_RUN_DETAIL WHERE RUN_ID = @RunId AND ITEM_TYPE = 'PARAM' AND STATUS = 'DERIVED';
    INSERT INTO dbo.ETL_RUN_DETAIL (RUN_ID, ITEM_TYPE, ITEM_GROUP, SORT_NO, ITEM_NAME, ITEM_VALUE, STATUS, MSG)
    VALUES (@RunId, 'PARAM', 'PARAM', 910, N'B360_M_TABLE', N'B360_archive.dbo.' + @B360M, 'DERIVED', N'B360 月檔（表名在 B360 找、筆數在 B360_archive 算，同原邏輯）'),
           (@RunId, 'PARAM', 'PARAM', 920, N'S360_M_TABLE', N'S360.dbo.' + @S360M,         'DERIVED', N'S360 月檔'),
           (@RunId, 'PARAM', 'PARAM', 930, N'T360_TABLE',   ISNULL(N'T360_archive.' + @T360Schema + N'.' + @T360, N'（不存在）T360_archive..' + @T360),
                                                            'DERIVED', N'T360 月表（不存在時標 WARN，不中斷）');

    SET @Msg = @B360M + N'、' + @S360M + N'、T360 ' + CASE WHEN @T360Schema IS NULL THEN N'無資料' ELSE N'有資料' END;
    EXEC dbo.usp_ETL_StepLog @RunId, 10, NULL, 'END', NULL, @Msg;

    /* -----------------------------------------------------------------
       Step 20. 各來源筆數
       ----------------------------------------------------------------- */
    EXEC dbo.usp_ETL_StepLog @RunId, 20, N'計算各來源筆數', 'START';

    CREATE TABLE #CNT
    (
        SORT_NO   int           NOT NULL,
        ITEM      nvarchar(50)  COLLATE DATABASE_DEFAULT NOT NULL,
        SRC_TABLE nvarchar(200) COLLATE DATABASE_DEFAULT NULL,
        CNT       bigint        NULL,
        MSG       nvarchar(200) COLLATE DATABASE_DEFAULT NULL
    );

    -- 1. B360_M（B360_archive）
    SET @SQL = N'SELECT @Cnt = COUNT_BIG(*) FROM [B360_archive].[dbo].' + QUOTENAME(@B360M) + N';';
    EXEC sys.sp_executesql @SQL, N'@Cnt bigint OUTPUT', @Cnt = @Cnt OUTPUT;
    INSERT INTO #CNT VALUES (1, N'B360_M', N'B360_archive.dbo.' + @B360M, @Cnt, NULL);

    -- 2. B360_S3VIP
    SELECT @Cnt = COUNT_BIG(*) FROM [B360].[dbo].[v_B360S3VIP] WHERE YYYYMM = @CUT_MONTH;
    INSERT INTO #CNT VALUES (2, N'B360_S3VIP', N'B360.dbo.v_B360S3VIP（YYYYMM=' + @CUT_MONTH + N'）', @Cnt, NULL);

    -- 3. S360_M
    SET @SQL = N'SELECT @Cnt = COUNT_BIG(*) FROM [S360].[dbo].' + QUOTENAME(@S360M) + N';';
    EXEC sys.sp_executesql @SQL, N'@Cnt bigint OUTPUT', @Cnt = @Cnt OUTPUT;
    INSERT INTO #CNT VALUES (3, N'S360_M', N'S360.dbo.' + @S360M, @Cnt, NULL);

    -- 4. L360（MTB01_His，資料日期前 7 碼 = yyyy/MM）
    SELECT @Cnt = COUNT_BIG(*) FROM [L360_archive].[dbo].[MTB01_His] WHERE LEFT(資料日期, 7) = @L360Key;
    INSERT INTO #CNT VALUES (4, N'L360', N'L360_archive.dbo.MTB01_His（資料日期 ' + @L360Key + N'）', @Cnt, NULL);

    -- 5. T360（原本只看「有沒有表」；有表時順便算筆數）
    IF @T360Schema IS NULL
        INSERT INTO #CNT VALUES (5, N'T360', N'T360_archive..' + @T360, NULL, N'無資料（表不存在）');
    ELSE
    BEGIN
        SET @SQL = N'SELECT @Cnt = COUNT_BIG(*) FROM [T360_archive].' + QUOTENAME(@T360Schema) + N'.' + QUOTENAME(@T360) + N';';
        EXEC sys.sp_executesql @SQL, N'@Cnt bigint OUTPUT', @Cnt = @Cnt OUTPUT;
        INSERT INTO #CNT VALUES (5, N'T360', N'T360_archive.' + @T360Schema + N'.' + @T360, @Cnt, N'有資料');
    END;

    EXEC dbo.usp_ETL_StepLog @RunId, 20, NULL, 'END', 5, N'B360_M / B360_S3VIP / S360_M / L360 / T360';

    /* -----------------------------------------------------------------
       Step 30. 寫入檢核結果（上月筆數取自歷史結果）
       ----------------------------------------------------------------- */
    EXEC dbo.usp_ETL_StepLog @RunId, 30, N'寫入檢核結果', 'START';

    DELETE FROM dbo.ETL_RUN_DETAIL WHERE RUN_ID = @RunId AND ITEM_TYPE = 'CHECK';

    INSERT INTO dbo.ETL_RUN_DETAIL
           (RUN_ID, ITEM_TYPE, ITEM_GROUP, SORT_NO, DATA_DATE, PRE_DATA_DATE, ITEM_NAME, DIM2,
            CUR_VALUE, PRE_VALUE, STATUS, MSG)
    SELECT @RunId, 'CHECK', 'MONTH_CNT', C.SORT_NO, @CUT_MONTH, @PrevMonth, C.ITEM, C.SRC_TABLE,
           C.CNT, H.CUR_VALUE,
           CASE WHEN C.CNT IS NULL OR C.CNT = 0 THEN 'WARN' ELSE 'INFO' END,
           CASE WHEN C.CNT = 0 THEN ISNULL(C.MSG + N'；', N'') + N'本月 0 筆'
                ELSE C.MSG END
    FROM #CNT C
    OUTER APPLY
    (
        SELECT TOP (1) R.CUR_VALUE
        FROM   dbo.ETL_RUN_DETAIL R
        JOIN   dbo.ETL_RUN_LOG L ON L.RUN_ID = R.RUN_ID
        WHERE  L.JOB_CODE    = @JobCode
          AND  R.ITEM_TYPE   = 'CHECK'
          AND  R.ITEM_GROUP  = 'MONTH_CNT'
          AND  R.ITEM_NAME   = C.ITEM
          AND  R.DATA_DATE   = @PrevMonth
          AND  L.STATUS IN ('SUCCESS', 'WARN')
        ORDER BY R.RUN_ID DESC
    ) H;
    SET @Rows = @@ROWCOUNT;

    EXEC dbo.usp_ETL_StepLog @RunId, 30, NULL, 'END', @Rows, N'MONTH_CNT';

    /* -----------------------------------------------------------------
       Step 40. 共用檢核規則 + 重點摘要 + 信件內容
       ----------------------------------------------------------------- */
    EXEC dbo.usp_ETL_StepLog @RunId, 40, N'檢核評估與信件內容', 'START';

    EXEC dbo.usp_ETL_EvalCheck @RunId;

    SET @Msg = N'資料月份 ' + @CUT_MONTH + N'：' + STUFF((
        SELECT N'、' + ITEM_NAME + N' ' + ISNULL(FORMAT(CUR_VALUE, N'N0', N'en-US'), N'無資料')
        FROM  dbo.ETL_RUN_DETAIL
        WHERE RUN_ID = @RunId AND ITEM_TYPE = 'CHECK' AND ITEM_GROUP = 'MONTH_CNT'
        ORDER BY SORT_NO
        FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 1, N'');

    SET @Html = dbo.fn_ETL_ResultHtml(@RunId, 'MONTH_CNT',
                    N'H360 月檔檢核　資料月份 ' + @CUT_MONTH + N'（上月 = ' + @PrevMonth + N'，取自歷史檢核結果）',
                    N'檢核項目|來源表', N'本月筆數', N'上月筆數')
              + CASE WHEN EXISTS (SELECT 1 FROM dbo.ETL_RUN_DETAIL
                                  WHERE RUN_ID = @RunId AND ITEM_TYPE = 'CHECK' AND ITEM_GROUP = 'MONTH_CNT' AND PRE_VALUE IS NULL)
                     THEN N'<p style="font-size:12px;color:#888888;">上月筆數空白：Log 裡還沒有上個月的成功紀錄'
                        + N'（首次上線屬正常；也可用 @RunDate 補跑上個月建立基準）。</p>'
                     ELSE N'' END;

    UPDATE dbo.ETL_RUN_LOG
       SET SUMMARY_MSG    = @Msg,
           MAIL_BODY_HTML = @Html
     WHERE RUN_ID = @RunId;

    EXEC dbo.usp_ETL_StepLog @RunId, 40, NULL, 'END', NULL, @Msg;
END;
GO
