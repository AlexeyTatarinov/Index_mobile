# Indexator

**Offline semantic search for iPhone: find photos, videos, documents and Gmail messages by meaning, in Russian or English, with every model running on the device.**

Type or say *«собака на пляже»*, *«горы и озеро»*, *«как вернуть налог за квартиру»* or *«резюме»* and Indexator finds the matching photo, the moment in a video, the PDF in iCloud Drive or the email, without sending anything to a server. Nothing leaves the phone except the Gmail sync itself (read-only, directly to Google).

Native Swift / SwiftUI, Core ML, Vision, SQLite. Built and shipped without a Mac: every build is produced by GitHub Actions and sideloaded from Windows.

<p>
<img src="docs/screenshots/2-home.png" width="200" alt="Home screen">
<img src="docs/screenshots/3-search-grid.png" width="200" alt="Photo search grid">
<img src="docs/screenshots/11-video-search.png" width="200" alt="Video search with the matching moment">
<img src="docs/screenshots/8-docs-search.png" width="200" alt="Document search">
</p>
<p>
<img src="docs/screenshots/4-search-cards.png" width="200" alt="Result cards with place names">
<img src="docs/screenshots/6-search-date.png" width="200" alt="Query with a date filter">
<img src="docs/screenshots/10-mail-search.png" width="200" alt="Gmail search">
<img src="docs/screenshots/1-settings-indexing.png" width="200" alt="Background indexing status">
</p>

*Screenshots are taken automatically in the iOS Simulator by CI on sample data.*

## Features

- **Photos.** Search by content (“dog in a blanket”, “sunset at sea”), by text on the photo (OCR), by place (“Valencia”, offline reverse geocoding) and by date (“летом 2024”, “в прошлом месяце”, “собака 2026”).
- **Videos.** Keyframes are embedded with the same image model, so a query finds the video *and the moment* in it; the player opens at that second.
- **Documents.** PDF, Word, Excel, PowerPoint, Pages/Numbers/Keynote, ODT, RTF, HTML, Markdown, CSV and plain text from folders the user picks in Files (iCloud Drive, On My iPhone). Cross-lingual: a Russian query finds an English CV.
- **Gmail.** Read-only sign-in, messages are synced once and then searched locally, offline.
- **One search box** with scopes (everywhere / photos and video / documents / mail), voice input, grid and card layouts.
- **Learns from the user, on the phone only:** “fits / doesn't fit” on a result reorders that query next time; user-defined synonyms (*резюме = CV*); fixes for words dictation keeps mishearing.
- **Background indexing:** new photos are indexed seconds after they appear; the big backfill runs at night on the charger.
- Home-screen widget and shortcuts that open the search directly.

## Architecture

```
 Photos / Videos ──► CLIP image encoder (ViT-B/32, Core ML) ──┐
                 ──► Vision: OCR text, scene labels           │
                 ──► GPS ──► offline GeoNames city table      ├─► SQLite (+FTS5) ──► in-memory
 Files folders  ──► text extraction ──► chunker ──► e5-small ─┤   vectors              brute-force
 Gmail (REST)   ──► MIME parser ─────────────────► e5-small ──┘                        cosine search
 Query ──► parser (dates, places, scope, synonyms) ──► multilingual CLIP text / e5 ──► ranking ──► UI
```

### Models (all on device, converted to Core ML in CI)

| Purpose | Model | Notes |
|---|---|---|
| Photos & video frames | `openai/clip-vit-base-patch32` image tower | runs on GPU / Neural Engine |
| Queries for photos & video | `sentence-transformers/clip-ViT-B-32-multilingual-v1` | Russian queries map straight into CLIP space, no translation step; CPU only |
| Documents & mail | `intfloat/multilingual-e5-small` | int8 weights, CPU + Neural Engine |
| Labels, OCR | Apple Vision (`VNClassifyImageRequest`, `VNRecognizeTextRequest`) | system models |
| Places | GeoNames `cities15000` (CC BY 4.0) | compact offline lookup table |

Text models are deliberately kept off the GPU: dequantizing int8 weights on the GPU doubled peak memory and got the app killed on device. Tokenizer vocabularies are pruned to the tokens that matter for Russian and English, which cut the IPA from ~500 MB to ~390 MB. The SentencePiece and WordPiece tokenizers are implemented in Swift.

### Ranking

Raw CLIP similarity is a poor absolute signal: some photos score high for *any* query. So for each photo the engine precomputes a **baseline**, its mean similarity to a fixed set of neutral captions, and ranks by `similarity − baseline`. If even the best adjusted score is below a threshold (0.03) the app shows *nothing* instead of random photos. Vision labels, OCR text, place names and dates only **boost** candidates; they never replace the visual match. Documents use e5 chunk similarity plus a relevance filter; queries are expanded with built-in and user synonyms.

### Storage and indexing

- SQLite with FTS5 for OCR text; embeddings are also kept as one flat in-memory matrix for fast brute-force cosine search (tens of thousands of items in milliseconds).
- Indexing is incremental and resumable: every pass can be interrupted at any point and continues where it stopped, newest items first. Paused on thermal pressure.
- `BGAppRefreshTask` for short checks during the day, `BGProcessingTask` for the overnight backfill on the charger. Both work with a free Apple ID signature (only `UIBackgroundModes` is needed). A log of every background run is shown in Settings, since background tasks can't be triggered manually without Xcode.

### Gmail

OAuth 2.0 with PKCE through `ASWebAuthenticationSession`, scope `gmail.readonly`, no client secret (iOS client type). The token is stored in the Keychain. The OAuth Client ID is **not** in the source: CI injects it at build time from the repository variable/secret `GMAIL_CLIENT_ID`, and it can also be entered in the app.

## Building without a Mac

The Xcode project is generated from [`project.yml`](project.yml) with [XcodeGen](https://github.com/yonaskolb/XcodeGen). The [workflow](.github/workflows/build.yml) on a `macos-15` runner:

1. downloads the Hugging Face models and converts them to Core ML (`scripts/convert-mclip.py`, `scripts/convert-e5.py`), with caching;
2. builds the offline places table from GeoNames;
3. builds an **unsigned** `Indexator.ipa` (`CODE_SIGNING_ALLOWED=NO`) and uploads it as an artifact;
4. in a second job, runs unit tests, launches the app in the Simulator on sample photos, a sample video, demo documents and demo mail, takes the screenshots above and runs the search-quality check.

The IPA is signed at install time by [Sideloadly](https://sideloadly.io/) with a free Apple ID (re-signed every 7 days).

### Search-quality check in CI

[`scripts/search-eval.json`](scripts/search-eval.json) holds 29 reference queries over the sample data: what must be in the top N, what must not appear, and which queries must return nothing (e.g. *клубника* when there are no strawberries). [`scripts/check-search-eval.py`](scripts/check-search-eval.py) fails the build on any regression, so ranking changes are tested before they reach the phone.

## Project layout

```
Indexator/Sources/
  ML/          Core ML wrappers (CLIP, e5), tokenizers, Vision labels and OCR, vector math
  Photos/      photo library access, photo search engine and ranking
  Video/       keyframe sampling, video index, player
  Documents/   folder access, text extraction (PDF, OOXML via a small ZIP reader…), chunking
  Mail/        Gmail OAuth (PKCE), REST client, MIME parsing, local store
  Index/       SQLite database, query parser (dates, places), offline places
  Search/      result model, intent, synonyms, learning from feedback
  Background/  BGTaskScheduler indexing
  UI/          SwiftUI screens
Indexator/Tests/  unit tests (tokenizers, parsers, ZIP/DOCX extraction, mail, ranking…)
Widget/           home-screen widget
scripts/          model conversion, data fetching, screenshots, search eval
```

## Status

A personal project, built for and tested on an iPhone 16 Pro. Not on the App Store.

---

## По-русски

Indexator ищет по смыслу в фото, видео, документах и почте Gmail прямо на iPhone, без интернета. Запросы можно писать или говорить по-русски. Все модели (мультиязычный CLIP, e5-small) работают на устройстве; наружу уходит только синхронизация почты, напрямую с Google и только на чтение.

### Установка на iPhone с Windows

Один раз:

1. Установи iTunes и iCloud для Windows **с сайта Apple** (версии из Microsoft Store Sideloadly может не увидеть).
2. Установи [Sideloadly](https://sideloadly.io/).
3. На iPhone включи «Настройки → Конфиденциальность и безопасность → Режим разработчика» (iPhone перезагрузится).

Каждый раз, когда выходит новая сборка:

1. Открой вкладку **Actions** в репозитории, выбери последний зелёный запуск «Build unsigned IPA».
2. Внизу в разделе **Artifacts** скачай `Indexator-unsigned-ipa` и распакуй zip. Внутри будет `Indexator.ipa`.
3. Подключи iPhone кабелем, открой Sideloadly, перетащи туда `Indexator.ipa`, введи свой Apple ID и нажми **Start**.
4. При первой установке на iPhone: «Настройки → Основные → VPN и управление устройством», выбери свой Apple ID и нажми «Доверять».

Подпись бесплатного Apple ID живёт **7 дней**. Чтобы продлить, повтори шаг 3 с тем же файлом. Данные приложения при этом сохраняются.

### Фоновая индексация

Индекс обновляется сам, без кнопок:

- пока приложение открыто, новые и удалённые фото попадают в индекс через несколько секунд, папки документов перепроверяются при открытии и каждые 15 минут;
- после сворачивания текущая порция доделывается в те ~30 секунд, которые даёт iOS;
- `BGAppRefreshTask` (`…indexator.refresh`): короткие проверки несколько раз в день, около 20 секунд, небольшими порциями;
- `BGProcessingTask` (`…indexator.index`): большая доиндексация ночью, только на зарядке.

Каждый проход можно прервать в любой момент: сделанное сохраняется, следующий проход продолжает с того же места (новые фото первыми). При перегреве телефона индексация ставится на паузу.

Что важно при установке через Sideloadly с бесплатным Apple ID:

- фоновым задачам не нужны платные entitlements, достаточно `UIBackgroundModes` в Info.plist, поэтому они работают и с бесплатной подписью;
- должно быть включено «Настройки → Основные → Обновление контента» (глобально и для Indexator), а режим энергосбережения выключен;
- если смахнуть приложение из переключателя приложений, iOS не запускает его фоновые задачи до следующего открытия;
- когда через 7 дней истекает подпись, приложение не запускается, а значит и фоновые задачи тоже, до переподписи;
- когда именно запускать, решает iOS по тому, как часто приложение открывают; первые ночные запуски обычно бывают через сутки-двое;
- без Xcode фоновый запуск не вызвать вручную, поэтому в «Настройки → Автообновление → История фоновых запусков» записывается каждый запуск: когда был, что сделал, не прервала ли его iOS.

## License

[GPL-3.0](LICENSE). Model weights are downloaded at build time and keep their own licenses; GeoNames data is CC BY 4.0.
