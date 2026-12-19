# 變更紀錄（Changelog）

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
