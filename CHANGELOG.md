# 變更紀錄（Changelog）

## v1.2.4（Build 12）— 2026-12-24

### 緊急修復 v1.2.3 兩個回歸錯誤（長句中斷與 Electron 誤報未收到文字）
- **修復講稍長時跳出「沒有聽到完整語音，請再試一次。」**：`v1.2.3` 新增的 `AsyncTimeout.run` 誤將 `onCancel` 接向 `onTimeout`，導致使用者講話超過約 0.5 秒（預覽解碼進行中）並按 `Enter`／雙擊 `⌘` 結束時，取消預覽任務反而提前終止了活著的 `ChengjingNanoWorker`，使隨後的最終辨識立即拋出 `processCrashed`。現將 `onCancel` 與 `onTimeout` 完全分離：取消預覽不再誤殺暖機中的推論程序（僅於真正逾時或取消最終辨識時中止）；另外若真實發生預覽逾時或暫時崩潰，最終辨識前會自動重建一次推論程序並以已錄音訊重試，避免整段語音白說。
- **修復 Antigravity／Electron 空白輸入框誤報「原輸入框沒有收到文字。」**：`v1.2.3` 的貼上後驗證對 `AXValue` 為空字串、等於提示佔位文字（`AXPlaceholderValue`）、`AXNumberOfCharacters` 為 `0` 或 `AXStringForRange` 回傳空字串的 Electron／Chromium `AXTextArea` 過於嚴格，即使文字已貼上仍誤判失敗並擋下 `Enter`。現調整為：
  1. 優先檢查所有正向證據（`AXValue` 變化／包含文字、字數變動、範圍文字相符或游標往前位移）。
  2. 針對非單行的空白／僅顯示佔位文字輸入框（或完全不可讀回的控制項），焦點未變時視為相容通過，不再誤擋。
  3. 完整保留防誤送保護：當存在非空非佔位草稿、字數 `> 0`、游標位置 `> 0` 或為原生單行欄位（`AXTextField`／`AXSearchField`／`AXComboBox`）且所有讀數都完全沒動時，依然拒按 `Enter` 並保留文字。
  4. 新增不含任何使用者文字的貼上驗證診斷事件（僅記錄布林值、字元長度、游標數字與判定結果），方便未來排查跨 App 相容性。
- 新增 3 項回歸測試（`testV124_CancelInFlightPreviewDoesNotKillWorkerAndLongFinalSucceeds`、`testV124_CoordinatorRecoversOnceIfFinalHitsProcessCrashed`、`testV124_EmptyAndPlaceholderElectronTextAreaCompatibilityAndDiagnostics`），全部 77 / 77 測試通過。

## v1.2.3（Build 11）— 2026-12-23

### 深度穩定性修復（P0 / P1 / P2）與待機 0% CPU 最佳化
- **P0-1 防範輔助程序崩潰觸發 `SIGPIPE`（`-13`）閃退**：`NanoWorkerClient` 寫入端與喚醒管線啟用 `F_SETNOSIGPIPE` 與 `O_NONBLOCK`，捕捉 `EPIPE` 等管線異常並乾淨回報 `processCrashed` 釋放資源，主程式在模型載入、預覽、最終辨識與大型音訊傳輸中途崩潰時均不閃退。
- **P0-2 真正可中斷的硬逾時機制**：新增 `AsyncTimeout` 與 per-session `wakePipe` + `poll()`，涵蓋握手、預覽（8s／12s）、最終辨識（120s）、模型準備（150s）、Apple Speech 結束逾時（9s）、AI 潤飾與文字輸入逾時；逾時立即中止阻塞讀寫與無回應程序（保留 `v1.2.2` `sessionGeneration` 防誤殺與 `/dev/null` `stderr` 重導）。
- **P0-3 貼上失敗絕不按下 Enter**：在 `Return` 送出前加入分級確認機制——原生可讀欄位與超過 16 KB 文件（`kAXNumberOfCharactersAttribute`）嚴格驗證內容或長度變化，具備即時游標欄位確認游標位移，完全無法回讀內容的 Electron／網頁編輯器維持相容不誤擋；確認貼上失敗時回報「原輸入框沒有收到文字」且不重複貼上、不送出 `Enter`、保留辨識文字。
- **P0-4 `Esc` 取消後嚴禁任何寫入／貼上／送出**：於每次非同步焦點驗證與等待結束後，以及寫入剪貼簿、AX 直接寫入、`⌘V`、`Return` 前皆同步檢查回合取消令牌與 `Task.isCancelled`。
- **P1-5 保護使用者新複製內容**：剪貼簿快照完成後若 `changeCount` 變動，絕不退回 `writePlainTextWithoutSnapshot()` 覆蓋新複製內容；改嘗試零剪貼簿 AX 寫入，不支援時停止並提示保留文字。
- **P1-6 快速連續聽寫繼承原始剪貼簿**：`TextInjector` 改採單一 `ActiveClipboardSession` 繼承鏈，600 ms 還原前再次聽寫會繼承最初的「原始資料」，不再把第一段口述當成備份；使用者中途主動複製仍永遠優先。
- **P1-7 180 ms 剪貼簿讀取硬逾時與單讀取上限**：改用 `AsyncTimeout` 準時返回，並以 `isReadInFlight` 防止背景阻塞讀取無限堆積。
- **P1-8 偵測延遲提供與 Sender-Only 剪貼簿格式**：透過 Carbon `PasteboardGetItemFlavorFlags`（純中繼資料、零讀取）略過 `kPasteboardFlavorPromised` 與 `kPasteboardFlavorSenderOnly`，保留格式白名單並以 `autoreleasepool` 包覆讀取。
- **P1-9 AX 直接輸入前補齊完整確認**：執行 `kAXSelectedTextAttribute` 前重新確認取消狀態、焦點（App／視窗／欄位／游標）與實體修飾鍵。
- **P2-10 模型 SHA-256 驗證固定 ~1 MiB 緩衝**：`ModelStore.verifyFile` 改以 POSIX `O_NOFOLLOW` + 單一重用 1 MiB 緩衝區串流計算 SHA-256，並移至背景 utility 佇列；64 MiB 實測記憶體增量由 `+64.2 MiB` 降至 `+0.81 MiB`。
- **P2-11 Apple Speech 有界音訊緩衝與同步順序推送**：移除 `.unbounded` 與每片段建立 `Task`，改用有界 `AsyncStream`（上限 256 塊）與明確溢位錯誤（`AppleSpeechError.bufferOverflow`），避免靜默回傳截斷結果。
- **P2-12 確實釋放錄音 PCM 緩衝**：於最終辨識取得快照後立即及所有中止／錯誤／休眠／結束路徑呼叫 `audioCapture.clearRecordedSamples()`。
- **待機 0% CPU 最佳化**：浮窗 `.idle` 隱藏時卸載 `DottedSpinnerView` 停止無限旋轉動畫；權限輪詢比較語意欄位（排除 `checkedAt`）、`LoginItemManager` 與 `MenuBarController` 狀態未變時不重複發布或重建 `NSImage`。另補齊 `EphemeralOpenRouterTransport.deinit` 釋放 `URLSession`。

## v1.2.2（Build 10）— 2026-12-22

### 修復喚醒失敗競態條件與背景高 CPU 占用
- **修復推論輔助程式啟動自殺競態（`NanoWorkerClient`）**：`startRound()` 觸發 `invalidateCurrentRoundResources()` 時改採世代計數（`invalidateActiveSession()`），防止舊的 `terminateSession()` 背景任務在 Swift actor re-entrancy 期間誤殺剛啟動、正在進行握手的新回合 `ChengjingNanoWorker`，造成雙擊 `⌘` 已定位到輸入框卻立即失敗退回。
- **修復 `stderr` 管線 EOF 空轉造成的 400%+ CPU 與執行緒洩漏**：舊版 `errPipe.fileHandleForReading.readabilityHandler` 未於 EOF 清除且未關閉管線，每完成一次聽寫便會永久殘留一條空轉 `NSFileHandle.fd_monitoring` 執行緒占用滿載 CPU。現改為直接重導至獨立 `/dev/null` 控制代碼（並於 `proc.run()` 後釋放父程序句柄，後備管線亦確保 EOF 清除與關閉）。
- **修復 `onWaitingForFocus` 延遲回呼競態（`DictationCoordinator`）**：新增單回合 `captureInFlight` 旗標，避免已快速取得輸入框後，遲到的主執行緒回呼仍將狀態改回「正在確認輸入框」而讓載入期間的按鍵／點擊誤取消回合。
- **重置事件監聽逾時累計（`EventTapManager`）**：正常鍵鼠事件通過時重置 `consecutiveDisableCount`，避免跨數小時的零星 `tapDisabledByTimeout` 累計滿 4 次後誤觸發權限變更中斷。

## v1.2.1（Build 9）— 2026-12-22

### 強化 Chromium／Electron 與跨 App 游標焦點確認
- **快路徑零額外延遲**：正常可立即取得輸入框時，第 0 次探測直接開始聽寫，不增加等待時間、也不主動改動目標 App 輔助使用屬性。
- **通用輔助使用樹喚醒與重讀確認**：當目標 App 僅回報 `AXFocusedWindow` 卻暫時無法讀取 `AXFocusedUIElement`（例如 `-25212` / `-25204`）時，依目標 App 支援程度通用嘗試 `AXManualAccessibility` 與 `AXEnhancedUserInterface`，並於寫入後**一律重新讀取確認實際狀態**（即使 setter 回傳 `-25208` 仍能正確辨識已生效），不針對特定 App 寫死例外。
- **非阻塞漸進式重試（最多約 6 秒）與即時中斷**：重試期間於背景探測佇列執行，浮窗顯示「**正在確認輸入框**」，可隨時按 `Esc` 取消；若等待期間使用者點擊其他位置、按鍵、切換視窗或切換 App，立即停止定位並靜默回到閒置。絕不因視窗存在就直接貼上或猜測位置，且嚴格拒絕密碼與受保護欄位。
- **全流程五段焦點檢查點恢復**：初始定位、辨識完成、AI 潤飾完成、貼上前與送出前皆支援暫時讀不到焦點時的漸進重試與恢復；若持續無法確認或焦點變更，一律停止並保留文字避免誤送。
- **隱私安全焦點診斷日誌**：將純結構化狀態碼與時序記錄至 `~/Library/Logs/ChengjingVoice/focus-diagnostics.log`（含 512 KB 自動輪替）與 OSLog，嚴格不記錄任何使用者文字、輸入框內容或剪貼簿資料。
- 完整保留 v1.2.0 整段原子貼上、大型剪貼簿零讀取保護、長文辨識、`Enter` 送出與雙擊 `⌘` 只輸入功能。

## v1.2.0（Build 8）— 2026-12-19

### 全面改採原子一次輸入，徹底移除脆弱的分段打字
- **白名單安全剪貼簿快照＋一次 `⌘V`**：放寬快照白名單至所有確定輕量的格式（純文字、`public.html`、`public.rtf`、網址、Chromium 文字標籤、Finder 檔案路徑 `public.file-url`），上限 24 MB／180 ms 逾時，**一次 `⌘V` 瞬間貼完上千字**並於 **600 ms** 後完整還原（若期間使用者另行複製則立即取消還原）。
- **零讀取保護 500 MB Office／20 GB 圖檔**：遇到圖片、截圖、影片、Office（`com.microsoft.*`）、Adobe、iWork 或未知格式時**絕不呼叫讀取資料**，從根源杜絕卡頓與爆記憶體。
- **原生 App 原子 AX 寫入＋不中斷保底**：無法快照剪貼簿時，先於原生文字框嘗試 `kAXSelectedTextAttribute` 一次寫入並確認生效（完全不碰剪貼簿）；若目標為 Electron／網頁等不支援 AX 寫入的 App，則不讀取舊資料、直接一次 `⌘V` 貼完，確保長段語音輸入 100% 流暢不亂跳。

## v1.1.4（Build 7）— 2026-12-19

### 修復長段落分批直打中途截斷問題
- **修正長句只輸入前面一小段就中止並跳警告**：當剪貼簿為圖片／富文字／檔案而改走直打分批模式（每批 20 UTF-16 字元）時，原本從第 2 批起會嚴格要求游標位置必須等於 `初始位置 + 已送出字數`；Electron／網頁編輯器非同步更新游標時會誤判為焦點改變，立刻切斷後半段文字並跳出警告。現在第 2 批起只確認**同一個 App、視窗、輸入框與未鎖定**，不再因游標非同步延遲而中斷長段落。

## v1.1.3（Build 6）— 2026-12-19

### 簡化送出確認流程，告別長段落誤報
- **改為「焦點不變即可送出」**：移除貼上後強制逐字回讀 180 ms 的嚴格比對，改為短暫緩衝（短句 120 ms、長段落 180 ms）後只確認**焦點未切換（同一 App、視窗、輸入框）與無按鍵按住**，就直接完成 Enter 送出並隱藏浮窗，解決說一大段話時常跳出「無法確認完整內容」警告框的問題。
- 仍完整保留防誤送保護（切換視窗／輸入框立即停止並保留文字）、複合剪貼簿保護與選單列 10 分鐘最近文字暫存。

## v1.1.2（Build 5）— 2026-12-19

### 改良 Electron／網頁輸入框回讀驗證
- **局部回讀對不上時自動改用全文比對**：修正 `TextInjector.classifySample` 遇到游標偏移或 `AXStringForRange` 不一致時直接回報「無法確認完整內容」的盲點，現在會自動退回全文前後比對，並容許編輯器自動補上的單一分隔空白／換行與 `\u{FEFF}` 零寬字元。
- **支援無法回讀內容的 Electron／網頁編輯器**：當目標欄位前後皆不提供 `AXValue`／`AXStringForRange`，但整個驗證期間焦點（App、視窗、輸入框）完全沒有變動時，不再跳出誤報警告，會正常完成輸入與送出。

## v1.1.1（Build 4）— 2026-12-19

### 修復聽寫浮窗未置頂問題
- **提升聽寫浮窗層級並鎖定顯示於畫面最前方**：將 `DictationHUDPanel` 視窗層級由 `statusBar`（25）提升至 `screenSaver`（1000），停用系統自動隱藏（`canHide = false`），並於每次階段切換、跨 Space 切換或視窗未在目前 Space 時主動呼叫 `orderFrontRegardless()`（仍維持不搶焦點、預設滑鼠穿透）。

## v1.1.0（Build 3）— 2026-12-19

### 新增 Qwen3-ASR 1.7B 本機語音模型
- **新增 Qwen3-ASR 1.7B（Q8_0 GGUF）本機選項**：在「語音模型」新增第三個本機選項，使用者可一鍵自 Hugging Face（`handy-computer/Qwen3-ASR-1.7B-gguf`，固定 revision `0e0a596`，Apache-2.0，約 2.19 GB）下載並經 SHA-256 驗證後離線使用，與既有 Cohere Nano 共存、隨時切換不互相覆蓋。
- **原生支援廣東話與 5 分鐘長音訊**：`ChengjingNanoWorker` 沿用內嵌 Metal 加速的 `transcribe.cpp` 原生執行 Qwen3-ASR 1.7B，支援繁中／簡中／英／日／韓／廣東話（`yue`），並對超過 35 秒的錄音自動於靜音段切分，確保長口述不超過上下文上限。
- **說話同步即時顯示與背景下載體驗**：支援邊說邊出字（首筆 0.60 秒、後續每 0.85 秒單執行緒更新）；下載期間維持原本選用的語音模型直到驗證完成，選單列與主視覺即時顯示 GB 進度並可隨時取消。

## v1.0.1（Build 2）— 2026-12-19

### 音訊收音與即時預覽修復
- **完整支援 macOS 聚集裝置（Aggregate Device）與多聲道錄音介面**：新增 `MultiChannelMonoDownmixer`，將任意 N 聲道硬體輸入（如 4 聲道離散聚集裝置）先依各聲道即時能量包絡混音為滿刻度單聲道 Float32，再交由 1ch→1ch `AVAudioConverter`（強制 `channelMap = [0]`）重取樣；徹底解決 macOS `AVAudioConverter` 對 >2 聲道離散輸入預設 `channelMap = [-1]`（全靜音）以及僅讀取第 0 聲道導致波形與辨識收不到聲音的問題。
- **Cohere Nano 說話同步即時顯示文字**：將分段預覽週期由 1.55 秒優化為首筆 0.45 秒、後續每 0.55 秒單執行緒非堆積更新（實機 Metal 單次推論約 35–97 ms），開口後即同步浮現文字。
- **修復按 Enter 結束時中斷預覽誤殺推論輔助程式**：`NanoWorkerClient` 僅於 `.final` 取消或明確中止回合時結束子程序，避免預覽中按 Enter 時提前關閉 `ChengjingNanoWorker` 導致完整辨識失敗。
- **移除未使用聲道的直流偏移**：降混前扣除各聲道平均值，避免聚集裝置中未接麥克風的子裝置以固定偏壓搶走「主要聲道」判定。
- **明確提示未授權麥克風**：`AudioCaptureService` 啟動前明確檢查系統麥克風授權，不再讓系統於未授權時靜默送出全零音訊。

## v1.0.0（Build 1）— 2026-12-19

### 首次正式版本
- **原生 macOS 介面與浮窗**：完整實作 760 × 546 pt 原生 SwiftUI／AppKit 設定視窗（語音輸入、AI 潤飾、使用權限三頁）、深淺與跟隨系統主題切換、核心向量繪製光絲主視覺、1024 px 向量 AppIcon.icns，以及非啟用滑鼠穿透聽寫浮窗（420 × 225 pt 透明畫布、376 pt 內卡、11 根即時音量柱與鍵帽提示）。
- **本機雙語音引擎**：
  - 內建編譯 `arm64`（macOS 15.0+）原生推論輔助程式 `ChengjingNanoWorker`（固定 `transcribe.cpp` commit `fcdf11ce`，Metal 著色器內嵌），支援 Cohere Transcribe 2 Nano（Q8_0 GGUF）離線辨識、串流下載、2 MiB 分塊 SHA-256 驗證與長音訊能量分段。
  - 支援 macOS 26+ 原生本機 `SpeechAnalyzer` / `SpeechTranscriber`（弱連結 `Speech.framework`，相容 macOS 15.0 不崩潰），含資產狀態檢查與香港粵語對應。
- **實體修飾鍵快捷鍵與跨版本權限監控**：
  - 實作左右 Command 雙擊狀態機（單按 0–310 ms、間隔 0–360 ms、第二次放開觸發）、聆聽期 Enter／數字鍵盤 Enter 攔截鎖定、再次雙擊只輸入與 Esc 隨時取消。
  - 動態解析 macOS 27.3+ 範圍授權 API（`kAXTrustedCheckOptionTargetBundleIdentifier` / `kAXTrustedCheckTargetAllApplications`），支援限定 App `CGEvent.tapCreateForPid` 與舊版系統全域輔助使用。
- **選用文字潤飾與本機原意防護**：
  - 預設關閉潤飾；macOS 26+ 支援 Apple Intelligence（弱連結 `FoundationModels.framework`）；跨版本支援 OpenRouter（鑰匙圈安全儲存、首次同意確認、ZDR 與拒絕資料蒐集預設、三家 OpenAI／Google／Anthropic 即時目錄推薦與自訂規則編輯）。
  - 共用本機 `TranscriptGuard` 嚴格保護英文人名／大小寫／次數、技術字串（URL／Email／版本號／路徑／時間／C++）、數字、否定與問句意圖，任何異常一律安全回退完整原文。
- **原位置焦點鎖定、複合剪貼簿保護與穩定回讀**：
  - 支援純文字剪貼簿暫借（A 路：檢查存取策略、24 MB／180 ms 預算、280 ms 版本驗證復原）與字素叢集安全直打分流（B 路：每批 ≤ 20 UTF-16 單元、8 ms 節奏、絕不清空複合剪貼簿）。
  - 寫入後持續回讀至少 180 ms 確認文字穩定停留才發送單次 Return；焦點變更、文字消失或密碼欄自動停止並保護文字。
