# Maketto (iOS)

Ev tasarım uygulaması: evi tara, planı düzelt, ölçülü eşya yerleştir, 3D gör, versiyonları sakla.

- **Tarama (F1):** RoomPlan ile oda/ev tarama → `CapturedRoom` kendi taşınabilir `RoomModel`'imize çevrilir.
- **Plan (F2, F3):** ölçülü 2D plan; duvar ve köşe sürükleme, duvar uzunluğunu cm olarak yazma, geri al/yinele.
- **Eşya (F4, F5):** hazır katalog ve kendi eşyaların (ölçü + fotoğraf); duvara yapışma, döndürme, "Sığmıyor" uyarısı.
- **Versiyonlar (F8):** her kayıt yeni bir versiyon; yeni versiyon kopyayla ya da boş odayla başlar.
- **3D (F6):** oda ve ev için SceneKit görünümü, 2D ile aynı ölçülerden üretilir.
- **Gemini render (F7):** 3D görüntüden stil verilmiş görsel. Google AI Studio anahtarı uygulamada girilir ve yalnızca cihazın Anahtar Zinciri'nde saklanır. Görsel ölçüye sadık değildir.

LiDAR'sız cihazda veya simülatörde denemek için ana ekrandaki **Örnek evle deneyin** düğmesini kullan. Milestone durumu: `PLAN.md`.

## Gereksinimler
- Xcode 26.5+ (iOS 17.0 deployment target)
- [XcodeGen](https://github.com/yonwoo9/XcodeGen) (`brew install xcodegen`) — `.xcodeproj` elle düzenlenmez, `project.yml`'den üretilir
- Tarama (F1) için **LiDAR'lı cihaz** (iPhone 12 Pro+/iPad Pro). Simülatörde uygulama açılır ama tarama ekranı "LiDAR gerekli" der.

## Projeyi üret & aç
```bash
xcodegen generate          # project.yml -> Maketto.xcodeproj
open Maketto.xcodeproj
```
Xcode'da hedefi iPhone'una seç, imzalama için kendi Apple ID takımını gir, Run.

## Komut satırından derleme doğrulaması
Tam `xcodebuild` build, iOS platform paketi gerektirir (Xcode > Settings > Components veya `xcodebuild -downloadPlatform iOS`). Onsuz, kaynakları cihaz SDK'sına karşı **type-check** edebilirsin:
```bash
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
swiftc -sdk "$SDK" -target arm64-apple-ios17.0 \
  -swift-version 6 -strict-concurrency=complete \
  -parse-as-library -typecheck $(find Sources -name '*.swift')
```

## Testler
```bash
xcodebuild test -project Maketto.xcodeproj -scheme Maketto \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro'
```
Testler ağa çıkmaz; Gemini istemcisi sahte yanıtla sınanır.

## Mimari notu
`RoomModel` (Codable değer tipleri) tüm katmanların sözleşmesidir; RoomPlan'e bağımlılık yalnızca `Sources/Scanner/RoomModelConverter.swift` + `HomeCaptureViewRepresentable.swift` + `HomeScanner.swift` içinde. Saf geometri (`FloorGeometry`) ve model katmanı cihazsız test edilebilir.
