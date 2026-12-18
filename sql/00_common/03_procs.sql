/* =====================================================================
   03_procs.sql  共用 SP（所有 Job 共用，一般不需要改）
   ---------------------------------------------------------------------
   usp_ETL_Run               ★ 唯一入口：SQL Agent / 手動重跑都呼叫它
   usp_ETL_ResolveDateParam  依 ETL_DATE_PARAM 推算日期參數 → ETL_RUN_PARAM
   usp_ETL_StepLog           記步驟 Log
   usp_ETL_EvalCheck         共用檢核規則（本期 0 筆、變動% 超過門檻 → WARN）
   usp_ETL_SendMail          寄成功 / 警示 / 失敗信（也可預覽、重寄）
   ===================================================================== */
USE [H360_WORK];
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* ---------------------------------------------------------------------
   usp_ETL_StepLog
   每一步開始呼叫 START、結束呼叫 END；失敗時 usp_ETL_Run 會把 RUNNING 的步驟改成 FAIL
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.usp_ETL_StepLog
    @RunId    bigint,
    @StepNo   int,
    @StepName nvarchar(100)  = NULL,
    @Action   varchar(5)     = 'START',   -- START / END
    @RowCnt   bigint         = NULL,
    @Msg      nvarchar(2000) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    IF @Action = 'START'
        INSERT INTO dbo.ETL_RUN_STEP_LOG (RUN_ID, STEP_NO, STEP_NAME, STATUS, START_TIME)
        VALUES (@RunId, @StepNo, ISNULL(@StepName, N'Step ' + CAST(@StepNo AS nvarchar(10))), 'RUNNING', SYSDATETIME());
    ELSE
        UPDATE dbo.ETL_RUN_STEP_LOG
           SET STATUS   = 'OK',
               END_TIME = SYSDATETIME(),
               ROW_CNT  = @RowCnt,
               MSG      = @Msg
         WHERE RUN_ID  = @RunId
           AND STEP_NO = @StepNo;
END;
GO

/* ---------------------------------------------------------------------
   usp_ETL_ResolveDateParam
   全部日期都由 RUN_DATE（基準今天）推出來 → 要補跑某天，只要換 RUN_DATE

   規則代碼 PARAM_RULE（新增 Job 時優先沿用；真的不夠再加一個 ELSE IF）
   ┌─────────────────────────┬──────────────────────────────────────────────┐
   │ LAST_FRI                │ 上一個週五（不含今天）                        │
   │ LAST_FRI_4W             │ 上一個週五再往前 28 天                        │
   │ BIZDAY_NEAR_LAST_FRI    │ 以上週五為準找營業日：先往後、找不到再往前    │
   │ BIZDAY_NEAR_LAST_FRI_4W │ 同上，基準改為 4 週前的週五                   │
   │ BIZDAY_LATEST           │ 今天以前最近一個營業日                        │
   │ BIZDAY_PREV_MONTH_END   │ 上月底（含）以前最近一個營業日                │
   │ PREV_MONTH              │ 上個月 YYYYMM                                 │
   │ FIXED                   │ 固定值（RULE_ARG）                            │
   │ LATEST_B360_M_TABLE     │ B360_archive 最新的 B360_M_ 月檔表名          │
   │ LATEST_DSM_TABLE        │ HDS 最新的 H360_DSM_ 表名                     │
   └─────────────────────────┴──────────────────────────────────────────────┘
   ※ BIZDAY_* 都要求 S360_D_ 與 B360_D_ 兩張日檔都已存在（見 fn_ETL_PickBizDay）
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.usp_ETL_ResolveDateParam
    @RunId bigint
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @JobCode varchar(50), @RunDate date;
    SELECT @JobCode = JOB_CODE, @RunDate = RUN_DATE
    FROM   dbo.ETL_RUN_LOG
    WHERE  RUN_ID = @RunId;

    /* 共用基準日 */
    DECLARE @Today        char(8) = CONVERT(char(8), @RunDate, 112);
    DECLARE @Yesterday    char(8) = CONVERT(char(8), DATEADD(DAY, -1, @RunDate), 112);
    -- 上一個週五（不含今天）。1900-01-06 是週六：週六退 1 天、週日退 2 天…週五退 7 天
    -- （與原 SQL 的 @@DATEFIRST 寫法結果相同，但不受 DATEFIRST / 語系設定影響）
    DECLARE @LastFri      date    = DATEADD(DAY, -(DATEDIFF(DAY, '19000106', @RunDate) % 7 + 1), @RunDate);
    DECLARE @LastFriS     char(8) = CONVERT(char(8), @LastFri, 112);
    DECLARE @LastFri4W    char(8) = CONVERT(char(8), DATEADD(DAY, -28, @LastFri), 112);
    DECLARE @PrevMonthEnd char(8) = CONVERT(char(8), EOMONTH(@RunDate, -1), 112);
    DECLARE @PrevMonth    char(6) = CONVERT(char(6), DATEADD(MONTH, -1, @RunDate), 112);

    DECLARE @Name varchar(50), @Sort int, @Rule varchar(50), @Arg nvarchar(100),
            @Manual nvarchar(100), @ValidUntil date, @Required bit, @Desc nvarchar(200),
            @Value nvarchar(200), @Source varchar(10), @Missing nvarchar(2000) = N'', @Msg nvarchar(2000);

    -- 可重複呼叫：先清掉本次 RUN 已推算的參數
    DELETE FROM dbo.ETL_RUN_PARAM WHERE RUN_ID = @RunId AND VALUE_SOURCE IN ('AUTO', 'MANUAL');

    IF NOT EXISTS (SELECT 1 FROM dbo.ETL_DATE_PARAM WHERE JOB_CODE = @JobCode)
        RETURN;   -- 這支 Job 不需要日期參數

    DECLARE cur CURSOR LOCAL FAST_FORWARD FOR
        SELECT PARAM_NAME, SORT_NO, PARAM_RULE, RULE_ARG, MANUAL_VALUE, MANUAL_VALID_UNTIL, IS_REQUIRED, DESCRIPTION
        FROM   dbo.ETL_DATE_PARAM
        WHERE  JOB_CODE = @JobCode
        ORDER BY SORT_NO, PARAM_NAME;

    OPEN cur;
    FETCH NEXT FROM cur INTO @Name, @Sort, @Rule, @Arg, @Manual, @ValidUntil, @Required, @Desc;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        SELECT @Value = NULL, @Source = 'AUTO';

        IF @Manual IS NOT NULL AND @ValidUntil >= CAST(GETDATE() AS date)
            SELECT @Value = @Manual, @Source = 'MANUAL';
        ELSE IF @Rule = 'LAST_FRI'
            SET @Value = @LastFriS;
        ELSE IF @Rule = 'LAST_FRI_4W'
            SET @Value = @LastFri4W;
        ELSE IF @Rule = 'BIZDAY_NEAR_LAST_FRI'
            SELECT @Value = DATE_YMD FROM dbo.fn_ETL_PickBizDay(@LastFriS, @Today, 'NEAR');
        ELSE IF @Rule = 'BIZDAY_NEAR_LAST_FRI_4W'
            SELECT @Value = DATE_YMD FROM dbo.fn_ETL_PickBizDay(@LastFri4W, @Today, 'NEAR');
        ELSE IF @Rule = 'BIZDAY_LATEST'
            SELECT @Value = DATE_YMD FROM dbo.fn_ETL_PickBizDay(@Yesterday, @Yesterday, 'BACK');
        ELSE IF @Rule = 'BIZDAY_PREV_MONTH_END'
            SELECT @Value = DATE_YMD FROM dbo.fn_ETL_PickBizDay(@PrevMonthEnd, @PrevMonthEnd, 'BACK');
        ELSE IF @Rule = 'PREV_MONTH'
            SET @Value = @PrevMonth;
        ELSE IF @Rule = 'FIXED'
            SET @Value = @Arg;
        ELSE IF @Rule = 'LATEST_B360_M_TABLE'      -- 同原 SQL：LIKE 'B360_M_[0-9]%'，取年月最大
            SELECT TOP (1) @Value = t.name
            FROM   B360_archive.sys.tables t
            WHERE  t.name LIKE 'B360_M_[0-9]%'
            ORDER BY RIGHT(t.name, 6) DESC;
        ELSE IF @Rule = 'LATEST_DSM_TABLE'         -- 同原 SQL：H360_DSM_YYYYMM 取最大
            SELECT TOP (1) @Value = t.name
            FROM   HDS.sys.tables t
            WHERE  t.name LIKE 'H360_DSM_[0-9][0-9][0-9][0-9][0-9][0-9]'
            ORDER BY t.name DESC;
        ELSE
        BEGIN
            SET @Msg = N'ETL_DATE_PARAM 規則代碼不存在：' + @JobCode + N'.' + @Name + N' = ' + ISNULL(@Rule, N'NULL');
            THROW 50010, @Msg, 1;
        END;

        INSERT INTO dbo.ETL_RUN_PARAM (RUN_ID, PARAM_NAME, SORT_NO, PARAM_VALUE, VALUE_SOURCE, PARAM_RULE, DESCRIPTION)
        VALUES (@RunId, @Name, @Sort, @Value, @Source, @Rule, @Desc);

        IF @Value IS NULL AND @Required = 1
            SET @Missing = @Missing + N'、' + @Name + N'（' + @Rule + N'）';

        FETCH NEXT FROM cur INTO @Name, @Sort, @Rule, @Arg, @Manual, @ValidUntil, @Required, @Desc;
    END;

    CLOSE cur;
    DEALLOCATE cur;

    IF @Missing <> N''
    BEGIN
        SET @Msg = N'日期參數推算不出來：' + STUFF(@Missing, 1, 1, N'')
                 + N'。可能原因：營業日檔 S360_CALENDER 未更新，或 S360_D_ / B360_D_ / 月檔 尚未產生。';
        THROW 50011, @Msg, 1;
    END;
END;
GO

/* ---------------------------------------------------------------------
   usp_ETL_EvalCheck  共用檢核規則（各 Job 寫完 ETL_CHECK_RESULT 後呼叫）
   規則 1：本期 0 筆、前期有資料            → WARN
   規則 2：|變動%| >= ETL_JOB_CONFIG.WARN_DIFF_PCT → WARN（NULL 表示不判斷）
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.usp_ETL_EvalCheck
    @RunId bigint
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @WarnPct decimal(9,2);
    SELECT @WarnPct = c.WARN_DIFF_PCT
    FROM   dbo.ETL_RUN_LOG r
    JOIN   dbo.ETL_JOB_CONFIG c ON c.JOB_CODE = r.JOB_CODE
    WHERE  r.RUN_ID = @RunId;

    UPDATE dbo.ETL_CHECK_RESULT
       SET CHECK_STATUS = 'WARN',
           CHECK_MSG    = ISNULL(CHECK_MSG + N'；', N'') + N'本期為 0'
     WHERE RUN_ID = @RunId
       AND CHECK_STATUS = 'INFO'
       AND CUR_VALUE = 0
       AND PRE_VALUE > 0;

    IF @WarnPct IS NOT NULL
        UPDATE dbo.ETL_CHECK_RESULT
           SET CHECK_STATUS = 'WARN',
               CHECK_MSG    = ISNULL(CHECK_MSG + N'；', N'') + N'變動超過 ' + FORMAT(@WarnPct, N'0.##', N'en-US') + N'%'
         WHERE RUN_ID = @RunId
           AND CHECK_STATUS = 'INFO'
           AND ABS(DIFF_PCT) >= @WarnPct;
END;
GO

/* ---------------------------------------------------------------------
   usp_ETL_SendMail
   - 主旨：[Success] / [Warning] / [Error] + Job 名稱 + 主要日期參數
   - 內容：執行資訊、(失敗時)錯誤資訊、日期參數、檢核結果、執行步驟
   - @Preview = 1：不寄信，只回傳主旨與 HTML（SSMS 預覽 / 確認版面用）
   - 重寄某一次：EXEC dbo.usp_ETL_SendMail @RunId = 123;
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.usp_ETL_SendMail
    @RunId   bigint,
    @Preview bit = 0
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @JobCode varchar(50), @JobName nvarchar(100), @Status varchar(10),
            @Profile sysname, @To nvarchar(1000), @Cc nvarchar(1000),
            @OnSuccess bit, @OnFail bit, @MainParam varchar(50),
            @Subject nvarchar(255), @Body nvarchar(max), @Info nvarchar(max), @Params nvarchar(max),
            @Steps nvarchar(max), @Err nvarchar(max) = N'', @Detail nvarchar(max),
            @MailItemId int, @Rc int;

    DECLARE @TABLE nvarchar(300) = N'<table style="border-collapse:collapse;font-family:''Microsoft JhengHei'',Arial,sans-serif;font-size:13px;">';
    DECLARE @TH    nvarchar(200) = N'<th style="border:1px solid #d9d9d9;padding:4px 8px;background:#f2f2f2;text-align:left;white-space:nowrap;">';
    DECLARE @TD    nvarchar(200) = N'<td style="border:1px solid #d9d9d9;padding:4px 8px;">';
    DECLARE @H     nvarchar(100) = N'<p style="margin:18px 0 6px 0;font-size:15px;"><b>';

    SELECT @JobCode   = r.JOB_CODE,
           @JobName   = c.JOB_NAME,
           @Status    = r.STATUS,
           @Profile   = c.MAIL_PROFILE,
           @To        = c.MAIL_TO,
           @Cc        = c.MAIL_CC,
           @OnSuccess = c.MAIL_ON_SUCCESS,
           @OnFail    = c.MAIL_ON_FAIL,
           @MainParam = c.MAIN_PARAM,
           @Detail    = r.MAIL_BODY_HTML
    FROM   dbo.ETL_RUN_LOG r
    JOIN   dbo.ETL_JOB_CONFIG c ON c.JOB_CODE = r.JOB_CODE
    WHERE  r.RUN_ID = @RunId;

    IF @JobCode IS NULL
        THROW 50020, N'usp_ETL_SendMail：找不到這個 RUN_ID', 1;

    IF @Preview = 0 AND ((@Status = 'FAIL' AND @OnFail = 0) OR (@Status <> 'FAIL' AND @OnSuccess = 0))
    BEGIN
        UPDATE dbo.ETL_RUN_LOG SET MAIL_STATUS = N'依 ETL_JOB_CONFIG 設定不寄信' WHERE RUN_ID = @RunId;
        RETURN;
    END;

    /* 主旨 */
    SET @Subject = N'['
                 + CASE @Status WHEN 'SUCCESS' THEN N'Success' WHEN 'WARN' THEN N'Warning'
                                WHEN 'FAIL' THEN N'Error' ELSE @Status END
                 + N'] ' + @JobName
                 + ISNULL(N'｜' + @MainParam + N' ' + dbo.fn_ETL_Param(@RunId, @MainParam), N'');

    /* 一、執行資訊 */
    SELECT @Info =
          @TABLE
        + N'<tr>' + @TH + N'Job</th>'      + @TD + @JobName + N'（' + @JobCode + N'）</td></tr>'
        + N'<tr>' + @TH + N'執行結果</th>' + @TD
        + CASE r.STATUS WHEN 'SUCCESS' THEN N'<b style="color:#1e7e34;">成功</b>'
                        WHEN 'WARN'    THEN N'<b style="color:#b8860b;">成功，但有 ' + CAST(ISNULL(r.WARN_CNT, 0) AS nvarchar(10)) + N' 筆檢核警示（黃底）</b>'
                        WHEN 'FAIL'    THEN N'<b style="color:#c82333;">失敗</b>'
                        ELSE r.STATUS END + N'</td></tr>'
        + N'<tr>' + @TH + N'RUN_ID</th>'   + @TD + CAST(r.RUN_ID AS nvarchar(20)) + N'</td></tr>'
        + N'<tr>' + @TH + N'執行時間</th>' + @TD + CONVERT(nvarchar(19), r.START_TIME, 120) + N' ~ '
        + ISNULL(CONVERT(nvarchar(19), r.END_TIME, 120), N'') + ISNULL(N'（' + CAST(r.DURATION_SEC AS nvarchar(20)) + N' 秒）', N'') + N'</td></tr>'
        + N'<tr>' + @TH + N'觸發方式</th>' + @TD + r.TRIGGER_TYPE + N' / ' + r.RUN_BY
        + N'（基準日 ' + CONVERT(nvarchar(10), r.RUN_DATE, 120) + N'）</td></tr>'
        + N'<tr>' + @TH + N'重點摘要</th>' + @TD + ISNULL(r.SUMMARY_MSG, N'') + N'</td></tr>'
        + N'</table>',
           @Err = CASE WHEN r.STATUS = 'FAIL' THEN
              @H + N'錯誤資訊</b></p>' + @TABLE
            + N'<tr>' + @TH + N'失敗步驟</th>' + @TD
            + ISNULL((SELECT TOP (1) CAST(s.STEP_NO AS nvarchar(10)) + N'. ' + s.STEP_NAME
                      FROM dbo.ETL_RUN_STEP_LOG s WHERE s.RUN_ID = r.RUN_ID AND s.STATUS = 'FAIL'
                      ORDER BY s.STEP_NO DESC), N'（尚未進入步驟）') + N'</td></tr>'
            + N'<tr>' + @TH + N'錯誤代碼 / 位置</th>' + @TD + ISNULL(CAST(r.ERROR_NUMBER AS nvarchar(20)), N'')
            + N' / ' + ISNULL(r.ERROR_PROC, N'') + N' 第 ' + ISNULL(CAST(r.ERROR_LINE AS nvarchar(20)), N'') + N' 行</td></tr>'
            + N'<tr>' + @TH + N'錯誤訊息</th>' + @TD + N'<span style="color:#c82333;">'
            + REPLACE(REPLACE(REPLACE(ISNULL(r.ERROR_MSG, N''), N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;')
            + N'</span></td></tr></table>'
            + N'<p style="font-size:13px;">建議檢查：① 來源日檔 / 月檔是否已產生　② 下方日期參數是否正確　'
            + N'③ 執行步驟停在哪一步　④ 處理後可直接重跑：EXEC ' + DB_NAME() + N'.dbo.usp_ETL_Run @JobCode = '''
            + r.JOB_CODE + N''';</p>'
            ELSE N'' END
    FROM dbo.ETL_RUN_LOG r
    WHERE r.RUN_ID = @RunId;

    /* 二、日期參數 / 來源表 */
    SET @Params =
          @TABLE + N'<tr>' + @TH + N'參數</th>' + @TH + N'值</th>' + @TH + N'來源</th>' + @TH + N'說明</th></tr>'
        + ISNULL((
            SELECT N'<tr>' + @TD + p.PARAM_NAME + N'</td>'
                 + @TD + N'<b>' + ISNULL(p.PARAM_VALUE, N'（空）') + N'</b></td>'
                 + @TD + CASE p.VALUE_SOURCE WHEN 'AUTO' THEN N'自動推算' WHEN 'MANUAL' THEN N'<b style="color:#c82333;">手動指定</b>'
                                             WHEN 'DERIVED' THEN N'執行中取得' ELSE p.VALUE_SOURCE END + N'</td>'
                 + @TD + ISNULL(p.DESCRIPTION, N'') + N'</td></tr>'
            FROM  dbo.ETL_RUN_PARAM p
            WHERE p.RUN_ID = @RunId
            ORDER BY p.SORT_NO, p.PARAM_NAME
            FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), N'')
        + N'</table>';

    /* 四、執行步驟 */
    SET @Steps =
          @TABLE + N'<tr>' + @TH + N'步驟</th>' + @TH + N'名稱</th>' + @TH + N'狀態</th>'
        + @TH + N'筆數</th>' + @TH + N'秒數</th>' + @TH + N'訊息</th></tr>'
        + ISNULL((
            SELECT N'<tr>' + @TD + CAST(s.STEP_NO AS nvarchar(10)) + N'</td>'
                 + @TD + s.STEP_NAME + N'</td>'
                 + @TD + CASE s.STATUS WHEN 'FAIL' THEN N'<b style="color:#c82333;">FAIL</b>' ELSE s.STATUS END + N'</td>'
                 + @TD + ISNULL(FORMAT(s.ROW_CNT, N'N0', N'en-US'), N'') + N'</td>'
                 + @TD + ISNULL(CAST(s.DURATION_SEC AS nvarchar(20)), N'') + N'</td>'
                 + @TD + REPLACE(REPLACE(ISNULL(s.MSG, N''), N'<', N'&lt;'), N'>', N'&gt;') + N'</td></tr>'
            FROM  dbo.ETL_RUN_STEP_LOG s
            WHERE s.RUN_ID = @RunId
            ORDER BY s.STEP_NO
            FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), N'')
        + N'</table>';

    /* 組信 */
    SET @Body =
          N'<html><body style="font-family:''Microsoft JhengHei'',Arial,sans-serif;font-size:14px;color:#333333;">'
        + N'<p>各位好，</p><p>以下為「' + @JobName + N'」執行結果，再請參考。</p>'
        + @H + N'一、執行資訊</b></p>' + @Info
        + @Err
        + @H + N'二、本次日期參數 / 來源表</b></p>' + @Params
        + @H + N'三、檢核結果</b></p>'
        + ISNULL(@Detail, N'<p style="font-size:13px;">（本次未產生檢核結果）</p>')
        + @H + N'四、執行步驟</b></p>' + @Steps
        + N'<p style="margin-top:20px;color:#888888;font-size:12px;">此信由 SQL Server Agent 自動寄送｜Log 查詢：'
        + N'SELECT * FROM ' + DB_NAME() + N'.dbo.ETL_RUN_LOG WHERE RUN_ID = ' + CAST(@RunId AS nvarchar(20)) + N';</p>'
        + N'</body></html>';

    IF @Preview = 1
    BEGIN
        SELECT @Subject AS MAIL_SUBJECT, @Body AS MAIL_BODY;
        RETURN;
    END;

    IF @Profile IS NULL OR NULLIF(LTRIM(RTRIM(@To)), N'') IS NULL OR @Profile LIKE N'<%' OR @To LIKE N'<%'
        THROW 50021, N'ETL_JOB_CONFIG 未設定 MAIL_PROFILE 或 MAIL_TO（還是 <請填…> 預設值），無法寄信', 1;

    EXEC @Rc = msdb.dbo.sp_send_dbmail
         @profile_name    = @Profile,
         @recipients      = @To,
         @copy_recipients = @Cc,
         @subject         = @Subject,
         @body            = @Body,
         @body_format     = 'HTML',
         @mailitem_id     = @MailItemId OUTPUT;

    IF @Rc <> 0
        THROW 50022, N'Database Mail 未接受寄信要求（sp_send_dbmail 回傳非 0）', 1;

    UPDATE dbo.ETL_RUN_LOG
       SET MAIL_SUBJECT = @Subject,
           MAIL_ITEM_ID = @MailItemId,
           MAIL_STATUS  = N'已排入 Database Mail 佇列（送達狀態見 msdb.dbo.sysmail_allitems）'
     WHERE RUN_ID = @RunId;
END;
GO

/* ---------------------------------------------------------------------
   usp_ETL_Run  ★ 唯一入口
   ---------------------------------------------------------------------
   EXEC dbo.usp_ETL_Run @JobCode = 'B360_S360_D';                          -- 照常執行（今天）
   EXEC dbo.usp_ETL_Run @JobCode = 'B360_S360_D', @RunDate = '2026-12-12'; -- 當作 12/12 那天再跑一次
   EXEC dbo.usp_ETL_Run @JobCode = 'B360_S360_D', @SendMail = 0;           -- 只跑不寄信

   流程：建 RUN_ID → 鎖定(避免重複執行) → 清舊 Log → 推算日期參數 → 執行 Job SP
         → 結案(SUCCESS / WARN) → 寄信；任何一步失敗 → 記錯誤 → 寄失敗信 → 讓 Agent 顯示失敗
   每次執行都可以重跑：各 Job SP 都是「先寫暫存/結果表 → 依日期刪除再寫入」
   --------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE dbo.usp_ETL_Run
    @JobCode  varchar(50),
    @RunDate  date   = NULL,      -- 推算日期參數用的「基準今天」，NULL = 今天
    @SendMail bit    = 1,
    @RunId    bigint = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @SpName sysname, @KeepDays int, @Msg nvarchar(2000), @LockRc int,
            @HasLock bit = 0, @Resource nvarchar(255) = N'ETL_' + @JobCode, @PurgeBefore datetime2(0);

    SELECT @SpName = SP_NAME, @KeepDays = KEEP_DAYS
    FROM   dbo.ETL_JOB_CONFIG
    WHERE  JOB_CODE = @JobCode
      AND  IS_ENABLED = 1;

    IF @SpName IS NULL
    BEGIN
        SET @Msg = N'ETL_JOB_CONFIG 找不到 JOB_CODE = ' + ISNULL(@JobCode, N'NULL') + N'，或 IS_ENABLED = 0';
        THROW 50001, @Msg, 1;
    END;

    INSERT INTO dbo.ETL_RUN_LOG (JOB_CODE, RUN_DATE, TRIGGER_TYPE, STATUS)
    VALUES (@JobCode,
            ISNULL(@RunDate, CAST(GETDATE() AS date)),
            CASE WHEN APP_NAME() LIKE N'SQLAgent%' THEN 'AGENT' ELSE 'MANUAL' END,
            'RUNNING');
    SET @RunId = SCOPE_IDENTITY();

    BEGIN TRY
        /* 0. 同一支 Job 不能同時跑兩次（共用工作表會互相覆蓋） */
        EXEC @LockRc = sys.sp_getapplock @Resource = @Resource, @LockMode = 'Exclusive',
                                         @LockOwner = 'Session', @LockTimeout = 0;
        IF @LockRc < 0
            THROW 50002, N'同一支 Job 正在執行中，本次不執行（請等上一次跑完再重跑）', 1;
        SET @HasLock = 1;

        /* 1. 清掉超過保留天數的 Log / 結果 */
        IF @KeepDays > 0
        BEGIN
            SET @PurgeBefore = DATEADD(DAY, -@KeepDays, SYSDATETIME());
            DELETE FROM dbo.ETL_CHECK_RESULT
             WHERE RUN_ID IN (SELECT RUN_ID FROM dbo.ETL_RUN_LOG WHERE JOB_CODE = @JobCode AND START_TIME < @PurgeBefore);
            DELETE FROM dbo.ETL_RUN_STEP_LOG
             WHERE RUN_ID IN (SELECT RUN_ID FROM dbo.ETL_RUN_LOG WHERE JOB_CODE = @JobCode AND START_TIME < @PurgeBefore);
            DELETE FROM dbo.ETL_RUN_PARAM
             WHERE RUN_ID IN (SELECT RUN_ID FROM dbo.ETL_RUN_LOG WHERE JOB_CODE = @JobCode AND START_TIME < @PurgeBefore);
            DELETE FROM dbo.ETL_RUN_LOG
             WHERE JOB_CODE = @JobCode AND START_TIME < @PurgeBefore;
        END;

        /* 2. 推算日期參數（寫入 ETL_RUN_PARAM） */
        EXEC dbo.usp_ETL_StepLog @RunId, 1, N'推算日期參數', 'START';
        EXEC dbo.usp_ETL_ResolveDateParam @RunId;
        SET @Msg = STUFF((SELECT N', ' + PARAM_NAME + N'=' + ISNULL(PARAM_VALUE, N'NULL')
                                 + CASE WHEN VALUE_SOURCE = 'MANUAL' THEN N'(手動)' ELSE N'' END
                          FROM dbo.ETL_RUN_PARAM WHERE RUN_ID = @RunId
                          ORDER BY SORT_NO, PARAM_NAME
                          FOR XML PATH(''), TYPE).value('.', 'nvarchar(max)'), 1, 2, N'');
        EXEC dbo.usp_ETL_StepLog @RunId, 1, NULL, 'END', NULL, @Msg;

        /* 3. 執行 Job 本體（SP 名稱設定在 ETL_JOB_CONFIG.SP_NAME） */
        EXEC @SpName @RunId = @RunId;

        /* 4. 結案 */
        UPDATE dbo.ETL_RUN_LOG
           SET WARN_CNT = (SELECT COUNT(*) FROM dbo.ETL_CHECK_RESULT WHERE RUN_ID = @RunId AND CHECK_STATUS = 'WARN'),
               END_TIME = SYSDATETIME()
         WHERE RUN_ID = @RunId;

        UPDATE dbo.ETL_RUN_LOG
           SET STATUS = CASE WHEN WARN_CNT > 0 THEN 'WARN' ELSE 'SUCCESS' END
         WHERE RUN_ID = @RunId;

        EXEC sys.sp_releaseapplock @Resource = @Resource, @LockOwner = 'Session';
        SET @HasLock = 0;

        /* 5. 寄成功 / 警示信 */
        IF @SendMail = 1
            EXEC dbo.usp_ETL_SendMail @RunId;
    END TRY
    BEGIN CATCH
        DECLARE @ErrNum  int            = ERROR_NUMBER(),
                @ErrLine int            = ERROR_LINE(),
                @ErrProc nvarchar(128)  = ERROR_PROCEDURE(),
                @ErrMsg  nvarchar(4000) = ERROR_MESSAGE();

        IF XACT_STATE() <> 0
            ROLLBACK TRANSACTION;

        UPDATE dbo.ETL_RUN_STEP_LOG
           SET STATUS = 'FAIL', END_TIME = SYSDATETIME(), MSG = LEFT(@ErrMsg, 2000)
         WHERE RUN_ID = @RunId
           AND STATUS = 'RUNNING';

        UPDATE dbo.ETL_RUN_LOG
           SET STATUS       = 'FAIL',
               END_TIME     = SYSDATETIME(),
               WARN_CNT     = (SELECT COUNT(*) FROM dbo.ETL_CHECK_RESULT WHERE RUN_ID = @RunId AND CHECK_STATUS = 'WARN'),
               ERROR_NUMBER = @ErrNum,
               ERROR_LINE   = @ErrLine,
               ERROR_PROC   = @ErrProc,
               ERROR_MSG    = @ErrMsg
         WHERE RUN_ID = @RunId;

        IF @HasLock = 1
        BEGIN TRY
            EXEC sys.sp_releaseapplock @Resource = @Resource, @LockOwner = 'Session';
        END TRY
        BEGIN CATCH
        END CATCH;

        /* 寄失敗信；寄信本身失敗也不能蓋掉原本的錯誤 */
        IF @SendMail = 1
        BEGIN TRY
            EXEC dbo.usp_ETL_SendMail @RunId;
        END TRY
        BEGIN CATCH
            UPDATE dbo.ETL_RUN_LOG
               SET MAIL_STATUS = LEFT(N'失敗通知信寄送失敗：' + ERROR_MESSAGE(), 200)
             WHERE RUN_ID = @RunId;
        END CATCH;

        -- 注意：訊息不要用 [ 開頭，ODBC / sqlcmd 會把開頭的 [..] 當成廠商前綴吃掉
        SET @Msg = N'RUN_ID=' + CAST(@RunId AS nvarchar(20)) + N'：' + LEFT(@ErrMsg, 1900);
        THROW 50000, @Msg, 1;   -- 讓 SQL Agent 這一步顯示失敗（Job 歷程看得到 RUN_ID 與原因）
    END CATCH;
END;
GO
