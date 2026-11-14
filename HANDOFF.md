# Maketto — Proje Devir Notu (Handoff)

Son güncelleme: 14.11.2026

## 1. Proje nedir?

Maketto, iPhone'un RGB kamerası ve LiDAR sensörüyle evi tarayıp ölçülü bir kat planı çıkaran, kullanıcının bu harita üzerindeki konumunu bulan ve seçilen duvar için yapay zekâ destekli tasarım öneren bir mobil uygulamadır. Mobil Programlama dersinin **"RGB-D ve LiDAR ile SLAM"** konulu dönem projesidir.

Kullanıcı akışı:

1. **Tara:** Telefonla evi dolaş; RGB görüntü, LiDAR derinliği ve IMU verisi kaydedilir.
2. **Düzenle:** SLAM'den çıkan 2B kat planını düzelt (köşe sürükle, uzunluk yaz, duvar ekle/sil).
3. **Konumunu bul:** Evin içinde telefonun haritadaki yeri ve bakış yönü bulunur.
4. **Fotoğraf çek:** Bir duvara dönüp fotoğraf çek; uygulama hangi duvara baktığını bilir.
5. **AI tasarım:** Yalnızca o duvar, gerçek ölçüleri korunarak yapay zekâyla yeniden tasarlanır.

## 2. Ders bağlamı

| | |
|---|---|
| **Ders** | Mobil Programlama — Marmara Üniversitesi, Bilgisayar Mühendisliği Yüksek Lisans, 2026–2027 Güz (Dr. Öğr. Üyesi Timur İnan) |
| **Proje konusu** | RGB-D ve LiDAR ile SLAM (hocanın proje listesinden) |
| **Referans çalışma** | Yan vd., *RGB-D SLAM: A Review of Methods and Performance Trade-Offs for Different Requirements*, Sensors 2026, 26(11), 3513. [doi:10.3390/s26113513](https://doi.org/10.3390/s26113513). Tek bir sistem değil, RGB-D SLAM çerçevesini (sensör, ön uç, arka uç, döngü kapama, haritalama, relokalizasyon) anlatan bir derleme. Tam metin Europe PMC'de açık (PMC13258843). |
| **Notlandırma** | Vize %25 (klasik kodlama), Faz-1 + Faz-2 %25, Final %50. Finalin yarısı proje sunumu, yarısı sınav; sınavdan en az 35 almak zorunlu ve sınavda projeyle ilgili soru çıkıyor. |
| **Dersin teknolojisi** | Kotlin, Android Studio, Compose Multiplatform (Android + iOS). Hocanın örnek kodları: [timurinan/MobilProgramlama_2026_2027_YL](https://github.com/timurinan/MobilProgramlama_2026_2027_YL) |

Proje teslim aşamaları:

| Aşama | Ne isteniyor | Ne zaman |
|---|---|---|
| Faz-1 | Gantt şeması ve planlama | 3. hafta — `GANTT.md` hazır |
| Faz-2 | Mock-up, en az 1 Use Case ve 1 Activity diyagramı, ekranlar arası geçişler | Vize öncesi hafta (~09.11.2026) |
| Faz-3 | Çalışan uygulamanın teslimi ve yüz yüze sunumu. Arayüzde 60-30-10 renk kuralı, hizalama ve kullanım kolaylığı puanlanıyor. | Son ders haftası (~28.12.2026) |

Akademik takvim (haber kaynaklarından, üniversitenin sitesinden doğrulanmadı): dersler 28.09.2026 – 03.01.2027, vize 16–22.11.2026, final 04–17.01.2027.

## 3. Planlanan teknik yaklaşım

- **iPhone (istemci):** Tarama verisini toplar (ARKit ile RGB + LiDAR derinlik + IMU), plan düzenleyiciyi ve kamerayı sunar, sonuçları gösterir.
- **Bilgisayar (Python sunucu, aynı ağda):** FastAPI + OpenCV + Open3D. Ağır hesabın tamamı burada.
  - **SLAM:** kalibrasyon → ön uç (ORB + PnP/RANSAC, az dokulu duvarda LiDAR ICP) → arka uç (poz grafı optimizasyonu) → döngü kapama → TSDF füzyonu → düzlem çıkarımı → duvar, kapı, pencere → `RoomModel`.
  - **Relokalizasyon:** Anahtar kare veritabanı + PnP + ICP ile tek kareden poz; ışın izlemeyle bakılan duvar bulunur.
  - **AI tasarım:** Bakılan duvarın poligonu fotoğrafa izdüşürülüp maske çıkarılır; fotoğraf, maske ve ölçüler Gemini görsel düzenleme API'sine gönderilir.
- **Bilerek kapsam dışı:** Cihazda gerçek zamanlı SLAM, sürekli canlı konum takibi, IMU füzyonu, dinamik nesne filtreleme, NeRF/3DGS haritalama.

Gerekçe: Akıştaki hiçbir adım sürekli gerçek zaman gerektirmiyor. Makale de (§4–§5) iç mekân için öznitelik tabanlı yöntem + LiDAR/IMU entegrasyonu öneriyor ve kısıtlı platformlarda doğruluğu gerçek zamanın önüne koyuyor.

## 4. Repo durumu

Mevcut uygulama Swift 6 + SwiftUI ile yazılmış bir iOS uygulamasıdır (iOS 17+, RoomPlan, SceneKit, SwiftData; proje dosyası XcodeGen ile `project.yml`'den üretilir).

| Dal | Son commit | İçerik |
|---|---|---|
| `main` | 21.06.2026 | İlk sürüm: RoomPlan ile tarama, 2D plan, çok odalı tarama, plan düzenleyicinin ilk dilimi |
| `claude/app-ui-ux-redesign-2jujy9` | 07.07.2026 | Harita arayüzü yeniden tasarımı; [ismetaba/Maketto#1](https://github.com/ismetaba/Maketto/pull/1) olarak açık, birleştirilmedi |
| `claude/funny-allen-3hsh1e` | 12.10.2026 | **En güncel uygulama.** PR #1'in üzerine: tüm ev taraması, tam plan düzenleyici (geri al/yinele dahil), gerçek ölçülü eşya kataloğu, 3B maket, sürüm geçmişi, PNG/JSON dışa aktarma, CI ve birim testleri. PR açılmamış, `main`'e alınmamış. |
| `claude/compassionate-dijkstra-3tbaoz` | 18.10.2026 | Kodu `main` ile aynı; `GANTT.md`, `docs/gantt.png` ve bu belge |

Önemli ayrım: Mevcut uygulamada taramayı ve haritalamayı Apple'ın **RoomPlan** çerçevesi yapıyor. Dönem projesinin istediği **kendi SLAM hattı, sunucu, relokalizasyon ve AI tasarım kodu henüz hiçbir dalda yok.** Mevcut `RoomModel`, plan düzenleyici, 2D çizici ve 3B görünüm, SLAM çıktısını göstermek için yeniden kullanılabilir.

## 5. İş-zaman planı (özet)

Ayrıntı ve Gantt şeması: `GANTT.md`.

| İP | İş paketi | Tarih |
|---|---|---|
| İP-1 | Konu belirleme, literatür, Gantt (tamamlandı) | 07.10 – 16.10 |
| İP-2 | Gereksinim analizi ve sistem mimarisi | 19.10 – 23.10 |
| İP-3 | Arayüz tasarımı (mock-up) ve uygulama altyapısı | 26.10 – 06.11 |
| İP-4 | Use Case ve Activity diyagramları | 02.11 – 06.11 |
| İP-5 | RGB-D ve LiDAR veri toplama, sensör kalibrasyonu | 09.11 – 13.11 |
| İP-6 | SLAM ile iç mekân haritalama | 16.11 – 04.12 |
| İP-7 | 2B kat planı çıkarımı ve plan düzenleme | 07.12 – 11.12 |
| İP-8 | Harita üzerinde konum belirleme | 14.12 – 18.12 |
| İP-9 | Yapay zekâ destekli duvar tasarımı | 14.12 – 25.12 |
| İP-10 | Test, değerlendirme ve sunum hazırlığı | 21.12 – 25.12 |

Kilometre taşları: M1 tasarım tamamlandı (06.11), M2 iç mekân haritası hazır (04.12), M3 uygulama tamamlandı (25.12).

Bu belgenin tarihinde plana göre İP-2 – İP-5 bitmiş ve İP-6 (SLAM) başlamak üzere olmalı. Bu repoda 18.10'dan beri commit yok; bu işlerin gerçek durumu buradan görünmüyor.

## 6. Açık kararlar ve riskler

1. **Platform:** Ders Kotlin ve Compose Multiplatform üzerine kurulu, final sınavı da Kotlin; mevcut kod Swift. Hocaya Swift ile yazılmış bir iOS uygulamasının kabul edilip edilmediği sorulmalı.
   - Swift'te devam edilirse mevcut kodun tamamı kullanılır.
   - Compose Multiplatform'a geçilirse arayüz Kotlin'de yeniden yazılır; LiDAR verisi `iosMain` tarafında ARKit'ten alınır (hocanın örneğindeki `expect`/`actual` deseni).
2. **Esas dal:** En güncel kod `funny-allen` dalında ve `main`'e alınmamış. Hangi dalın üzerine devam edileceği netleştirilmeli.
3. **RoomPlan'in rolü:** Kendi SLAM hattımız yazıldıktan sonra RoomPlan taraması, doğruluk karşılaştırması için referans olarak tutulabilir.
4. **Gemini:** API anahtarı ve anahtarı uygulamaya gömmemek için bir sunucu vekili gerekiyor (eski F7 bu yüzden ertelenmişti). Ev fotoğrafları dış servise gideceği için kullanıcı onayı alınmalı.
5. **Takvim:** Faz-2'nin teslim durumu bu repodan görünmüyor. Faz-3 (~28.12) sabit; SLAM için ayrılan süre (3 hafta) dar.

## 7. Kaynaklar

- `GANTT.md` — dönem iş-zaman planı ve Gantt şeması (`docs/gantt.png`)
- `PLAN.md` ve `README.md` — ürünün ilk planı ve uygulama özellikleri (güncel hâlleri `funny-allen` dalında)
- Referans makale: [doi:10.3390/s26113513](https://doi.org/10.3390/s26113513)
- Hocanın ders kodları: [timurinan/MobilProgramlama_2026_2027_YL](https://github.com/timurinan/MobilProgramlama_2026_2027_YL)
- Ders sunumları (1–3. hafta): ders sayfasında
