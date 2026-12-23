# 澄境語音輸入法（ChengjingVoice）

安靜、優雅、隱私優先的 macOS 原生跨 App 語音輸入工具。不需要加入系統鍵盤輸入來源、不切換注音或英文輸入法；在任何輸入框雙擊 `⌘` 即可就地聽寫，支援本機離線辨識、選用 AI 潤飾與嚴格原位焦點驗證。

---

## 核心特色

- **原生 SwiftUI + AppKit 設計**：固定 760 × 546 pt 冷灰深青桌面美學、原生深淺與跟隨系統主題、向量繪製深青光絲主視覺，以及不搶焦點、滑鼠穿透的底部聽寫浮窗。
- **三種本機語音辨識引擎**：
  - **Cohere Transcribe 2 Nano（Q8_0 GGUF，約 528 MB）**：輕量快速，內建 `arm64` 靜態編譯推論輔助程式 `ChengjingNanoWorker`（固定 `transcribe.cpp` commit `fcdf11c`，內嵌 Metal GPU 加速），首次由使用者手動自 Hugging Face 下載並驗證 SHA-256 後即可全程離線辨識。
  - **Qwen3-ASR 1.7B（Q8_0 GGUF，約 2.19 GB）**：高準確度多語系本機模型（Apache-2.0），共用同一個 Metal 推論輔助程式，支援繁中、簡中、英、日、韓與廣東話（`yue`），支援邊說邊出字與長音訊自動分段。
  - **Apple Speech（macOS 26+）**：採用弱連結 `SpeechAnalyzer` / `SpeechTranscriber` 原生本機引擎，相容 macOS 15.0 不崩潰，支援香港粵語（`yue-Hant-HK`）與即時串流更新。
- **不搶焦點、不誤送**：
  - 實體修飾鍵雙擊偵測（單按 0–310 ms、間隔 0–360 ms、第二次放開觸發），不干擾 `⌘C` / `⌘V` / `⌘Tab` / `⌘Space`。
  - 雙結束模式：`Enter` 確認停留後送出（可關閉）、再次雙擊同側 `⌘` 只輸入文字、`Esc` 隨時取消。
  - 鎖定原始目標 PID／視窗／欄位與游標範圍，並支援通用輔助使用喚醒（`AXManualAccessibility`／`AXEnhancedUserInterface` 重讀確認）與最多約 6 秒非阻塞漸進式定位（顯示「正在確認輸入框」、點擊／按鍵／切換視窗或按 `Esc` 立即停止）；採用三層原子輸入架構（輕量白名單剪貼簿快照＋一次 `⌘V`＋600 ms 還原、原生 App `kAXSelectedTextAttribute` 零觸碰剪貼簿原子寫入、Electron／網頁單次 `⌘V` 不中斷保底），絕不讀取 500 MB Office 或大型圖檔，千字長段落一次到位不亂跳。
  - 於初始定位、辨識完成、AI 潤飾完成、貼上前與送出前五個檢查點驗證同一輸入框並處理暫時性不可讀，焦點移位或持續無法確認立即停止並保留文字；另提供不記錄使用者文字的焦點診斷日誌（`~/Library/Logs/ChengjingVoice/focus-diagnostics.log`）。
- **隱私優先的選用文字潤飾**：
  - 預設關閉潤飾；macOS 26+ 支援本機 **Apple Intelligence**（弱連結 `FoundationModels`）。
  - 跨版本支援 **OpenRouter**（API Key 僅存 macOS 鑰匙圈、首次同意確認、預設 `data_collection: "deny"` 與 `zdr: true`、每次展開即時查詢 OpenAI／Google／Anthropic 三家公開目錄推薦）。
  - 本機 `TranscriptGuard` 嚴格保護英文姓名與大小寫（例如 `Jeff`、`API`）、網址、Email、版本號、數字、否定極性與問句意圖，異常一律回退完整原文。

---

## 系統需求

- **硬體**：Apple Silicon（M1 / M2 / M3 / M4 系列 `arm64` Mac）
- **作業系統**：
  - **macOS 15.0+**：支援 Cohere Transcribe 2 Nano 與 Qwen3-ASR 1.7B 本機辨識、關閉／OpenRouter 潤飾、輔助使用跨 App 控制。
  - **macOS 26.0+**：新增 Apple Speech 本機辨識與 Apple Intelligence 本機潤飾。
  - **macOS 27.3+**：新增「指定 App」細粒度跨 App 授權偵測與 Per-PID 事件監聽。

---

## 使用與安裝

完整繁體中文新手安裝、授權、聽寫與選用 AI 設定教學請見：[使用手冊（docs/USER_GUIDE.md）](docs/USER_GUIDE.md)。

驗收測試紀錄（含全部 63 項案例逐案狀態、真機／模擬標註與視覺比對）請見：[驗收報告（docs/VERIFICATION.md）](docs/VERIFICATION.md)。

---

## 從原始碼建置與測試

需要 macOS（Apple Silicon）、Swift 6+ 工具鏈（Xcode 或相容 Command Line Tools）、CMake 3.16+ 與 Git：

```bash
# 1. 執行全部自動化單元測試（74 項測試涵蓋 P0–P2 穩定性回歸、300 回合與 50 次程序壓力測試、焦點恢復、喚醒穩定度、手勢、校對防護、OpenRouter、模型驗證、寫入回讀與協調器）
./Scripts/run-tests.sh

# 2. 完整建置 Release：編譯 ChengjingNanoWorker、產生 AppIcon.icns、組裝 .app、檢查 Mach-O 與弱連結、簽章並打包 ZIP + SHA-256
./Scripts/build-app.sh
```

> 若使用自訂 Xcode 路徑或開發者憑證簽章，可透過環境變數指定：
> ```bash
> CHENGJING_DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer" \
> CHENGJING_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
> ./Scripts/build-app.sh
> ```
> 未設定 `CHENGJING_SIGN_IDENTITY` 時，預設採用本機 ad-hoc 簽章（`-`），本機可用但未經 Apple 公證。

---

## 專案結構

```text
chengjing-voice-input/
├── Config/                      # Info.plist 與 Entitlements
├── Native/
│   ├── ChengjingNanoWorker/     # C++17 二進位管線推論輔助程式（包裝 transcribe.cpp）
│   └── fetch-transcribe-cpp.sh  # 固定版本拉取腳本（fcdf11ce）
├── Resources/AppIcon/           # 向量生成的 1024px 母圖與多尺寸 AppIcon.icns
├── Scripts/
│   ├── build-worker.sh          # CMake Release arm64 + Metal 內嵌編譯腳本
│   ├── generate-icon.swift      # CoreGraphics 向量 App 圖示產生器
│   ├── run-tests.sh             # 自動化單元測試執行腳本
│   └── build-app.sh             # Release 封裝、Mach-O 檢查、簽章與 ZIP/SHA-256 打包腳本
├── Sources/
│   ├── ChengjingCore/           # 核心演算法、狀態機、權限、雙引擎、OpenRouter 與安全寫入層
│   └── ChengjingVoiceApp/       # 原生 SwiftUI / AppKit 視窗、主視覺、浮窗與選單列
├── Tests/ChengjingCoreTests/    # 涵蓋 63 項規格重點之確定性單元測試
└── docs/
    ├── USER_GUIDE.md            # 繁體中文新手使用手冊
    └── VERIFICATION.md          # 逐案驗收報告
```

---

## 授權與第三方聲明

- 本專案程式碼採 [MIT License](LICENSE) 釋出。
- 第三方開源軟體（`transcribe.cpp`、`ggml`、`miniz`）與模型權重（Cohere Transcribe 2.0 Nano）授權條款詳見 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
- 版本歷程詳見 [CHANGELOG.md](CHANGELOG.md)。
