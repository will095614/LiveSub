# LiveSub — iOS 即時字幕翻譯 Overlay

免費、裝置端運作的 iPhone 即時字幕翻譯：開啟 App 後切到 YouTube 直播，PiP 浮窗即時顯示原文＋譯文。

架構：ReplayKit Broadcast 擷取系統音訊 → localhost socket 傳 PCM → Speech framework 裝置端辨識 → 翻譯（預設 Apple Translation framework 裝置端；選用 Gemini 批次模式）→ PiP 浮窗。預設無任何付費 API；Gemini 模式用免費額度。

## 第一次安裝（約 15 分鐘，只做一次）

前提：iPhone iOS 18 以上；一台 Windows 電腦；GitHub 帳號；Apple ID。

1. **把這個專案推上 GitHub**（新 repo，名稱隨意，例如 `LiveSub`）。推上去後 GitHub Actions 會自動編譯，約 5–10 分鐘後在 repo 的 Actions 頁下載 `LiveSub-ipa` 產物，解開得到 `LiveSub.ipa`。
2. **Windows 裝簽名工具**：安裝 Apple 官網版 iTunes 與 iCloud（不要 Microsoft Store 版），再裝 AltServer。
3. **iPhone 裝 SideStore**：用 AltStore 把 SideStore 裝進 iPhone（一次性），之後 SideStore 可在手機上自己續簽，不用再接電腦。
4. **安裝 LiveSub**：把 `LiveSub.ipa` 傳到 iPhone，用 SideStore 以你的 Apple ID 簽名安裝。免費 Apple ID 簽名 7 天過期，在 SideStore 開啟自動續簽即可長期使用。
5. **首次開啟**：允許語音辨識權限；選好語言後，系統會提示下載翻譯語言包，下載完就能用。

## 日常使用（約 30 秒）

1. 開 LiveSub，選來源語言（直播說的話）與翻譯目標語言。
2. 按「1. 開始翻譯」→ 字幕浮窗（PiP）出現。
3. 點「2. 開始螢幕廣播」的藍色按鈕 → 系統跳出廣播畫面 → 按「開始廣播」（狀態列出現紅色指示是正常的）。
4. 切到 YouTube 開直播。字幕浮窗浮在 YouTube 上，即時顯示原文與譯文，可拖曳位置。
5. 結束：回 LiveSub 按「停止」，並點狀態列紅色指示停止廣播。

## Gemini 批次翻譯（選用，品質優先）

預設的 Apple 裝置端翻譯即時、離線、無限量，但口語和俚語翻得比較生硬。Gemini 模式品質較好，代價是字幕一波一波出來、延遲多幾秒。

1. 到 Google AI Studio（aistudio.google.com）建立一支免費 API key。
2. 在 LiveSub 的「翻譯引擎」區開啟 Gemini 模式，貼上 key 按「儲存 key」。Key 只存在手機的 Keychain，不會寫進程式碼或 repo。
3. 之後照常開始翻譯即可。App 會把多句打包送出（滿 4 句立刻送，未滿則約 8 秒後送，帶前文當上下文），不是逐句送。

額度：免費層 Flash-Lite 約每分鐘 15 次、每天 500 次請求（以 Google project 計，太平洋時間午夜重置；Google 未公開保證數字，實際以 AI Studio 你的 project 顯示為準）。App 的批次節奏約每分鐘 4–6 次，不會撞到每分鐘上限；500 次約可看 80 分鐘以上直播。額度用完或連線失敗時，App 自動退回裝置端翻譯並在狀態區提示，不會中斷字幕；額度用完 10 分鐘後、連線失敗 1 分鐘後自動再試 Gemini。

提醒：免費層送出的文字，Google 可能用來改善產品。直播是公開內容，敏感度低，但請自行斟酌。不填 key 就維持純裝置端模式。

## 注意事項

- 延遲約 2–4 秒（等一句話講完才出字），直播本身有傳輸延遲，體感可接受。
- YouTube 若自己開 PiP（Premium 背景播放）會擠掉字幕窗；YouTube 保持前景全螢幕播放即可。
- 音樂、多人重疊講話的辨識效果有限，這是語音辨識的本質限制。
- 免費簽名每 7 天過期：SideStore 自動續簽需手機定期連 Wi-Fi 並讓 SideStore 在背景刷新；不想管續簽可考慮 US$99/年開發者帳號。

## 開發

- 專案由 XcodeGen 產生：`brew install xcodegen && xcodegen generate` 後開 `LiveSub.xcodeproj`。
- Bundle ID 前綴已設為 `com.will095614`（`project.yml`、`BroadcastPickerView.swift` 的 `preferredExtension` 與 Keychain service 三處一致）；要改前綴記得三處同步。
- 完整架構說明與已知坑：見建置規格文件。
