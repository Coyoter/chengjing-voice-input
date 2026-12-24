# 澄境語音輸入法 — 驗收測試報告（Spec 1.0，App v1.2.4）

本報告依規格第 20–23 節與 63 項驗收案例逐一紀錄實測狀態，並嚴格區分：

- **真機通過**：於本機 Apple Silicon（`arm64`）、macOS 27.4 實機執行 Release 產物或真實網路／系統檢查通過。
- **模擬通過**：透過確定性單元測試（`./Scripts/run-tests.sh`，共 77 項測試、0 失敗）以注入時鐘、假焦點／假 AX 後端、假剪貼簿與網路替身驗證核心行為。
- **尚待真機驗證**：需實際授予系統麥克風／跨 App 輔助使用權限、真實麥克風口述、macOS 15.x 實機或使用者個人付費 OpenRouter 金鑰方能完成之項目（遵循規格不代替使用者授與系統隱私權限、不註冊登入項目、不要求交付個人金鑰之原則）。

---

## 建置與實機環境摘要

| 項目 | 實測數值 |
|---|---|
| 實機環境 | Apple Silicon（`arm64`），macOS 27.4（Build `26D5036g`） |
| 工具鏈 | Swift 6.4.2 / Apple Clang 21 / CMake 4.5.1 |
| 主程式 Mach-O | `arm64`，`LC_BUILD_VERSION minos 15.0`，0 個非系統動態庫 |
| 弱連結檢查 | `Speech.framework`、`FoundationModels.framework` 皆為 `LC_LOAD_WEAK_DYLIB` |
| 推論輔助程式 | `ChengjingNanoWorker`（`arm64`，`minos 15.0`，`transcribe.cpp` 0.6.0 commit `fcdf11c`，Metal 內嵌，自檢 `ok status=0 metal=1`） |
| 簽章與封裝 | 本機 ad-hoc 簽章（`-`）由內往外通過 `codesign --verify --deep --strict`；未經 Apple 公證 |
| 封裝檔 SHA-256 | `68e3855a15da4b6355f35bb6a18bf110793a36b342902218b246a8b6488dc571`（`ChengjingVoice-1.2.4-arm64.zip`） |
| 視覺 @2x 截圖與 sRGB | `1520 × 1092 px`，淺／深色 `paper`、`card`、`mint` 純色區最大 sRGB 通道誤差 **0**（門檻 ≤ 2） |
| 公開目錄實連檢查 | `GET https://openrouter.ai/api/v1/models` 即時取回 475 筆公開模型；三家出廠示例 ID 均存在於目前目錄 |
| 自動化測試套件 | `./Scripts/run-tests.sh`：**77 / 77 通過，0 失敗**（8.28 秒） |
| v1.2.4 回歸修復 | 分離 `AsyncTimeout.run` 的 `onCancel` 與 `onTimeout`（修正取消進行中 `.preview` 時誤殺暖機 `ChengjingNanoWorker` 導致「沒有聽到完整語音」），新增 `.final` 遇 `processCrashed` 單次自動重建重試；放寬空白／僅佔位文字（`AXPlaceholderValue`）Electron／Chromium `AXTextArea` 的貼上後確認，優先採納所有正向證據並保留非空草稿與原生單行欄位防誤送保護，另新增零文字內容貼上診斷日誌 |
| 深度穩定性與待機 0% CPU 修復（v1.2.3） | 完成 P0-1（`F_SETNOSIGPIPE` + `EPIPE`，20 次崩潰寫入 3.2 MB 不閃退）、P0-2（`AsyncTimeout` + `wakePipe`/`poll()`，0.20–0.25s 硬逾時準時返回且 10 次無回應後恢復）、P0-3（貼上失敗／>16 KB 字數不變／活游標凍結絕不送出 Enter；不透明網頁編輯器維持相容）、P0-4（每次等待與寫入／貼上／送出前同步檢查取消令牌）、P1-5（新複製內容絕不覆蓋）、P1-6（50 次連續輸入繼承最初原始剪貼簿）、P1-7（180 ms 硬逾時＋單一讀取上限）、P1-8（Carbon `PasteboardGetItemFlavorFlags` 零讀取略過 `promised`/`senderOnly`＋`autoreleasepool`）、P1-9（AX 直寫前重驗焦點與修飾鍵）、P2-10（POSIX `O_NOFOLLOW` + 1 MiB 重用緩衝，64 MiB 驗證增量由 `+64.2 MiB` 降至 `+0.81 MiB`）、P2-11（Apple Speech 256 塊有界緩衝與溢位錯誤）、P2-12（300 回合 `clearRecordedSamples` 呼叫 701 次，FD `4→4`、RSS `+0.7 MiB`），以及 50 次真實 Worker 循環 FD `4→4`；待機移除隱藏浮窗無限旋轉動畫與 1 Hz 無意義重繪 |
| 喚醒穩定度與 CPU 空轉修復（v1.2.2） | 實機取樣（`sample 30537`）確認 6 條 `NSFileHandle.fd_monitoring` 執行緒於 `NanoWorkerClient.swift:209` EOF 空轉占用 377%–404% CPU；改以獨立 `/dev/null` 重導 `stderr`（及後備 EOF 清除／關閉）、於 `NanoWorkerClient` 加入世代計數防止舊 `terminateSession()` 誤殺新回合握手、加入 `captureInFlight` 防止遲到 `onWaitingForFocus` 誤取消，並於 `EventTapManager` 正常事件到達時重置逾時累計（新增 2 項回歸測試全數通過） |
| 通用 AX 焦點恢復與五段檢查點（v1.2.1） | 實作 `AccessibilityBackend` 與非阻塞探測佇列：正常取得焦點時 0 延遲立即聽寫；遇到 `-25212`／`-25204` 時依目標 App 支援程度通用嘗試 `AXManualAccessibility`（支援或 `-25205` 略過）與 `AXEnhancedUserInterface`（即使寫入回傳 `-25208` 仍一律重讀確認），最多等待約 6 秒並於浮窗顯示「正在確認輸入框」；點擊、按鍵、切窗、換 App 或按 `Esc` 立即中斷；全流程五段檢查點皆支援暫時不可讀恢復與持續不可讀拒送；新增不含任何文字內容的 JSONL 診斷日誌（9 項新單元測試全數通過） |
| 三層原子輸入架構（v1.2.0） | 全面移除日常 20 字分段打字；輕量白名單（純文字、`html`、`rtf`、網址、Chromium 文字、`file-url`）快照＋一次 `⌘V`＋600 ms 還原；圖片／Office（`com.microsoft.*`）零讀取保護；原生 App 先試 `kAXSelectedTextAttribute` 原子寫入並驗證生效，不支援時直接單次 `⌘V` 不中斷（新增 3,000 字一次貼上與零觸碰剪貼簿測試全數通過） |
| 送出確認簡化（v1.1.3） | 移除強制逐字回讀 180 ms 檢查，改為短暫緩衝（120 ms／長段落 180 ms）後只驗證焦點未變且無修飾鍵按住即送出 Return；仍保留切換視窗／欄位即停止與剪貼簿保護 |
| 聽寫浮窗置頂修正（v1.1.1） | `DictationHUDPanel` 層級由 `statusBar`（25）提升至 `screenSaver`（1000），停用 `canHide`，並於階段切換與 `activeSpaceDidChangeNotification` 主動 `orderFrontRegardless()`，確保全螢幕 App（如全螢幕 Antigravity）與跨 Space 切換時浮窗仍置頂且不搶焦點 |
| Qwen3-ASR 1.7B 驗證（v1.1.0） | Hugging Face 固定連結 `HEAD` 實連回傳 `HTTP/2 200` 與精確位元組 `2,185,030,624`（重導向至受信任 `.hf.co`）；`ChengjingNanoWorker` 支援 `qwen3_asr` 架構、粵語 `yue` 與 >35s 能量分段；三模型切換與 GB 進度主視覺已於 `@2x` 截圖（含 `12-qwen3-downloading-light.png`）目視確認無裁切；實際 2.19 GB 模型下載與語音推論待使用者於 App 內點選下載後實機執行 |
| 聚集裝置端對端（v1.0.1） | 以 4 聲道 44.1 kHz 離散格式模擬聚集裝置（第 0 聲道直流偏壓、第 2 聲道為 5.84 秒中文語音）：v1.0.0 直接 4ch→1ch 轉換峰值 **0.0**（全靜音）；v1.0.1 降混後峰值 0.896，交由 Release 版 `ChengjingNanoWorker` 與實際下載的 Cohere Nano Q8 模型（Metal `MTL0`）辨識 |
| 說話同步預覽（v1.0.1） | Worker 就緒 102 ms；每 0.55 秒一次預覽，單次 26–161 ms，文字逐步增長至完整句；完整辨識 60 ms、status=0，內容與預覽最終一致 |

---

## 逐案驗收表（63 項）

| ID | 操作或輸入 | 狀態 | 證據與備註 |
|---|---|---|---|
| UI01 | 亮暗各開一次設定 | 真機通過 | Release `.app` 輸出 `01-voice-ready-light.png` 與 `02-voice-ready-dark.png` 皆為 `1520×1092 px`、七字品牌、向量主視覺與四列對齊達標，純色 sRGB 偏差 0。 |
| UI02 | 跟隨系統，切系統外觀 | 尚待真機驗證 | 已實作 `NSApp.appearance`、主視窗與浮窗同步切換邏輯；系統層即時切換待真機互動確認。 |
| UI03 | 開啟減少動態與 VoiceOver | 尚待真機驗證 | 已實作 `accessibilityReduceMotion` 靜態降級與完整 VoiceOver 標籤／開關數值；待實際開啟系統 VoiceOver 走查。 |
| UI04 | 外部 App 雙擊 ⌘，設定視窗在背景 | 尚待真機驗證 | `DictationHUDPanelController` 使用 `nonactivatingPanel`、`canBecomeKey=false`、`orderFrontRegardless()`；待使用者授權跨 App 後實測。 |
| UI05 | 正常寫入或送 Return | 模擬通過 | `DictationCoordinatorTests.testOR10...` 驗證成功寫入並送出後立即回到 `.idle`（隱藏浮窗，無「已輸入」殘留）。 |
| UI06 | 試說、完成、再試、複製、關閉 | 模擬通過 | `DictationCoordinatorTests.testUI06TrialModeNeverWritesExternal` 驗證零外部寫入、零 Return、關閉清空試說結果。 |
| OS01 | 15.x 晶片機啟動 | 模擬通過 | `LC_BUILD_VERSION minos 15.0`、`Speech`/`FoundationModels` 弱連結均經 `otool` 實機檢查；`testOS01MacOS15MigrationNeverEnablesCloud` 與 `07-macos15-ai-2cards-light.png` 驗證兩卡版面與本機回退。實機 macOS 15.x 啟動尚待實體 15.x 裝置覆核。 |
| OS02 | 26+ 選 Apple Speech，系統 AI 未開 | 尚待真機驗證 | `AppleIntelligencePolisher.checkStatus` 分別區分 `deviceNotEligible`/`notEnabled`/`modelNotReady`/`unsupportedLocale` 並獨立於語音辨識；待實機停用系統 AI 狀態覆核。 |
| OS03 | 登入項目關、開、待核准、系統移除 | 尚待真機驗證 | `LoginItemManager` 直接對應 `SMAppService.mainApp.status` 並於視窗／選單刷新同步；依規格不代使用者註冊登入項目。 |
| OS04 | 登入自啟及 Finder 再開第二份 | 真機通過 | 實機以 `--login-item` 啟動第一份後再開第二份，第二份立即由 `SingleInstanceLock` 偵測並正常退出，且登入模式不開主視窗。 |
| OS05 | 鎖屏、睡眠再喚醒 | 模擬通過 | `DictationCoordinatorTests.testOS05SystemSleepStopsMicAndClearsRecentText` 驗證停麥、清空暫存與回閒置；實機睡眠喚醒待使用者覆核。 |
| AX01 | 麥克風拒絕再允許 | 尚待真機驗證 | `SystemCapabilityMonitor` 即時重讀 `AVCaptureDevice.authorizationStatus` 且不關閉設定頁；依規格不代使用者更動隱私權限。 |
| AX02 | 舊系統開輔助使用 | 尚待真機驗證 | 依 `OSVersionInfo.supportsScopedCrossAppAuthorization` 分流「輔助使用」與「跨 App 輸入」文案與設定頁連結；待 macOS 15–27.2 實機覆核。 |
| AX03 | 27.3 只准 A，切 A、B、本工具 | 尚待真機驗證 | 已實機 `dlsym` 驗證 macOS 27.4 存在 `kAXTrustedCheckOptionTargetBundleIdentifier` 與 `kAXTrustedCheckTargetAllApplications` 符號，並實作 `CGEvent.tapCreateForPid`；實際授權切換待使用者於系統設定授權後測試。 |
| AX04 | 原已授權，tap 建立失敗 | 模擬通過 | `EventTapManager.reconcile` 區分全域缺少輸入監控（`.needsInputMonitoring`）與一般建立失敗（`.failedToCreate`），`PermissionsView` 分開呈現重試或輸入監控引導。 |
| AX05 | 回合中撤回授權 | 模擬通過 | `DictationCoordinatorTests.testAX05PermissionRevokedMidRoundStopsCleanly` 驗證立刻停止且零寫入、零 Return。 |
| AX06 | 目標為密碼欄或受保護輸入 | 模擬通過 | `DictationCoordinatorTests.testAX06SecureFieldZeroRecordingZeroCloud` 驗證零開麥、零讀取、零雲端請求並提示受保護欄位。 |
| KEY01 | 兩次按住各 310 ms，間隔 360 ms | 模擬通過 | `GestureDetectorTests.testKEY01ExactBoundaryHoldAndGapTriggersOnSecondRelease` 驗證僅於第二次放開觸發一次。 |
| KEY02 | 單按 311 ms 或間隔 361 ms | 模擬通過 | `GestureDetectorTests.testKEY02ExceedingHoldOrGapDoesNotTrigger` 驗證逾時不觸發。 |
| KEY03 | 左右混按、其他修飾鍵、滑鼠點擊、⌘C | 模擬通過 | `GestureDetectorTests.testKEY03InterruptionsNeverTriggerOrBreakShortcuts` 驗證全數中斷且原快捷鍵正常放行。 |
| KEY04 | 按住 Enter、快速重按、數字鍵盤 Enter | 模擬通過 | `GestureDetectorTests.testKEY04EnterRepeatAndKeypadEnterSubmitOnlyOnce` 驗證僅鎖定一次送出並抑制 keyUp 與自動重複。 |
| KEY05 | Enter 送出關閉、或再雙擊同側 ⌘ | 模擬通過 | `GestureDetectorTests.testKEY05SecondDoubleTapDuringListeningEmitsInsertOnly` 與 `TextInjectorTests.testIN05...` 驗證寫入一次、Return 為 0。 |
| KEY06 | 準備、收音、潤飾各按 Esc | 模擬通過 | `GestureDetectorTests.testKEY06EscapeCancelsAllBusyPhases` 驗證各忙碌階段攔截取消、空閒放行。 |
| MOD01 | 真實限速下載，關視窗再開 | 模擬通過 | `ModelStoreTests.testMOD01ProgressFloorPercentNeverRoundsPrematurely` 驗證 `216,394,000 / 527,797,280` 向下取整為 40% 且未驗證前上限 99%，背景下載於 `AppController` 持續同步選單列；實際 528 MB 限速下載待真機執行。 |
| MOD02 | 下載取消後舊請求晚回來 | 模擬通過 | `ModelStoreTests.testMOD02CancelledDownloadIgnoresLateInstall` 驗證單調 `downloadID` 阻擋過期安裝。 |
| MOD03 | 磁碟不足、HTTP 異常、檔案被截斷或竄改 | 模擬通過 | `ModelStoreTests.testMOD03DiskSpaceSymlinkHTMLAndCorruptionKeepPreviousValidFile` 驗證空間檢查、HTML 拒收、符號連結拒收、雜湊不符隔離與保留原有效檔。 |
| MOD04 | 首次驗證後斷網重開，AI 關閉 | 尚待真機驗證 | 程式預設不聯絡 OpenRouter、僅於模型存在時做本機 SHA-256 重驗；待真機完成首次 528 MB 模型下載後斷網實測。 |
| MOD05 | 從 Apple 選未安裝 Cohere 後取消 | 模擬通過 | `AppController.selectRecognizer` 於 Cohere 未就緒時維持 `Apple Speech` 直到下載驗證成功；取消時清除待切換旗標，不更動語言。 |
| ASR01 | Cohere 講 35、90、295 秒，各段有不同標記 | 尚待真機驗證 | 已內嵌 `transcribe.cpp` 0.6.0（原生長音訊 35s 能量分段）並完成管線協定測試與 Metal 自檢；實際 295 秒語音待下載 528 MB 權重後真機錄音驗證。 |
| ASR02 | Apple 暫定句彼此重疊再確認末句 | 模擬通過 | `DictationCoordinatorTests.testASR02AppleSpeechSegmentMergerReplacesVolatileAndKeepsFinalized` 驗證重疊暫定替換、空白假設清除與英文字距銜接。 |
| ASR03 | 靜音、斷麥、截斷、helper 崩潰、五分鐘上限 | 模擬通過 | `DictationCoordinatorTests.testASR03TruncatedFinalNeverDelivered` 驗證截斷回報錯誤且絕不送半句；300 秒上限強制 `.maxDurationReached` 不自動送出。 |
| ASR04 | 繁中、簡中、英、日、韓與 Apple 粵語 | 尚待真機驗證 | 已完成繁中簡轉繁與技術字串保護單元測試及 `yue-Hant-HK` 對應表；六語系真機語音準確率待實機錄音驗證。 |
| OR01 | 兩次開模型選擇器，中間有新上架模型 | 模擬通過 | `OpenRouterCatalogTests.testOR01AndOR02MultiPageFilteringAndLiveRefresh` 驗證每次重查、固定三品牌與不改動使用者釘選；實連公開目錄亦已確認回傳 475 筆模型。 |
| OR02 | 多頁、重複 ID、批次及純圖像模型 | 模擬通過 | `testOR01AndOR02MultiPageFilteringAndLiveRefresh` 驗證分頁合併去重並排除純圖像、`:batch`、`openrouter/auto`。 |
| OR03 | 一家缺資料或已全部下架 | 模擬通過 | `OpenRouterCatalogTests.testOR03MissingOrExpiringBrandKeepsEmptySlot` 驗證 30 日內下架遭排除並保留空狀態與另兩家可選。 |
| OR04 | 斷網、429、部分回應、舊請求較晚返回 | 模擬通過 | `OpenRouterCatalogTests.testOR04FailuresAnd429PreserveCache` 驗證保留快取與 `Retry-After` 等待；`latestAcceptedRequestID` 防止舊回覆覆蓋新清單。 |
| OR05 | 調整費率、即將下架、已選值離開推薦 | 模擬通過 | `OpenRouterCatalogTests.testOR05PricingCapAndUnknownPriceHandling` 驗證 `Decimal` `$0.002` 門檻與負／未知價不當零元，UI 頂部顯示「使用中」不自動切換。 |
| OR06 | 無金鑰讀目錄，再從設定測試 | 模擬通過 | 驗證查目錄無 `Authorization` 標頭、付費測試須經同意且僅送出固定範例句；實際付費呼叫待使用者自填金鑰後執行。 |
| OR07 | 儲存、替換、移除 Key、鑰匙圈鎖定 | 模擬通過 | `OpenRouterClientTests.testOR07KeyValidationAndZeroSettingsLeakage` 驗證格式檢查、設定檔零金鑰洩漏與 `KeychainStore` 實作。 |
| OR08 | 選三家各一個模型，檢查各請求 | 模擬通過 | `OpenRouterClientTests.testOR08RequestPrivacyAndParameters` 驗證單一模型、`data_collection: "deny"`、`zdr: true`、`allow_fallbacks: false`、無 Referer 與支援參數過濾。 |
| OR09 | 401、402、403、429、5xx、200 內含 error | 模擬通過 | `OpenRouterClientTests.testOR09ErrorStatusesAndMalformed200FallbackOnceWithoutRetry` 驗證全部異常分支僅請求一次並安全回退原文。 |
| OR10 | 逾時與成功回覆同時到、回覆晚 1 秒 | 模擬通過 | `DictationCoordinatorTests.testOR10TimeoutRaceWithLatePolishReplyNeverDoubleInserts` 驗證僅一次寫入、最多一次 Return 且晚到回覆不覆蓋。 |
| AI01 | Jeff 被譯成戒福或大小寫被改 | 模擬通過 | `TranscriptGuardTests.testAI01ProtectsLatinNamesAndCase` 驗證拒用並保留原文 `Jeff`。 |
| AI02 | 英文省略、重複數錯、否定反轉、數字換掉 | 模擬通過 | `TranscriptGuardTests.testAI02MultiplicityNegationAndNumbers` 全部拒用。 |
| AI03 | 詢問句被回答、模型吐出前導指令 | 模擬通過 | `TranscriptGuardTests.testAI03PromptInjectionRefusalAndWrapperRejection` 驗證拒答、提示詞重播與包裝前綴一律回退。 |
| AI04 | 長網址、英文名、日期、百分比、版本、郵件並存 | 模擬通過 | `TranscriptGuardTests.testAI04TechnicalSpansAndDailySpacing` 驗證技術字串原樣保留、日常僅調整中文邊界空白。 |
| AI05 | 空白、拒答、超長、輸出截斷、工具呼叫 | 模擬通過 | `TranscriptGuardTests.testAI05EmptyRefusalAndOverlongRejected` 與 `testOR09...` 驗證回原文並於測試頁明示未採用。 |
| AI06 | 自訂規則儲存後再還原草稿或放棄 | 模擬通過 | `DictationCoordinatorTests.testAI06CustomRuleNeverMutatesBuiltInRules` 驗證內建規則不可變且空白自訂不啟用。 |
| IN01 | 原句中間、已有選字、空欄，各走兩種結束鍵 | 模擬通過 | `TextInjectorTests.testIN01IN04IN11PathAInsertStablePresenceAndSingleReturn` 驗證插入位置、選取替換與 Enter 次數符合設定。 |
| IN02 | AX 暫時無值 80 ms 後恢復 | 模擬通過 | `SystemTargetProber.verifyFocus` 實作 `40/80/140/200 ms` 暫不可讀重試，不誤判移位。 |
| IN03 | 同 App 換窗、換欄、移游標，另測切 App | 模擬通過 | `SystemTargetProber` 比對 PID、`AXFocusedWindow`、`AXFocusedUIElement` 與選取範圍，變更立即停止並保留完整文字。 |
| IN04 | 普通純文字剪貼簿與空剪貼簿 | 模擬通過 | `TextInjectorTests.testIN01IN04IN11...` 驗證 A 路暫借一次、280 ms 復原原始純文字與空剪貼簿。 |
| IN05 | 快照後或貼上後使用者另複製 | 模擬通過 | `TextInjectorTests.testIN05UserNewCopyAlwaysWinsOverRestore` 驗證 `changeCount` 變更後絕不覆寫使用者新複製內容。 |
| IN06 | Office、圖片、HTML、多項、詢問存取、24,000,001 bytes | 模擬通過 | `SystemPasteboardController` 檢查 `accessBehavior`（macOS 15.4+）、項目數、UTI 白名單與 24 MB 上限；`testIN06IN07IN08...` 驗證零觸碰剪貼簿並分流 B 路。 |
| IN07 | 快照讀取卡住超過 180 ms | 模擬通過 | `SystemPasteboardController` 以背景佇列搭配 180 ms 逾時分流 B 路並快取略過的 `changeCount`。 |
| IN08 | 多批 emoji、合成字符、換行 | 模擬通過 | `TextInjectorTests.testIN06IN07IN08...` 驗證 `👨‍👩‍👧‍👦` 與多行字串不拆字素叢集、每批 ≤ 20 UTF-16 單元且不發裸 Return。 |
| IN09 | 回讀只見相同字尾、游標移動或值未知 | 模擬通過 | `TextInjector.classifySample` 與 `removingSingleContiguousOccurrence` 驗證僅相同字尾或未知值不送 Return。 |
| IN10 | 顯示 100 ms 後文字消失 | 模擬通過 | `TextInjectorTests.testIN10TextDisappearedRefusesReturn` 驗證回報 `textDisappeared`、不按 Return 並保留全文。 |
| IN11 | 完整新值持續 180 ms 以上 | 模擬通過 | `TextInjectorTests.testIN01IN04IN11...` 驗證跨 ≥ 180 ms 持續存在且最後核對通過後才發送單次 Return。 |
| IN12 | 直接輸入中途變更焦點 | 模擬通過 | `TextInjectorTests.testIN12FocusChangeMidBatchStopsImmediately` 驗證第 1 批後換焦點立即停止，後續批次零送出、零 Return。 |
| IN13 | Web 編輯器沒有選取範圍 | 模擬通過 | `TextInjectorTests.testIN13WebEditorWholeValueDiffWithoutRange` 驗證前後全值精確比對與送出。 |
| IN14 | 10 分鐘到期、新回合覆蓋舊回合、手動清除 | 模擬通過 | `TextInjectorTests.testIN14RecentTextStoreLifecycle` 驗證舊計時 ID 不刪新筆、600 秒到期清空與手動清除不可取回。 |

---

## 跨 App 真機矩陣待辦清單

因依規格禁止自動化腳本代替使用者授與系統隱私權限，以下真機跨 App 矩陣請於使用者授予麥克風與指定 App 權限後，依序在空白測試對象完成抽測：

- TextEdit（純文字／富文字）：開頭／中間／選字、Enter 與雙擊結束、純文字與複合剪貼簿。
- Safari 與 Chrome（`input`、`textarea`、`contenteditable`）：驗證無 `AXSelectedTextRange` 時前後值核對。
- Electron 編輯器與辦公試算表：驗證複合剪貼簿（整頁試算表）走 B 路直打且原表格完好可貼。
- 密碼欄（如系統鎖定／瀏覽器 `type="password"`）：確認提示「此欄位受保護，無法聽寫」且零開麥。
