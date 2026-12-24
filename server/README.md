# Maketto sunucusu

Telefonun kaydettiği RGB + LiDAR + IMU taramasından harita ve ölçülü kat planı çıkarır, bir fotoğrafın haritadaki yerini bulur ve bakılan alanı Gemini ile tasarlar. Yalnızca yerel ağda çalışmak içindir.

## Kurulum
```bash
brew install python@3.14 libusb
cd server
python3.14 -m venv .venv
.venv/bin/pip install -r requirements.txt
```
Yapay zekâ görselleri için `server/.env` dosyasına kendi anahtarını yaz (dosya git'e girmez):
```
GEMINI_API_KEY=...
```

## Çalıştırma
```bash
.venv/bin/python -m maketto_server
```
Ekrandaki adresi ve eşleştirme kodunu uygulamada **Evlerim › bilgisayar simgesi** altına gir. macOS gelen bağlantılara izin isterse onayla. Taramalar `server/data/` içinde durur; uygulamada ev silinince sunucudaki kopyası da silinir (sunucu o sırada açıksa).

## Nasıl çalışır
| Adım | Dosya | Yöntem |
|---|---|---|
| Kalibrasyon, veri okuma | `frames.py` | ARKit iç parametreleri derinlik çözünürlüğüne ölçeklenir; düşük güvenli derinlik atılır; jiroskopla bulanık kareler elenir |
| Ön uç | `features.py`, `registration.py` | ORB + PnP/RANSAC ve noktadan düzleme ICP tek en küçük kareler probleminde birleşir; ARKit pozu başlangıç tahminidir |
| Döngü kapama, arka uç | `slam.py` | Kelime torbası ile aday, PnP ile doğrulama; dayanıklı ağırlıklı poz grafı; yerçekimi kısıtı; telefon konumunu kaybettiyse taramanın sonraki bölümü, döngü kapamalarının çoğunun gösterdiği yere taşınıp öyle en iyilenir |
| TSDF füzyonu | `tsdf.py` | Her ölçüm menziline göre 1/varyans ile ağırlıklanır, 5 m ötesi atılır |
| Kat planı | `plan.py` | RANSAC duvar düzlemleri, dike yakın olanlar 90°'ye; ortak duvar yönü duvar noktalarının dizilişinden düzeltilir; odalar bağlı boş alandan (telefonun durduğu yer de boş sayılır); duvar düzlemi bulunamayan kenar haritadaki yüzeyin kendisinden; mobilya arkasında kalan köşe iki yanındaki duvarın kesişiminden; kapı/pencere derinlik ışınlarının duvardan geçtiği yerlerden (altı da boşsa kapı), kapı genişliği haritadan |
| Relokalizasyon | `relocalize.py` | Anahtar kare eşleme + PnP + ICP, 0–1 güven skoru; fotoğraf haritadaki karelerden büyükse öznitelikler o boyuta küçültülmüş kopyasında aranır; ışınla bakılan duvar, önündeki boşluk, alan maskesi |
| AI tasarım | `design.py` | Sığmayan eşya elenir; Gemini'den fotoğrafın en-boy oranında görsel istenir; çıktısı maskeyle özgün fotoğrafa geri birleştirilir, alan dışı pikseller aynen kalır |

ICP, TSDF ve poz grafı hazır kütüphaneden alınmadı, NumPy/OpenCV ile elle yazıldı: Open3D'nin hazır sürümleri menzile göre ağırlık, ARKit pozunu başlangıç tahmini olarak kullanma ve yerçekimi kısıtı almaz. Open3D (a) bu üç adımı aynı veride kendi sürümleriyle karşılaştırmak (`crosscheck.py`) ve (b) testlerdeki yapay evi ışın izleyerek üretmek için kullanılır; sunucu çalışırken yüklenmez.

Çıplak duvarda eşlenecek öznitelik yoktur. Uygulama bu yüzden önce çevreye bakarak konumu bulur, sonra ARKit bu konumu fotoğraf anına taşır ve LiDAR ile düzeltilir.

### Bilinen sınırlar
- Kapalı kapılar duvar gibi görünür; açıkken taranmalı.
- Tavana kadar uzanan dolap duvar sayılır.
- Mobilyanın arkasında kalıp hiç görülmeyen köşe, iki yanındaki duvarın kesiştiği yere konur (en çok 0,8 m uzaktaysa). Orada gerçekte bir girinti ya da pah varsa plan bunu göstermez.
- Kapı genişliği yapay evlerde gerçeğe 4 cm içinde çıkıyor; gerçek evde henüz ölçülmedi. Kanadı açık duran kapı, kasanın bir kısmını örtüyorsa dar çıkabilir.
- Tavan görünmezse 2,50 m varsayılır (uygulama uyarır). 2,20 m'den alçak bir yüzeyin tavan sayılması için en az 1 m² görülmüş olmalıdır (kapı üstleri tavan sanılmasın diye). Tavan hiç görülmediyse kapının üstündeki duvar da görülmemiştir: köşeye bitişik bir kapıdan oda yandaki odaya taşabilir ve boy dolapları duvar sayılır. Bu yüzden duvarlar tavana kadar gösterilerek taranmalıdır.
- Dike 8°'den yakın duvarlar dik çizilir (rapordaki tasarım kararı). Duvarı gerçekten 2° çarpık yapay odada 5,00 ve 5,14 m'lik karşılıklı iki duvarın ikisi de 5,07 m çıktı.
- Tavanı evin en yüksek tavanından yaklaşık 35 cm'den fazla alçak olan odada (asma tavan) duvar düzlemi aranmaz; kenarlar haritadaki yüzeyden okunur ve boydan boya dolap girinti gibi çıkabilir.
- Ayna, cam ve parlak ekran LiDAR'ı yanıltır; böyle bir yüzey planda pencere ya da kapı gibi görünebilir ve uygulamada elle düzeltilir.
- Çıplak duvarda konum, ARKit'in en son güvenilir konumdan beri taşıdığı tahmine dayanır. ARKit o arada kaydıysa sunucu bunu fark edemez; uzun yürüyüşten sonra önce eşyalı bir yere bakıp konumu tazelemek gerekir.
- Uzun taramada "Harita en iyileniyor" adımı dakikalar sürebilir: poz grafı yoğun matrisle çözülür (1.500 anahtar karede yaklaşık 650 MB'lık matris, çözüm başına ~17 sn, en çok 20 çözüm; ilerleme yüzdesi bu adımda da gösterilir).
- Uygulamadaki "Görselleştir" odanın 3B çiziminden üretir; ölçüye sadakat yalnızca "Bu Alanı Tasarla"da denetlenir.
- Tarama sırasında telefon konumunu kaybederse (arama, ekran kilidi) uygulama uyarır ve kareyi `gap` ile işaretler; sunucu o adımdaki ARKit tahminine güvenmez (işaretli kare elenirse işaret sıradaki kareye geçer). Kopmadan sonraki bölüm, önceki bölümle birbirini doğrulayan en az iki ortak yer (döngü kapama) bulunursa oraya oturtulur; bunun için daha önce taranmış bir yere geri dönülmelidir. Ortak yerlerden biri bile bölümü ARKit'in koyduğu yerde buluyorsa bölüm yerinde bırakılır. Hiç ortak yer yoksa iki bölüm ayrı kalır ve plan yanlış çıkar; gerçek bir ortak yer yokken birbirine benzeyen iki yer aynı yanlış konumu gösterirse bölüm yanlış yere taşınabilir. İşaretsiz, sessiz bir ARKit sıçraması yalnızca ardışık iki kare aynı yeri görüyorsa yakalanır.
- "RoomPlan ile" taranan evde plan Apple'ın, konum ise bizim haritamızın çerçevesindedir; SLAM'in düzelttiği kayma kadar fark konum işaretine yansır. Ayrıca RoomPlan çalışırken LiDAR derinliğinin bize de gelmesi Apple tarafından garanti edilmez: gelmezse kayıt oluşmaz ve "Konumumu Bul" evin "SLAM ile" yeniden taranmasını ister. Konum bulma ve alan tasarımı için "SLAM ile" tarama kullanılmalıdır.
- Varsayılan görsel modeli `gemini-2.5-flash-image` faturalandırması açık bir anahtar ister ve 15 Mart 2027'de kapanacak. Anahtar modeli kullanamıyorsa sunucu bunu söyler; `config.toml` içindeki `image_model` değiştirilir. Canlı Gemini çağrısı bu depoda hiç denenmedi (anahtar yok).

## Değerlendirme (rapor, Tablo 3.2)
```bash
.venv/bin/python evaluate.py tum datasets/rgbd_dataset_freiburg1_desk --every 1   # ATE RMSE; --no-icp, --no-loops
.venv/bin/python evaluate.py sheet data/scans/<ID> olcum.csv            # boş ölçüm formu + numaralı çizim
.venv/bin/python evaluate.py plan data/scans/<ID> olcum.csv             # duvar ve alan hatası
.venv/bin/python evaluate.py relocalize data/scans/<ID>                 # 5 cm / 5°, ICP'li ve ICP'siz
.venv/bin/python evaluate.py design data/scans/<ID>                     # alan dışı değişim (ham model), puan
.venv/bin/python evaluate.py open3d data/scans/<ID>                     # kendi ICP/TSDF/poz grafımız ile Open3D'ninki arasındaki fark
.venv/bin/python evaluate.py synthetic                                  # YAPAY evde hepsi
```
TUM dizileri https://cvg.cit.tum.de/data/datasets/rgbd-dataset/download adresinden iner; klasör adı `freiburg1/2/3` içermelidir. `relocalize` taramanın her sekizinci karesini haritadan ayırır ve sonra haritada arar; referans, o karenin tam SLAM pozudur. Bu bağımsız bir ölçüm sistemi değildir ve bir üst sınırdır (ayrılan karenin hemen öncesi ve sonrası haritadadır, ışık aynıdır); raporda böyle belirtilmelidir. Her fotoğraf iki kez aranır: yöntemin tamamıyla ve derinlik adımı (ICP) kapatılarak (`withoutIcp`); her biri cevabına güvenip güvenmediğine kendi karar verir ve oranlar tüm fotoğraflar üzerindendir. `design` için kullanıcı puanı (1–5) taramanın `designs.csv` dosyasındaki `puan` sütununa yazılır. Birleştirilmiş görselde alan dışı değişim yapım gereği 0'dır (o pikseller özgün fotoğraftan kopyalanır); ölçüm olan sayı ham model çıktısındaki değişimdir. "Alana sığma oranı" görselden ölçülmez: sunucu ölçüsü sığmayan eşyayı önermez, taşan kısım birleştirmede atılır; modelin eşyayı doğru ölçekte çizip çizmediğini kullanıcı puanı gösterir. Uygulamada görünen "kaplanan genişlik" yalnızca bilgi içindir. `synthetic` sonuçları gerçek ev ölçümü yerine kullanılamaz. `open3d` bir doğruluk ölçümü değildir: iki ayrı yazılımın aynı veride aynı sonuca varıp varmadığını gösterir (gerçek taramada doğru cevap bilinmediği için ICP'de haritanın kendi pozları ölçüt alınır).

### Ölçülen sonuçlar: TUM RGB-D (23–24 Aralık 2026)
Gerçek Kinect kayıtları, ATE RMSE (cm). ARKit tahmini kullanılmadan, ölçek düzeltmesi olmadan. Telefondaki hattan iki farkı vardır: derinlik görüntüsü 640×480'den 320×240'a indirilir ve yeni anahtar kare eşiği 5 cm / 4°'dir (telefonda 8 cm / 6°; orada aradaki kareleri ARKit taşır, burada taşıyan yoktur). Başka ayar değiştirilmedi; son sütun aynı ölçümü telefonun eşiğiyle verir (`--move .08 --turn 6`). ORB-SLAM2 sayıları makaleden alındı, burada çalıştırılmadı: Mur-Artal ve Tardós 2017, Tablo III (arXiv 1610.06475), 5 çalıştırmanın ortancası. Bizim hattımız her çalıştırmada aynı sonucu verir.

| Dizi | Maketto, tüm kareler | ORB-SLAM2 (RGB-D) | Maketto, 2 karede bir | ICP'siz | Döngü kapamasız | Maketto, telefon eşiğiyle, tüm kareler |
|---|---|---|---|---|---|---|
| fr1/desk | 1,55 | 1,6 | 1,59 | 1,59 | 4,29 | 1,63 |
| fr3/office | 2,36 | 1,0 | 2,47 | 3,46 | 12,64 | 1,59 |

ICP'siz ve döngü kapamasız sütunları 2 karede bir ölçülmüştür. Yalnızca derinlik görüntüsü 20 ms içinde olan kareler kullanılır (fr1/desk 596/613, fr3/office 2488/2585) ve bunların hepsi takip edildi. Bu sonuçlar SLAM konumunu ölçer; kat planı doğruluğu için gerçek ev ölçümü gerekir.

## Testler
```bash
.venv/bin/python -m pytest
```
Testler internete çıkmaz; Gemini sahte yanıtla sınanır. Ölçüleri bilinen yapay evler taranmış gibi üretilir: iki odalı ev (`synthetic.py`), ortasında durup dönerek taranan oda, L biçimli oda, 45° duvarlı oda, 1,3 m'lik koridora açılan iki oda ve 1,1 m koridorlu, tuvaletli küçük daire (`test_layouts.py`); planın oda sayısı ve duvar boyları 3 cm, kapı genişlikleri 6 cm içinde tutmalıdır. `test_plan.py` planın tek tek adımlarını (L odanın iç köşesi, duvar düzlemi bulunamayan kenar, kapı üstlerinin tavan sanılması) haritaya 0–40° dönük duran evlerde sınar; `test_slam.py` arama gibi bir kesintiyle ikiye bölünen taramanın, ARKit kendini 5 m ötede ve ters dönmüş sansa bile birleştiğini sınar. `test_open3d.py` elle yazılan ICP, TSDF ve poz grafını Open3D'ninkilerle karşılaştırır. Uygulamanın gönderme, plan ve konum kodunu çalışan bir sunucuyla sınamak için:
```bash
.venv/bin/python tests/make_live.py /tmp/live localhost:8000 <KOD>
```
```bash
TEST_RUNNER_MAKETTO_LIVE=/tmp/live xcodebuild test -project ../Maketto.xcodeproj -scheme Maketto -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -only-testing:MakettoTests/LiveServerTests
```
