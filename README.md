# 精確定位（WatchGPSBridge）

用 **Apple Watch Companion App** 取得精確 GPS，即時傳到 **iPhone**，並以 **每 1 萬點一個 GPX** 持續寫入 **iCloud Drive**；逾時未收到訊號會通知。捷徑只需定時打開 **iPhone App**。Mac 上用可上架的 **精確定位 Geotag** App 依照片拍攝時間寫入 EXIF GPS，並支援 GPX ⇄ 舊 geotag JSON 互轉。

## 為什麼一定要 Watch App？

Apple 不提供「內建 GPS 廣播給第三方 iPhone App」的 API。要穩定取得 Watch 高精度定位並做斷線提醒，必須安裝 Companion Watch App。

## 運作流程

1. 捷徑／手動打開 **iPhone「精確定位」**
2. iPhone 用 HealthKit `startWatchApp` **喚醒 Watch Companion**
3. Watch 以最高導航精度定位，並用運動工作階段維持背景 GPS
4. 點位經 WatchConnectivity 傳到 iPhone
5. iPhone **連續寫入** iCloud：`Documents/Tracks/track-….gpx`，每滿 **10,000** 點開新檔；記錄中會以 **Live Activity** 顯示在靈動島／鎖定畫面
6. 超過約 60 秒沒收到點位 → 每分鐘自動喚醒手錶；連續約 5 分鐘仍無訊息才本地通知
7. Mac 同步 iCloud 後，用 **精確定位 Geotag** 幫照片標 GPS

## 環境需求

- macOS + Xcode 15+（建 iOS／watchOS／macOS App）
- iPhone（iOS 17+）與支援 GPS 的 Apple Watch（watchOS 10+）
- Apple Developer 帳號（HealthKit + **iCloud Documents**；Mac App 用 sandbox）
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)

## 建置步驟（iPhone / Watch）

```bash
brew install xcodegen
./scripts/generate-xcodeproj.sh
open WatchGPSBridge.xcodeproj
```

版本：**1.0.0**（build 見 `project.yml` 的 `CURRENT_PROJECT_VERSION`）。

在 Xcode：

1. Signing 已固定為 Team `VHX5NF3JWK`、Automatic（見 `project.yml`）
2. Bundle ID：`com.invisibleworkshop.watchgpsbridge`／`com.invisibleworkshop.watchgpsbridge.watchkitapp`
3. Capabilities 啟用 **HealthKit** 與 **iCloud → iCloud Documents**  
   Container：`iCloud.com.invisibleworkshop.watchgpsbridge`（entitlements 已寫好）

### 上 TestFlight（建議；Watch 常無法用 Xcode 直裝）

1. [App Store Connect](https://appstoreconnect.apple.com) 新建 App（若尚未建立）  
   Bundle ID：`com.invisibleworkshop.watchgpsbridge`，名稱可用「精確定位」
2. Xcode → scheme **WatchGPSBridge** → **Any iOS Device (arm64)**  
   → **Product → Archive**
3. Organizer → **Distribute App** → **App Store Connect** → Upload  
   （Watch companion 會跟著 iPhone archive 一併上傳）
4. Connect 處理完 build 後，到 TestFlight 加測試者／裝置；iPhone 安裝後再裝 Watch App

請允許：Watch 定位、健康權限、iPhone 通知、iCloud。

## 儲存格式（iCloud）

Finder 路徑大致為：

```text
iCloud Drive / 精確定位 / Documents / Tracks /
  track-2026-10-23T04-00-00Z-part0001.gpx
  track-2026-10-23T05-12-11Z-part0002.gpx
  ...
```

每個檔案約 1 萬點（GPX 1.1）。每個點保存座標、高度、時間、速度、航向，以及水平精度與垂直精度。速度與航向寫在 GPX 標準欄位；精度寫在 extensions。目前開啟中的檔會持續覆寫進度；滿 1 萬點後封存並開新檔。可連續記錄，不設總上限。

舊版曾使用 geotag JSON（`TrackChunkFile`）；iPhone 開啟舊檔會讀取後改寫為 GPX。Mac App「格式互轉」可 GPX ⇄ JSON 雙向轉換。

## Mac App：精確定位 Geotag（可上架 Mac App Store）

原生 SwiftUI macOS App（App Sandbox），Bundle ID：`com.invisibleworkshop.watchgpsbridge.geotag`。

```bash
./scripts/generate-xcodeproj.sh
open WatchGPSBridge.xcodeproj
# scheme：PreciseGeotagMac → Archive → Distribute → Mac App Store
```

功能：

1. **照片與地圖**：這一頁用本機已索引的 GPS Waypoint。Waypoint 區間預設為第一天到最後一天，左側日期列表只列出區間內、Waypoint 裡實際有的日期。點選日期後只列出當天 Waypoint；未點選日期則列出區間內全部。日期與 Waypoint 都可用 Shift 選連續區間。Waypoint 清單上方可用時分選擇器按「跳到」，清單會選取並移到當天最接近該時分的 Waypoint。Waypoint 清單下方可按「計算」，顯示目前列出或 Shift 選取範圍的點數、開始／結束時間、經過時間、最高／最低高度、最大爬升（單一段連續上升的最大值），以及總爬升／總下降。Waypoint 會畫在 Apple 地圖上。選擇照片後用下拉選單選擇取點方式。按「開始 Geotag」才依取點方式對點。有選取照片時只重新對點選取的檔案；沒有選取時只處理尚未對應軌跡的照片。變更取點方式時會保留已有的對點結果。三種方式為：依最大時間差插點、不論時間差取前後兩點插點、指定地圖地點。時間對點時兩點之間按時間比例計算位置。確認結果後按「寫入 Geotag」寫入已對點的照片 GPS。「寫入 Geotag」不會重新對點。照片清單的 GPS 欄只顯示原檔已有的座標，寫入後才會更新。拍攝時間與時區維持原樣。照片與 GPS 地點過濾在表頭欄位名稱上，都可依日期過濾。Geotag 處理清單中目前列出的照片，並對本機索引中的全部 Waypoint 取點。地圖右上角可搜尋地點，選好後地圖會移到該處。指定地圖地點時，在地圖上點選位置，選取的照片會寫入同一個 GPS。
2. **軌跡**：這裡列出 iCloud 軌跡與匯入的本機 GPX，並顯示索引狀態。App 啟動時會把 iCloud 軌跡寫入本機 SQLite 索引；也可按「更新索引」。按「匯入本機 GPX」會把本機軌跡一併寫入同一份索引。索引檔放在本機 Application Support，並保存速度、航向、水平精度與垂直精度。照片頁不需要逐檔選軌跡。舊 GPX 若沒有這些欄位，索引會記成未知。

寫入會改原檔，請先備份。時區修改請用獨立的 EXIF 編輯器。

## Mac App：EXIF 編輯器

獨立 SwiftUI macOS App，Bundle ID：`com.invisibleworkshop.exifeditor`。讀寫 JPG／NEF／XMP 依賴本機 `exiftool`（`brew install exiftool`）。

```bash
./scripts/generate-xcodeproj.sh
open WatchGPSBridge.xcodeproj
# scheme：ExifEditorMac
```

功能：

1. 選擇目錄，讀取 JPG、NEF、XMP
2. 依廠牌、攝影參數（可多選）與拍攝牆上時間區間過濾
3. 清單列出符合條件的檔案
4. 將符合條件的檔案改到新時區：同時更新 `OffsetTimeOriginal` 與拍攝牆上時間  
   例：`08:00 GMT+8` → `09:00 GMT+9`  
   若原檔沒有 `OffsetTimeOriginal`，先用指定來源時區解讀（預設系統時區）
5. 若檔名以 `yyyymmdd_hhmiss_` 開頭，寫入後一併改成新的拍攝時間

寫入會改原檔，請先備份。

### 可選：Python CLI（開發／批次）

仍保留 `tools/geotag_photos.py`（支援 `.gpx` 與舊 `.json`）。日常請用 Mac App。

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r tools/requirements.txt
python tools/geotag_photos.py \
  --tracks "$HOME/Library/Mobile Documents/iCloud~com~invisibleworkshop~watchgpsbridge/Documents/Tracks" \
  --photos ~/Pictures/MyTrip \
  --source-tz GMT+8 \
  --target-tz GMT+9 \
  --mode retag \
  --recursive \
  --write
```

## 捷徑自動化

手錶 **無法**可靠用捷徑固定啟動 App。請只自動化手機。

**記錄以手機為準**：必須啟動「精確定位」才會監視手錶並寫入 iCloud；只對手錶開 GPS、手機沒在記錄 → **不會存檔**。

iOS **不提供**「判斷 App 是否還在背景」，時間自動化也**沒有「每小時」**（只有每天／週／月／年）。

### 建議設定（與方圓記帳相同：打開 App）

不要用「打開 URL」做自動化——本 App 有靈動島時，自訂 URL 容易再開一個獨立視窗。

1. **捷徑** → 新增捷徑「維持精確定位」  
   - 動作：**打開 App** → **精確定位**
2. **自動化** → 一天中的時間 → **每天** 多個整點 → 跑上面捷徑（關「執行前詢問」）
3. 若已在記錄中，每次打開會自動檢查訊號並視需要重喚醒手錶

一次性開始：App 內「開始手機記錄」或（可選）`watchgpsbridge://start`  
停止：App 內停止或 `watchgpsbridge://stop`

### 若想找 App 內建動作

捷徑 → 新增動作 → 搜尋 **精確定位** 或 **開始手機記錄**／**檢查並維持手機記錄**（出現在 App 底下，不是「執行 App Intent」這個總稱）。需已安裝並開啟過 App。

行為：

- 尚未開始／已按停止 → `ensure` 會略過寫入  
- 記錄中且近期有點 → 維持  
- App 被關掉或收不到點 → 打開精確定位並重喚醒手錶；失敗 → 通知

## 專案結構

```text
Shared/                 共用模型、GPXCodec
WatchGPSBridge/         iPhone（接收、iCloud 輪轉 GPX、通知、Intent）
WatchGPSBridgeWatch/    Watch Companion
PreciseGeotagMac/       macOS Geotag App（可上架）
ExifEditorMac/          獨立 macOS EXIF 編輯器
tools/geotag_photos.py  可選 CLI
tools/geotag_lib.py     CLI 核心（含 GPX）
project.yml
```

## 可調參數

- 每檔點數：`LocationRecorder.pointsPerFile`（預設 10000）
- GPS 記錄間隔：App 設定（1／3／5／10 秒），同步到手錶
- 斷線門檻：`StaleSignalMonitor.staleThreshold`（預設 60 秒）
- 自動重喚醒間隔：`StaleSignalMonitor.rewakeCooldown`（預設 60 秒）
- 通知：連續 `notifyAfterRewakeAttempts` 次（預設 5，約 5 分鐘）仍無訊號才通知
- 照片匹配容許差：Mac App／`--max-delta-seconds`（預設 300）

## 限制

- 需 GPS 機型 Apple Watch  
- iCloud 需同一 Apple ID，並等到 Mac 同步完成再 geotag  
- 寫入 EXIF 會改原檔，請先備份  
- 本環境無法編譯 iOS；請在 Mac + 實機驗證  

## 授權

供學習與實作參考；請遵守 Apple 定位與健康資料使用規範。
