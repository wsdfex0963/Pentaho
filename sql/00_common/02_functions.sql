/* =====================================================================
   02_functions.sql  共用函數
   ---------------------------------------------------------------------
   fn_ETL_Param       讀「這次執行」的參數值
   fn_ETL_PickBizDay  找營業日（且 S360_D_ / B360_D_ 日檔都已產生）
   fn_ETL_ResultHtml  把 ETL_RUN_DETAIL 某一個檢核群組畫成 HTML 表格（信件用）
   ===================================================================== */
USE [H360_WORK];
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* ---------------------------------------------------------------------
   fn_ETL_Param
   用法：SET @CUR_DATE = dbo.fn_ETL_Param(@RunId, 'CUR_DATE');
   --------------------------------------------------------------------- */
CREATE OR ALTER FUNCTION dbo.fn_ETL_Param
(
    @RunId     bigint,
    @ParamName varchar(50)
)
RETURNS nvarchar(200)
AS
BEGIN
    RETURN
    (
        SELECT TOP (1) ITEM_VALUE
        FROM   dbo.ETL_RUN_DETAIL
        WHERE  RUN_ID    = @RunId
          AND  ITEM_TYPE = 'PARAM'
          AND  ITEM_NAME = @ParamName
    );
END;
GO

/* ---------------------------------------------------------------------
   fn_ETL_PickBizDay  （原本 3 支 SQL 各寫一份的「找營業日」邏輯，集中成一份）
   條件：S360_CALENDER 為營業日（DATE_H 空白）、且 S360_D_ / B360_D_ 兩張日檔都存在
   @Mode = 'NEAR'：以 @BaseDate 為準，優先往後找（最早的一天），找不到再往前找（最近的一天）
   @Mode = 'BACK'：只往前找，取 <= @BaseDate 最近的一天
   @MaxDate      ：不會選到比這天還晚的日期（避免補跑時選到「未來」的日檔）
   --------------------------------------------------------------------- */
CREATE OR ALTER FUNCTION dbo.fn_ETL_PickBizDay
(
    @BaseDate char(8),
    @MaxDate  char(8),
    @Mode     varchar(10)
)
RETURNS TABLE
AS
RETURN
(
    SELECT TOP (1) c.DATE_YMD
    FROM   S360.dbo.S360_CALENDER c
    WHERE  ISNULL(c.DATE_H, '') = ''                       -- 空白 = 營業日（H、S = 假日）
      AND  c.DATE_YMD <= @MaxDate
      AND  (@Mode = 'NEAR' OR c.DATE_YMD <= @BaseDate)
      AND  OBJECT_ID('S360.dbo.S360_D_' + c.DATE_YMD, 'U') IS NOT NULL
      AND  OBJECT_ID('B360_archive.dbo.B360_D_' + c.DATE_YMD, 'U') IS NOT NULL
    ORDER BY
           CASE WHEN @Mode = 'NEAR' AND c.DATE_YMD >= @BaseDate THEN 0 ELSE 1 END,
           CASE WHEN @Mode = 'NEAR' AND c.DATE_YMD >= @BaseDate THEN c.DATE_YMD END ASC,
           c.DATE_YMD DESC
);
GO

/* ---------------------------------------------------------------------
   fn_ETL_ResultHtml
   @DimHeaders：維度欄名，用 | 分隔，第 1 欄 = ITEM_NAME，之後依序 DIM2 ~ DIM5
   產出欄位：維度欄 + 本期 + 前期 + 差額 + 變動% + 檢核狀態
   WARN 列會用黃底標示
   --------------------------------------------------------------------- */
CREATE OR ALTER FUNCTION dbo.fn_ETL_ResultHtml
(
    @RunId      bigint,
    @CheckGroup varchar(50),
    @Title      nvarchar(200),
    @DimHeaders nvarchar(400),
    @CurLabel   nvarchar(30),
    @PreLabel   nvarchar(30)
)
RETURNS nvarchar(max)
AS
BEGIN
    DECLARE @DimCnt int = LEN(@DimHeaders) - LEN(REPLACE(@DimHeaders, N'|', N'')) + 1;
    DECLARE @TH  nvarchar(200) = N'<th style="border:1px solid #d9d9d9;padding:4px 8px;background:#f2f2f2;white-space:nowrap;">';
    DECLARE @TD  nvarchar(200) = N'<td style="border:1px solid #d9d9d9;padding:4px 8px;">';
    DECLARE @TDR nvarchar(200) = N'<td style="border:1px solid #d9d9d9;padding:4px 8px;text-align:right;">';
    DECLARE @Rows nvarchar(max);

    SET @Rows =
    (
        SELECT
              CASE r.STATUS WHEN 'WARN' THEN N'<tr style="background:#fff2cc;">' ELSE N'<tr>' END
            + @TD + ISNULL(r.ITEM_NAME, N'') + N'</td>'
            + CASE WHEN @DimCnt >= 2 THEN @TD + ISNULL(r.DIM2, N'') + N'</td>' ELSE N'' END
            + CASE WHEN @DimCnt >= 3 THEN @TD + ISNULL(r.DIM3, N'') + N'</td>' ELSE N'' END
            + CASE WHEN @DimCnt >= 4 THEN @TD + ISNULL(r.DIM4, N'') + N'</td>' ELSE N'' END
            + CASE WHEN @DimCnt >= 5 THEN @TD + ISNULL(r.DIM5, N'') + N'</td>' ELSE N'' END
            + @TDR + ISNULL(FORMAT(r.CUR_VALUE,  N'N0', N'en-US'), N'') + N'</td>'
            + @TDR + ISNULL(FORMAT(r.PRE_VALUE,  N'N0', N'en-US'), N'') + N'</td>'
            + @TDR + ISNULL(FORMAT(r.DIFF_VALUE, N'N0', N'en-US'), N'') + N'</td>'
            + @TDR + CASE WHEN r.PRE_VALUE = 0 AND r.CUR_VALUE > 0 THEN N'新增'
                          WHEN r.DIFF_PCT IS NULL THEN N''
                          ELSE CASE WHEN r.DIFF_PCT > 0 THEN N'+' ELSE N'' END
                               + FORMAT(r.DIFF_PCT, N'0.##', N'en-US') + N'%' END + N'</td>'
            + @TD + r.STATUS + ISNULL(N'：' + r.MSG, N'') + N'</td>'
            + N'</tr>'
        FROM  dbo.ETL_RUN_DETAIL r
        WHERE r.RUN_ID     = @RunId
          AND r.ITEM_TYPE  = 'CHECK'
          AND r.ITEM_GROUP = @CheckGroup
        ORDER BY r.SORT_NO
        FOR XML PATH(''), TYPE
    ).value('.', 'nvarchar(max)');

    RETURN
          N'<p style="margin:18px 0 6px 0;"><b>' + @Title + N'</b></p>'
        + N'<table style="border-collapse:collapse;font-family:''Microsoft JhengHei'',Arial,sans-serif;font-size:13px;">'
        + N'<tr>' + @TH + REPLACE(@DimHeaders, N'|', N'</th>' + @TH) + N'</th>'
        + @TH + @CurLabel + N'</th>' + @TH + @PreLabel + N'</th>'
        + @TH + N'差額</th>' + @TH + N'變動%</th>' + @TH + N'檢核</th></tr>'
        + ISNULL(@Rows, N'<tr>' + @TD + N'（無資料）</td></tr>')
        + N'</table>';
END;
GO
