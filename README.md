# H360 ETL：從 Pentaho 搬到 SQL Server（Stored Procedure + SQL Agent）

## 摘要

3 支 Pentaho 排程（B360_S360 日檔檢核、H360 客群統計檢核、H360 月檔檢核）改成 **1 支共用執行器 `usp_ETL_Run` + 每支 Job 1 支 SP**，由 SQL Agent 排程。
共用表只有 **4 張：設定 2 張、Log 2 張**。日期規則集中在 `ETL_DATE_PARAM`，補跑只要填手動值（有效日到期自動失效）。
每次執行的日期參數、步驟、檢核結果都寫進 `ETL_RUN_DETAIL`，用 `RUN_ID` 一個查詢就看得到全部。
計算結果先寫暫存表，檢核過了才在一個交易內更新正式表，失敗不會留下半套資料。

---

## 1. 架構

```mermaid
flowchart TB
    AG[SQL Agent 排程] --> RUN
    CFG[(設定表<br/>ETL_JOB_CONFIG<br/>ETL_DATE_PARAM)] -. 讀 .-> RUN
    subgraph RUN[usp_ETL_Run 共用執行器]
        direction LR
        S1[① 推算日期參數] --> S2[② 執行 Job SP<br/>暫存表 → 檢核 → 正式表] --> S3[③ 寄信<br/>成功 / 警示 / 失敗]
    end
    RUN --> TGT[(正式表<br/>H360_SUMMARY / DM)]
    RUN -. 每一步都記錄 .-> LOG[(Log 表<br/>ETL_RUN_LOG<br/>ETL_RUN_DETAIL)]
```

| 分類 | 表 | 一筆代表 | 放什麼 |
|---|---|---|---|
| 設定 | `ETL_JOB_CONFIG` | 一支 Job | 對應 SP、收件人、成功/失敗是否寄信、變動% 門檻、Log 保留天數、啟用 |
| 設定 | `ETL_DATE_PARAM` | 一個日期參數 | 規則代碼、固定值、手動值與有效日 |
| Log | `ETL_RUN_LOG` | 一次執行 | 狀態、耗時、重點摘要、錯誤（訊息/行號/SP）、信件主旨與 HTML、寄信狀態 |
| Log | `ETL_RUN_DETAIL` | 一次執行的一筆明細 | `ITEM_TYPE` 分三種：`PARAM` 當次日期參數、`STEP` 執行步驟、`CHECK` 檢核結果 |

`usp_ETL_Run` 每次做的事（每支 Job 都一樣）：

```
建 RUN_ID → 上鎖(同一支 Job 不會同時跑兩次) → 清超過 KEEP_DAYS 的舊 Log
→ ① 推算日期參數 → ② 執行 Job SP → 判斷 SUCCESS / WARN → 解鎖 → ③ 寄信
   └ 任何一步出錯 → 交易回滾 → 記錯誤(第幾步、錯誤訊息) → 寄 Error 信 → 讓 Agent 顯示失敗
```

### 為什麼這樣設計

| 想解決的事 | 做法 |
|---|---|
| 日期邏輯散在每支 SQL、補跑要改程式 | 規則代碼集中在 `ETL_DATE_PARAM`；補跑填 `MANUAL_VALUE` + `MANUAL_VALID_UNTIL` |
| 重跑會重複寫入／跑一半失敗留下半套 | 先寫暫存表 → 檢核 → 一個交易內「依日期刪除再寫入」正式表 |
| 只能從信件看結果，事後追不到 | 參數、步驟、檢核明細寫 `ETL_RUN_DETAIL`，摘要與信件 HTML 寫 `ETL_RUN_LOG`，用 `RUN_ID` 串起來 |
| 每支 Job 都要自己寫寄信、錯誤處理 | 執行器共用，新增 Job 只要寫「計算 + 寫檢核結果」的 SP |
| Pentaho 排程另外維護 | 改 SQL Agent，和 DB 放一起 |

### 表為什麼這樣合併

- **參數、步驟、檢核結果合成一張 `ETL_RUN_DETAIL`**：三者都是「一次執行的明細」，用 `ITEM_TYPE` 區分。查一次執行只要 `SELECT * FROM ETL_RUN_DETAIL WHERE RUN_ID = n`。
- **H360 暫存表用 `#STG`（SP 內的暫存資料表），不建實體表**：只有這支 Job 用到，檢核不過的原因都是「算不出資料」，留實體表也沒東西可查。每次算出來的完整數字仍留在 `ETL_RUN_LOG.MAIL_BODY_HTML`。
- **兩張設定表不合併**：粒度不同（一支 Job 一筆 vs 一個參數一筆）。硬合併的話，收件人等設定會在每個參數列重複，改一次要改好幾筆，容易改漏。

---

## 2. 資料血緣

### 2.1 B360_S360 日檔檢核（每週六 08:30）

```mermaid
flowchart LR
    CAL[S360.dbo.S360_CALENDER] --> P1[CUR_DATE / PRE_DATE<br/>上週五、4 週前週五附近的營業日]
    S[S360.dbo.S360_D_本期 / 前期] --> K1[S360 關鍵指標分組計數]
    B[B360_archive.dbo.B360_D_本期 / 前期] --> K2[B360 關鍵指標分組計數]
    P1 --> K1 & K2
    K1 --> CR[(ETL_RUN_DETAIL<br/>檢核結果<br/>S360_KPI / B360_KPI / DAILY_CNT)]
    K2 --> CR
    CR --> MAIL[通知信]
```

- 只讀來源、不寫任何正式表。
- 日檔總筆數 `DAILY_CNT` = 各分組加總（等於原本的 `COUNT(*)`），不用再掃一次大表。

### 2.2 H360 客群統計檢核（每週三 08:00）

```mermaid
flowchart LR
    SD[S360_D_日檔] --> OS[ODS_S]
    BD[B360_D_日檔] --> OB[ODS_B]
    BM[B360_archive.B360_M_最新月檔<br/>停滯戶記號] --> OB
    OB & OS --> DW[DW] --> DM[(DM<br/>最新日 + 上月底日)]
    DSM[HDS.H360_DSM_最新<br/>同意名單] --> DAY[日統計]
    DM --> DAY
    A16[A16_DW_BASE_EX_ACU / A15 / ASV01] --> MON[月統計]
    DSMM[HDS.H360_DSM_各月] --> MON
    DAY & MON --> STG["#STG 暫存表"]
    STG -->|檢核 OK，一個交易| HS[(H360_SUMMARY)]
    STG --> CR[(ETL_RUN_DETAIL<br/>檢核結果<br/>KPI_DAY_VS_MONTHEND<br/>KPI_CONSISTENCY)]
```

- `DM` 每次只刪除再寫入「當次的兩個日期」，其他日期的歷史保留。
- `KPI_CONSISTENCY`：每一期檢查「總人數 = 純銀行 + 純證券 + 銀證共同戶」，不相等標 WARN。

### 2.3 H360 月檔檢核（每月第四個週五 08:00）

```mermaid
flowchart LR
    B[B360_M_上月] --> C[筆數]
    V[B360.dbo.v_B360S3VIP] --> C
    S[S360_M_上月] --> C
    L[L360_archive.MTB01_His<br/>資料日期 = 上月] --> C
    T[T360_archive.SITC360_上月] --> C
    C --> CR[(ETL_RUN_DETAIL<br/>檢核結果<br/>MONTH_CNT)]
    H[(ETL_RUN_DETAIL 歷史<br/>上個月的結果)] -->|前期值| CR
```

- 上月筆數直接拿 Log 歷史，不用重掃上個月的大表；第一次跑沒有歷史，前期顯示空白。

---

## 3. 檔案與物件

```
sql/
├─ 00_common/
│  ├─ 01_tables.sql          設定表 2 張、Log 表 2 張、vw_ETL_LAST_RUN
│  ├─ 02_functions.sql       fn_ETL_Param / fn_ETL_PickBizDay / fn_ETL_ResultHtml
│  ├─ 03_procs.sql           usp_ETL_Run / ResolveDateParam / EvalCheck / SendMail / StepLog
│  └─ 04_seed_config.sql     3 支 Job 的設定與日期參數（★ 先改收件人、Mail 設定檔）
├─ 10_B360_S360_D/           usp_JOB_B360_S360_D
├─ 20_H360_CUSTGROUP_KPI/    usp_JOB_H360_CUSTGROUP_KPI、usp_H360_KPI_BuildDM
├─ 30_H360_MONTH_CHECK/      usp_JOB_H360_MONTH_CHECK
├─ 90_agent/create_agent_jobs.sql   建 SQL Agent Job（預設停用）
└─ 99_ops/
   ├─ ops_rerun_and_query.sql   重跑、補跑、手動指定日期、查 Log、重寄信
   └─ parallel_compare.sql      新舊並行比對
```

### `ETL_RUN_DETAIL` 欄位怎麼看

| ITEM_TYPE | ITEM_NAME | 值放在哪 | STATUS |
|---|---|---|---|
| `PARAM` 日期參數 | 參數名 | `ITEM_VALUE`；`MSG` = 規則代碼｜說明 | `AUTO` 自動推算 / `MANUAL` 手動指定 / `DERIVED` 執行中找到的來源表 |
| `STEP` 執行步驟 | 步驟名 | `CUR_VALUE` = 處理筆數；`START_TIME`、`END_TIME`、`DURATION_SEC` | `RUNNING` / `OK` / `FAIL` |
| `CHECK` 檢核結果 | 第 1 個維度（`DIM2`～`DIM5` 放其他維度） | `CUR_VALUE` 本期、`PRE_VALUE` 前期；`DIFF_VALUE`、`DIFF_PCT` 自動算 | `INFO` / `WARN` |

`ITEM_GROUP`：`CHECK` 放檢核群組（例如 `S360_KPI`、`MONTH_CNT`），`PARAM`、`STEP` 固定和 `ITEM_TYPE` 相同。

### 日期規則代碼

| 規則 | 意思 |
|---|---|
| `LAST_FRI` / `LAST_FRI_4W` | 上一個週五（不含今天）／再往前 28 天 |
| `BIZDAY_NEAR_LAST_FRI` / `_4W` | 從上述基準日找營業日，且 `S360_D_`、`B360_D_` 都存在；先往後找，找不到再往前 |
| `BIZDAY_LATEST` | 昨天（含）以前最近一個營業日（兩張日檔都存在） |
| `BIZDAY_PREV_MONTH_END` | 上月底（含）以前最近一個營業日（兩張日檔都存在） |
| `PREV_MONTH` | 上個月 YYYYMM |
| `FIXED` | 固定值（`RULE_ARG`） |
| `LATEST_B360_M_TABLE` / `LATEST_DSM_TABLE` | 最新的 `B360_M_` 月檔／`H360_DSM_` 表名 |

要新增規則：在 `usp_ETL_ResolveDateParam` 加一個 `ELSE IF`，再到 `ETL_DATE_PARAM` 加一筆設定。

---

## 4. 部署步驟

**前置條件**

1. SQL Server 2016 SP1 以上（用到 `CREATE OR ALTER`、`DROP ... IF EXISTS`）。
2. Database Mail 已設定好，記下設定檔名稱。
3. SQL Agent 服務帳號（或 Job Owner）要有權限：
   - 讀：`S360`、`B360`、`B360_archive`、`HDS`、`L360_archive`、`T360_archive`
   - 讀寫：`H360_WORK`
   - 寄信：`msdb` 的 `DatabaseMailUserRole`（Owner 是 sysadmin 就不用另外給）

**依序執行**（都可重複執行，不會清掉既有資料）

| 順序 | 檔案 | 備註 |
|---|---|---|
| 1 | `00_common/01_tables.sql` | 表已存在就跳過 |
| 2 | `00_common/02_functions.sql` | |
| 3 | `00_common/03_procs.sql` | |
| 4 | `00_common/04_seed_config.sql` | ★ 先改最上面的 `@MailProfile`、`@MailTo`、`@MailCc` |
| 5 | `10_*`、`20_*`、`30_*` 三支 SP | |
| 6 | 手動測試 | `EXEC dbo.usp_ETL_Run @JobCode = 'B360_S360_D';`（另外兩支同理） |
| 7 | `90_agent/create_agent_jobs.sql` | 預設建立為**停用** |
| 8 | 新舊並行一輪 | `99_ops/parallel_compare.sql` |
| 9 | 停用 Pentaho 排程 → `@EnableJobs = 1` 重跑第 7 步 | 正式切換 |

> 所有物件建在 `H360_WORK`；要換 DB，改每個檔案開頭的 `USE` 即可。

---

## 5. 日常維運（常用指令，完整版見 `99_ops/ops_rerun_and_query.sql`）

```sql
-- 每支 Job 最近一次結果
SELECT * FROM H360_WORK.dbo.vw_ETL_LAST_RUN;

-- 照今天重跑（會寄信）
EXEC H360_WORK.dbo.usp_ETL_Run @JobCode = 'B360_S360_D';

-- 假裝是某一天跑（補跑歷史）
EXEC H360_WORK.dbo.usp_ETL_Run @JobCode = 'H360_MONTH_CHECK', @RunDate = '2026-11-20';

-- 只跑不寄信
EXEC H360_WORK.dbo.usp_ETL_Run @JobCode = 'H360_CUSTGROUP_KPI', @SendMail = 0;

-- 手動指定日期（只在今天有效，明天自動回到規則推算）
UPDATE H360_WORK.dbo.ETL_DATE_PARAM
SET    MANUAL_VALUE = '20261210', MANUAL_VALID_UNTIL = CAST(GETDATE() AS date)
WHERE  JOB_CODE = 'B360_S360_D' AND PARAM_NAME = 'CUR_DATE';

-- 某一次執行的全部明細（參數 / 步驟 / 檢核）
SELECT * FROM H360_WORK.dbo.ETL_RUN_DETAIL WHERE RUN_ID = 123;

-- 預覽 / 重寄某次的信
EXEC H360_WORK.dbo.usp_ETL_SendMail @RunId = 123, @Preview = 1;
EXEC H360_WORK.dbo.usp_ETL_SendMail @RunId = 123;
```

**失敗時怎麼看**：信件主旨 `[Error]` → 內文有 RUN_ID、失敗步驟、錯誤訊息；或查 `ETL_RUN_LOG.ERROR_MSG`、`ETL_RUN_DETAIL` 中 `ITEM_TYPE = 'STEP' AND STATUS = 'FAIL'` 的那一步。Agent 的 Job 歷程也會顯示 `RUN_ID=n：錯誤原因`。

常見錯誤訊息都寫成白話，例如：

- `日期參數推算不出來：DATA_DATE（BIZDAY_LATEST）…` → 營業日檔未更新或日檔尚未產生
- `來源日檔不存在：S360.dbo.S360_D_20261212…` → 手動指定的日期沒有日檔
- `月檔不存在：B360.dbo.B360_M_202607*…` → 月檔還沒產生，晚點重跑即可

---

## 6. 和 Pentaho 版本的差異（刻意調整）

業務邏輯（客群判斷、HS_SV、同意數…）照原 SQL，下面是結構面的調整：

| 項目 | 原本 | 現在 | 原因 |
|---|---|---|---|
| 「UPDATE 抽出寫進暫存表」 | 原 SQL 沒有 UPDATE，是直接 DELETE/INSERT 或 TRUNCATE 正式表 | 計算結果先寫暫存表 `#STG`，檢核過了才在一個交易內更新 `H360_SUMMARY`、`DM`；檢核數字另存 `ETL_RUN_DETAIL` | 失敗不留半套資料；每次的數字可追溯 |
| B360 關鍵指標日期 | 自己推一次日期，只看 `B360_D_` 是否存在 | 和 S360 共用 `CUR_DATE`／`PRE_DATE`，要求 `S360_D_`、`B360_D_` 都存在 | 兩邊比同一天才有意義；日期規則只寫一次 |
| S360「與上月差異」 | 前期 ÷ 本期 的比值 | 差額 = 本期 − 前期，另加 變動% | 和 B360 口徑一致、好讀 |
| 分組比對 | 只列本期有的組合 | 本期、前期任一邊有就列（本期消失會顯示 0 並標 WARN） | 本期整組不見才是最需要被看到的問題 |
| H360 日統計 i～l 指標 | 沒資料時為 NULL | 0 | 加總與比對不會因 NULL 失真 |
| `DM.YYYYMMDD` | 取來源資料欄位 | 取當次參數 `DATA_DATE`／`BASE_DATE` | 刪除與寫入用同一個日期，重跑不會殘留 |
| 月檔檢核信 | 一列橫式；T360 只顯示有無資料；沒有上月比較 | 直式表格 + T360 筆數 + 上月筆數（來自歷史 Log）+ 變動% | 看得出量的變化 |
| 找不到來源 | 表名變 NULL → 動態 SQL 不執行、沒有錯誤，信件只剩空表格 | 直接失敗並寄 `[Error]` 信，寫明缺哪張表 | 不會誤以為成功 |

---

## 7. 待確認 / 建議

- **`WARN_DIFF_PCT`**：預設 NULL（只判斷「本期 0、前期有」）。建議並行一輪看實際波動後再設門檻，例如 20。
- **`DM` 會隨歷史成長**：每次只保留最新日與上月底日的列，但不同週的日期會累積；需要時可加定期清除。
- **並行期間**：Pentaho 和新流程都會寫 `H360_SUMMARY`／`DM`，請照 `parallel_compare.sql` 的順序做，比完再停 Pentaho。
- **Log 保留**：`ETL_JOB_CONFIG.KEEP_DAYS`（預設 400 天），每次執行時自動清除。
- **下一批**：資料品質報表（SP_DQ 系列）可以用同一套執行器接上，只要新增一支 Job SP + 設定兩張表。
