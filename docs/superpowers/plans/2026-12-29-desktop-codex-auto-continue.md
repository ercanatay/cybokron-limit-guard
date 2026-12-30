# ChatGPT Desktop (Codex) sohbetlerini otomatik devam ettirme: araştırma ve uygulama planı

> **Uygulayacak ajanlar için:** Görevler `- [ ]` kutularıyla izlenir. Önce spike'lar (§3), sonra kod.
> §3'teki karar kapısı geçilmeden M2'ye (kuyrukla teslimat) başlanmaz.

- **Tarih:** 29.12.2026 · **Taban:** `main` 8bdcd02 (v0.1.1) · **Hedef sürüm:** v0.2.0
- **Durum:** Plan ve Q1–Q8 önerileri onaylandı (29.12.2026). M0 bitti: S6, S7, S8 ve S9a geçti.
  Karar: **A planı** (kuyruk + gerekirse wake). M2 başlayabilir. Yayın için S10 şart.
- **Spec:** `docs/design/limit-guard-spec.md` (D1–D34). Bu plan D35–D43'ü önerir (§4.9).
- **Dil:** Plan, istek üzerine Türkçe. Kod, commit ve spec güncellemeleri repo kuralı gereği İngilizce kalır.

**Etiketler:** **[D]** doğrulandı (tarih ve yöntem yazılı) · **[K]** kurulu sürümün kaynak kodundan okundu,
canlı denenmedi · **[V]** varsayım, spike gerekir.

---

## 1. Hedef, kapsam ve yorum

### 1.1 İstek ve yorumum

> "ChatGPT Desktop uygulamasında Codex sekmesinde yarım kalan projeyi saat bittikten sonra devam et deme
> özelliğini ekleyeceğiz. Anladın mı aynı şekilde sohbetini seçebilecek, vs."

| İfade | Yorum |
|---|---|
| "yarım kalan proje" | Son turu `usage_limit_exceeded` ile biten Codex sohbeti. Başka hatalar ve kullanıcının durdurduğu turlar kapsam dışı. |
| "saat bittikten sonra" | Limit penceresi (5 saatlik ya da haftalık) sıfırlanıp sunucu `ordinaryUsageAllowed: true` dediğinde. Yalnız saate bakılmaz. |
| "devam et deme" | Sohbetin dilindeki devam metni ("devam et" / "continue"), mevcut ayarlardaki tabloyla. |
| "aynı şekilde sohbetini seçebilecek" | Terminal sekmelerindeki tik kutusunun aynısı, masaüstü sohbetleri için. |
| "vs." | Aynı güvenceler: geri sayım, iptal, duraklatma, döngü koruması, teslimat doğrulaması, "Şimdi devam et". |

Yorum yanlışsa §9'daki Q1 yanıtı planı değiştirir.

### 1.2 Hedefler

1. **Özellik 1:** Korunan masaüstü sohbeti limitle durursa, limit açılınca devam mesajını tam bir kez ve doğru sohbete göndermek.
2. **Özellik 2:** Masaüstü sohbetlerini ad, proje klasörü, son etkinlik ve durumla listelemek; kullanıcı tikler. Varsayılan: hiçbiri korunmaz.
3. Tiksiz ama limitte duran sohbette "Bekliyor (korunmuyor)" ve "Şimdi devam et".
4. Terminal davranışını değiştirmemek.

### 1.3 Kapsam dışı

- Ekran okuma, Erişilebilirlik (AX) tıklaması, sentetik klavye/fare. **Yasak.**
- `~/.codex` içine doğrudan yazma, `auth.json` okuma, `account/rateLimitResetCredit/consume` çağrısı.
- ChatGPT'nin Codex dışı sohbetleri, Codex Cloud görevleri, uzak/SSH/WSL host'ları.
- Alt ajan sohbetleri (D34), arşivlenmiş sohbetler, onay bekleyen turlar.
- Model, efor, onay politikası veya sandbox'ı değiştirme (D27).

---

## 2. Bulgular

Ortam: ChatGPT.app 26.1215.41732 (build 45005, bundle id `com.openai.codex`), gömülü `codex-cli 0.179.0-alpha.5.1`.
"Etiket" = `openai/codex` deposunda aynı sürümün `rust-v0.179.0-alpha.5.1` etiketi.

### 2.1 Doğrulananlar

| # | Bulgu | Kanıt (29.12.2026) |
|---|---|---|
| B1 | **[D]** Masaüstü uygulaması kendi özel stdio `codex app-server` sürecini çalıştırıyor; tty'si yok. | `ps`, süreç ağacı |
| B2 | **[D]** Paylaşılan daemon'a bağlı değil. Bugünkü yol (`codex app-server proxy`) bu sohbetleri göremez. | Kontrol soketi yok; süreç argümanları |
| B3 | **[D]** Sohbetler aynı `state_5.sqlite` ve rollout dosyalarında. Ayırt edici alan `originator`: `Codex Desktop` (Codex kipinde açılan yeni sohbette de bu görüldü) veya `codex_work_desktop`. Satırda NULL ise `session_meta.originator`. `source` ayırt etmez. | `sqlite3 'file:…?mode=ro'`, rollout ilk satırı |
| B4 | **[D]** Limit duruşu CLI ile aynı: `task_complete.error.codex_error_info == "usage_limit_exceeded"`. | Rollout taraması; örnekler 0.163 ve 0.164 sürümlerinden |
| B5 | **[D]** Masaüstü kullanıcı mesajlarında `client_id` yazılıyor; mevcut `DeliveryConfirmer` mantığı uygulanabilir. | Rollout, 0.163 / 0.164 / 0.174 |
| B6 | **[D]** `threads.name` kısa sohbet adı. `title` çoğunlukla ilk mesajın kendisi, **gösterilmemeli**. | DB, uzunluk ve eşitlik sayımı (içerik okunmadan) |
| B7 | **[D]** Eski rollout'lar yaklaşık 7 gün sonra `.jsonl.zst` oluyor, DB yolu `.jsonl` kalıyor. `RolloutReader` dosyayı bulamaz, sohbet listeden düşer. | Dosya zaman damgaları |
| B8 | **[K]** Aynı sohbeti iki süreç yazamaz ("already has an active writer"); masaüstünde "This is open in another app" görünür. | Etiket kaynağı, uygulama paketi metinleri |

### 2.2 Teslimat için belirleyici bulgular

Codex'in kalıcı, sohbet başına mesaj kuyruğu var: `thread/queue/add | list | delete | start` (deneysel API,
`capabilities.experimentalApi: true` ister). Kuyruk süreçler arasında ortak bir SQLite dosyasında durur.

| # | Bulgu | Kanıt |
|---|---|---|
| B9 | **[K]** Her app-server kuyruğu **10 saniyede bir** başka süreçlerin değişikliği için yokluyor ve kendisinde *yüklü* sohbetin öğesini başlatıyor. Yani bizim eklediğimiz öğeyi masaüstünün kendi süreci çalıştırır. | Etiket: `ext/queue/src/service.rs`, `watch_external_messages`; ilgili log metinleri kurulu ikilide de var |
| B10 | **[K]** Hatayla biten tur (`Errored`, limit dahil) kuyruğu **durdurmaz**. Kullanıcının kestiği tur (`Interrupted`) durdurur. | Aynı dosya; `agent/status.rs`; test `interrupted_turns_pause_queued_messages_but_failed_turns_drain_them` |
| B11 | **[K]** Yüklü olmayan sohbete öğe eklenebilir; sohbet yüklendiğinde başlatılır. | Test `cold_thread_resume_dispatches_a_persisted_queued_submission` |
| B12 | **[K]** ChatGPT ekranda olmayan sohbeti 3 saat (ya da 10'dan fazla böyle sohbet olana dek) yüklü tutuyor; sunucunun 60 sn'lik boşaltma süresi ondan sonra başlıyor. 5 saatlik veya haftalık beklemede "yüklü değil" durumu yine olağan. | `app-server-host.js` (`ttlMs: 108e5`), `thread_unload_delay_secs` |
| B13 | **[K]** `codex://threads/wake/<uuid>`: kuyruk boş değilse sohbeti yükler; pencere açmadan çalışacak biçimde yazılmış. | `app.asar` statik okuma |
| B14 | **[K]** `thread/queue/add` arşivli, geçici ve alt ajan sohbetlerini reddeder; `clientUserMessageId` zorunludur. | `thread_queue_processor.rs`, 0.179 JSON şeması |
| B15 | **[K]** Kuyrukta `clientUserMessageId` için **tekillik kısıtı yok**: iki kez eklenen mesaj iki kez gider. | `state/src/runtime/queued_items.rs` |
| B16 | **[K]** `thread/queue/delete` `deleted: true/false` döner. Alınmayan mesaj geri çekilebilir. Terminal yolunda bu güvence yok. | Aynı kaynak, şema |
| B17 | **[K]** Kuyruktan başlayan tur yalnız mesajı taşır; model, onay ve sandbox için override göndermez. | `dispatch_if_idle` |

### 2.3 Dış sinyaller

- openai/codex **#65710** (açık): kota sonrası otomatik devam isteği. Yorumlarda dal/worktree değişmişse kör devamın riskli olduğu yazıyor.
- openai/codex **#60318**: macOS'ta limit dolunca kuyruktaki mesajlar arka arkaya gönderiliyor. B10 ile uyumlu.
  **Sonuç: kapı açılmadan kuyruğa asla öğe eklenmez.**
- openai/codex **#67499**: `/goal`'un limit sonrası ücretli krediyi yakan döngüsü. Döngü koruması masaüstünde de zorunlu.
- Uygulamada elle basılan, sunucu bayrağına bağlı bir "Continue" akışı var. Otomatik olanı pakette bulunmadı.
  OpenAI eklerse çift devam riski doğar (§8, R3).

### 2.4 Riskli varsayımlar

| # | Varsayım | Yanlışsa | Spike |
|---|---|---|---|
| V1 | Masaüstü süreci, bizim eklediğimiz öğeyi canlıda da 10–20 sn içinde alır. | Wake zorunlu olur ya da B planı | S7 |
| V2 | Wake bağlantısı yüklü olmayan sohbeti odak çalmadan yükler ve öğe çalışır. | Yalnız açık sohbetler desteklenir | S8 |
| V3 | Mesaj ve tur sohbet görünümünde normal görünür; `client_id` bizimkidir. | Doğrulama yeniden tasarlanır | S7 |
| V4 | Onay/sandbox/model ayarı, uzun süre kapalı kalmış sohbette de korunur. | Yalnız yüklü sohbete gönderilir | S8 |
| V5 | Salt-okuma çağrıları ve `queue/add` bizim süreçte sohbeti yüklemez, yazar kilidi almaz. | Ayrı kısa ömürlü süreç de yetmez, B planı | S6 |
| V6 | Gerçek limit hatasından sonra zincir uçtan uca çalışır. | B planı | S10 |

---

## 3. Spike'lar ve karar kapısı

**Kurallar:** Sahibi başında olur ve gönderim içeren her spike'ı (S7–S10) önce onaylar. Yalnız bu iş için açılan,
boş bir deneme klasöründeki **atılabilir sohbet** kullanılır. Metin zararsızdır ("Reply with OK only").
Sonuçlar içerik ve hesap bilgisi olmadan `docs/design/limit-guard-spike.md`'ye S6–S11 olarak yazılır.

| Spike | Amaç ve yöntem | Başarı ölçütü |
|---|---|---|
| **S6** Salt okuma | ChatGPT paketindeki `codex app-server`'a `experimentalApi: true` ile bağlan. Atılabilir sohbette `thread/queue/list`; önce sohbet açıkken, sonra kapalıyken. | Boş liste döner; masaüstünde uyarı çıkmaz; `lsof` ile bizim süreçte yazar kilidi görülmez. |
| **S7** Açık sohbet | Sohbet ekranda ve boşta. `queue/add`, wake **yok**, 30 sn bekle. 5 tekrar. | 5/5 en çok 20 sn'de başlar; mesaj ekranda görünür; rollout'ta `client_id` eşleşir; tur sayısı tam 5. |
| **S8** Yüklü olmayan sohbet | Önce Yeni sohbet ekranına geç (ChatGPT son ekranı geri yüklüyor), sonra ChatGPT'yi kapatıp aç, deneme sohbetini açma (2 dk beklemek yetmiyor, B12). Yüklü olmadığını kilitten doğrula. `queue/add`, 20 sn bekle, alınmadıysa wake bağlantısını `activates = false` ile aç. Başka uygulama öndeyken 2 tekrar (her biri yeniden başlatma ister). | 2/2 başlar; ön plandaki uygulama değişmez; model, onay ve sandbox `turn_context`'te öncekiyle aynı. |
| **S9** Geri çekme ve kapalı uygulama | (a) ChatGPT kapalı: `add` → `delete` → aç. (b) ChatGPT kapalı: `add` → wake. (c) `add` sonrası hemen kullanıcı mesajı. | (a) `deleted: true` ve hiçbir tur başlamaz. (b) ve (c)'deki gerçek davranış kaydedilir. |
| **S10** Gerçek limit | İlk doğal limit duruşunda atılabilir sohbet limitle bitsin. Kapı açılınca S7/S8 akışı elle. Limit bilerek doldurulmaz. | Tek devam mesajı, tek tur, `client_id` eşleşir. |
| **S11** Sıkıştırılmış rollout | `.jsonl.zst` olmuş sohbette `thread/turns/list` son turun hatasını veriyor mu? Yalnız okuma. | Limit hatası okunur ve kilit alınmaz. Olmazsa B7 için "elle devam et" kalır. |

### Karar kapısı

| Sonuç | Karar |
|---|---|
| S6, S7, S8, S9a geçti | **A planı:** kuyruk + gerekirse wake. S10, yayın kapısıdır. |
| S7 geçti, S8 kaldı | **A′:** otomatik devam yalnız ChatGPT'de açık (yüklü) sohbetlerde. Öğe 120 sn'de alınmazsa geri çekilir, bildirim gelir. |
| S6, S7 veya S9a kaldı ya da S9a ölçülemedi | **B planı:** izle, bildir, "Sohbeti aç". Mesajı kullanıcı gönderir. |

### B planı

Seçim listesi, limit takibi ve kapı aynen çalışır. Limit açılınca bildirim gelir: "Limit açıldı, sohbetin seni bekliyor".
**Sohbeti aç** düğmesi `codex://threads/<id>` ile doğru sohbeti açar. M1 tam olarak budur; spike'lar başarısız olsa da
Özellik 2 ve yarı otomatik Özellik 1 yayımlanabilir.

### Elenen yollar

| Yol | Neden elendi |
|---|---|
| Ayrı süreçte `thread/resume` + `turn/start` | Yazar kilidi çakışır (B8), masaüstünde sohbet "başka uygulamada açık" olur. |
| Paylaşılan daemon / `app-server proxy` | Masaüstü ona bağlı değil (B2). |
| `codex queue --thread … --message …` | Resmi ve aynı kuyruğu kullanır, fakat `clientUserMessageId` verilemez; doğrulama zayıflar. Deneysel API kapanırsa **yedek aday**. |
| Uygulamanın iç araç soketi | Belgesiz ve özel. |
| Heartbeat otomasyonu dosyası yazmak | `~/.codex`'e yazmak yasak. |
| AX / sentetik girdi | Ürün kuralı. |

---

## 4. Mimari

### 4.1 Akış

```
SessionScanner ──► Engine (aynı kapı, aynı politika, aynı döngü koruması)
                      │
                      ├─ terminal hedefi ► AppServerDelivery (daemon, turn/start)   ← değişmez
                      └─ masaüstü hedefi ► DesktopQueueDelivery
                                             1 queue/list boş mu?
                                             2 queue/add (clientUserMessageId)
                                             3 20 sn'de alınmadıysa wake (1 kez)
                                             4 120 sn'de alınmadıysa queue/delete
                      ▼
              rollout'ta client_id ► onaylandı
```

### 4.2 Hedef soyutlaması

```swift
public enum SessionHost: String, Codable, Sendable { case terminal, desktop }

public enum GuardTarget: Hashable, Sendable {
    case terminal(TabRef)            // kimlik: tty + pid + başlangıç zamanı
    case desktop(threadId: String)   // kimlik: sohbetin kendisi
}
```

- Tam bir "host adapter" çerçevesi **kurulmuyor**. Phase 2 (iTerm2 vb.) gerçek ihtiyacı gösterince genişletilir.
- `SessionState.host` eklenir; `originator`'dan tek yerde türetilir.
- `Engine.Countdown.tab` → `target`. `send`, `fire`, `skip` ve `note` hedef alır. Etkinlik kaydında masaüstü için `tab` alanına `"ChatGPT"` yazılır.
- Masaüstünde sohbet↔sekme eşlemesi yok: `threadId` zaten kesin adres. "Belirsiz" durumu oluşmaz.

### 4.3 Kalıcı durum (geriye uyumlu)

`schemaVersion` **1 kalır**; yeni alanlar `decodeIfPresent` ile okunur.

| Dosya | Yeni alan | Varsayılan |
|---|---|---|
| `AppState` | `guardedDesktopThreads: [GuardedDesktopThread {threadId, addedAt}]` | `[]` |
| `AppState` | `untickedDesktopThreads: Set<String>` | `[]` |
| `PendingDelivery` | `host: SessionHost?`, `queuedSubmissionId: String?`, `wokenAt: Date?` | `nil` (= terminal) |
| `Settings` | `desktopMode: automatic / notifyOnly / off` | A planında `automatic`, B planında `notifyOnly` |
| `Settings` | `guardNewDesktopThreadsAutomatically: Bool` | `false` |
| `Settings` | `guardNewDesktopThreadsSince: Date?` | `nil`; anahtar açılınca yazılır |

- Bilinmeyen `desktopMode` değeri `off` çözülür (güvenli taraf).
- **Koruma ömrü:** Uygulama veya Mac yeniden başlasa da kalır. Sohbet arşivlenir, silinir ya da 30 gün hareketsiz kalırsa düşer.
  Yalnız **başarılı** bir DB okumasında budanır; bugünkü `scan` hatada `[]` döndüğü için bu ayrım eklenmeli.
- v0.1.x'e dönülürse eski sürüm yeni alanları yok sayar ve ilk kayıtta siler. Tikler kaybolur, başka zarar olmaz.

### 4.4 Tespit

- `ThreadIndex`: `name`, `thread_source`, `created_at` sütunları **yalnız varsa** seçilir (`PRAGMA table_info`).
  Yoksa eksik sütun tüm sorguyu, dolayısıyla Terminal korumasını da bozar.
- `SessionScanner`: `codex_work_desktop` ve `Codex Desktop` için `host = .desktop`. Alt ajan ve arşiv filtreleri aynı.
- **Maliyet:** Tarama 30 sn'de bir çalışır. Rollout kuyruğu (yol, boyut, mtime) anahtarıyla önbelleğe alınır.
- **B7:** `.jsonl` yok ama `.jsonl.zst` varsa korunan sohbet sessizce düşmez; S11 geçmediyse "Elle devam edin" gösterilir.
- **Ad:** `name` → yoksa klasör adı. `title` hiçbir zaman gösterilmez. Tek satır, en çok 60 karakter.

`Engine.sessions` artık masaüstünü de içereceği için şu tüketiciler ayrıca ele alınmalı:

| Tüketici | Gereken |
|---|---|
| `ResetPolicy.decideAuto(sessions:)` | **Yalnız terminal oturumları.** Yoksa masaüstü kullanımı otomatik sıfırlama kredisi harcatmaya başlar (bkz. Q6). |
| `trackSessions` → `limitReached` bildirimi | Masaüstünde yalnız korunan sohbetler; yoksa bildirim yağar. |
| `scheduleNextRead`, `updateKeepAwake` | Yalnız terminal + korunan masaüstü. |
| `noteUnmapped`, `TabMatcher`, `SessionsPresentation` | Terminal'e özel kalır; test ile sabitlenir. |
| `PopoverStatus` | "Açık Codex sekmesi yok" durumu masaüstü korumasını da saymalı. |

### 4.5 Teslimat: `DesktopQueueDelivery`

Bağlantı: **her zaman ChatGPT paketindeki** `codex app-server` (stdio). Yol override'ı kullanılmaz; böylece kuyruk
veritabanı sürümü masaüstüyle aynı olur. Süreç gönderim için açılır, iş bitince kapanır.
`AppServerClient`'a `experimentalApi: Bool = false` parametresi eklenir; mevcut istemciler aynı el sıkışmayı yapmaya devam eder.

**Ön koşullar** (hepsi sağlanmalı):

1. `ContinuePolicy` "gönder" dedi ve 30 sn'den taze okumada `ordinaryUsageAllowed == true`.
2. ChatGPT çalışıyor (`NSRunningApplication`, `com.openai.codex`).
3. Son duruş hâlâ aynı tur ve sonrasında kullanıcı etkinliği yok.
4. Çalışma klasörü (`cwd`) hâlâ var.
5. `thread/queue/list` **boş**. Doluysa kullanıcının kendi mesajı sırada demektir; ekleme yapılmaz.

**Gönderim sırası:**

| An | Adım | Sonuç |
|---|---|---|
| t0 | `PendingDelivery` diske yazılır. Yazılamazsa gönderilmez (D24). | |
| t0 | `queue/add {threadId, input, clientUserMessageId}`; başka alan yok (D27). | Dönen `id` kaydedilir. |
| +20 sn | Öğe hâlâ kuyruktaysa wake bağlantısı, **bir kez**. | |
| +120 sn | Öğe hâlâ kuyruktaysa `queue/delete`. | `true`: gönderilmedi. `false`: masaüstü almış, onay beklenir. |
| her tarama | Rollout'ta `client_id` görülürse onaylandı. | |

**Kenar durumlar:**

- **`add` zaman aşımı:** Sonuç bilinmiyor. Yeniden eklemeden önce `queue/list` ve rollout'ta aynı `clientUserMessageId` aranır (B15).
- **Silme yarışı:** Tur başlatma ve kuyruktan silme atomik değil. `deleted: true` geldikten sonra bir tarama daha beklenir; `client_id` göründüyse "gönderildi" sayılır.
- **Kullanıcı araya girdi:** Öğe kuyruktayken sohbette bizim olmayan etkinlik görülürse öğe hemen silinir.
- **Uygulama kapandı/çöktü:** `bootstrap`, masaüstü bekleyenleri için kuyruğa bakar ve 120 sn'yi geçen öğeyi siler. Unutulan mesaj günler sonra gitmez.
- **İptal:** Geri sayımda bugünkü gibi. Öğe kuyruktayken de çalışır (`delete`); masaüstü almışsa "iptal için geç".
- **Desteklenmeyen sürüm:** `queue/list` "method not found" veya deneysel API hatası verirse o oturumda masaüstü modu "yalnız haber ver"e düşer.

### 4.6 ChatGPT kapalıysa

Varsayılan öneri: uygulama kendiliğinden açılmaz. Geri sayım başlamaz, bir kez bildirim gelir, sohbet "ChatGPT kapalı"
durumunda bekler. Kullanıcı açınca normal akış devam eder. Yaş sınırı aynen geçerli (24 saat; haftalıkta sıfırlama + 1 saat).

### 4.7 Döngü koruması ve çoklu sohbet

- `LoopRecord` zaten `threadId` ile tutuluyor: art arda en çok 3 devam, 2 dk ara, 3 kısa turda dur.
- Geri çekilen (`deleted: true`) gönderim de sayılır. Basit ve temkinli.
- Birden çok sohbet beklerse **sırayla** gönderilir; bugünkü tek geri sayım kuralı korunur ve her gönderimden önce kapı yeniden okunur.
- **Aynı klasörde iki sohbet:** Aynı `cwd`'de başka bir korunan sohbet çalışıyorsa ikincisi onun bitmesini bekler.
  Aynı dosyaları iki ajanın birden değiştirmesi önlenir.
- **Dal/worktree değişimi:** v0.2.0'da yalnız klasörün varlığı denetlenir (#65710). Dal karşılaştırması sonraya bırakıldı.

### 4.8 Engine arayüzü

```swift
@Published public private(set) var desktopThreads: [EngineDesktopThread]
public func setDesktopGuarded(_ threadId: String, _ on: Bool)

public protocol DesktopDelivery: ContinueDelivery {
    func queueState(threadId: String, clientMessageId: UUID) async throws -> DesktopQueueState // queued(id) / notQueued
    func withdraw(threadId: String, queuedSubmissionId: String) async throws -> Bool
}
// EngineEnvironment
func desktopApp() async -> DesktopAppStatus   // notInstalled / notRunning / running
func wakeDesktopThread(_ threadId: String) async
func openDesktopThread(_ threadId: String) async
```

`deliverAutomatically` ve `runContinueNow` içindeki daemon denetimi (`loadedCwds`) yalnız terminal hedefinde çalışır.
`continueNow(threadId:)` imzası değişmez. `EngineHost.onSendAgain` yalnız `engine.tabs`'a bakıyor, `desktopThreads` eklenmeli.

### 4.9 Önerilen kararlar

| # | Karar |
|---|---|
| D35 | Masaüstü teslimatı Codex kuyruğuyla yapılır; UI otomasyonu yok. |
| D36 | Koruma kimliği `threadId`; yeniden başlatmada kalır. Varsayılan: hiçbiri korunmaz. |
| D37 | Kapı açılmadan kuyruğa öğe eklenmez; alınmayan öğe 120 sn'de geri çekilir. |
| D38 | Kuyrukta kullanıcının mesajı varsa ekleme yapılmaz. |
| D39 | ChatGPT kapalıysa açılmaz; haber verilir ve beklenir. |
| D40 | Otomatik kredi harcaması masaüstü etkinliğini saymaz. |
| D41 | Sohbet adı `threads.name`'den gelir; ilk mesaj gösterilmez. |
| D42 | Kuyruk desteği yoksa "yalnız haber ver"e düşülür. |
| D43 | Aynı klasördeki korunan sohbetler sırayla devam eder. |

---

## 5. Arayüz ve metinler

### 5.1 Popover

"Codex oturumları" iki alt başlığa ayrılır: **Terminal** (bugünkü satırlar) ve **ChatGPT masaüstü**.

```
ChatGPT masaüstü
☑ Ödeme ekranı yenileme                    Korunuyor
   ~/Projects/shop · 12 dk önce
   Limit bekleniyor. Kendiliğinden devam edecek.
☐ API testleri                             Bekliyor
   ~/Projects/api · 1 sa önce
   Bekliyor (korunmuyor)            [Şimdi devam et]
Tüm sohbetler…
```

- Popover'da: korunanlar, limitte bekleyenler ve son 5 sohbet. **Tüm sohbetler…** son 8 günü arama kutusuyla açar.
- Projesiz sohbette klasör yerine "Projesiz" yazar. Satır menüsünde "Sohbeti aç".
- Durumlar mevcut `SessionRow.State` ile aynı; ek olarak `appClosed` ve `manualOnly`. `ambiguous` kullanılmaz.
- "Şimdi devam et" kapı kapalıyken bugünkü gibi pasif.
- `desktopMode == off` veya ChatGPT kurulu değilse bölüm hiç görünmez.

### 5.2 Ayarlar → Devam

- **ChatGPT masaüstü sohbetleri:** Otomatik devam et / Yalnız haber ver / Kapalı.
- **Yeni sohbetleri otomatik koru:** kapalı. Yalnız anahtar açıldıktan sonra oluşturulan ve `thread_source == user` olan sohbetler; elle kaldırılan tik kalıcıdır.

### 5.3 Yeni L10n anahtarları

Türkçe sütun taslaktır; uygulamada `haiku-headless` ile üretilip ana ajan tarafından gözden geçirilir.

| Anahtar | en | tr |
|---|---|---|
| `popover.sessions.section.terminal` | Terminal | Terminal |
| `popover.sessions.section.desktop` | ChatGPT desktop | ChatGPT masaüstü |
| `popover.desktop.empty` | No recent Codex chat in the ChatGPT app. | ChatGPT uygulamasında yakın zamanda Codex sohbeti yok. |
| `popover.desktop.guardHelp` | Ticked chats are continued automatically after the limit resets. | İşaretli sohbetler, limit sıfırlanınca otomatik olarak devam ettirilir. |
| `popover.desktop.noProject` | No project | Projesiz |
| `popover.desktop.showAll` | All chats… | Tüm sohbetler… |
| `popover.desktop.search` | Search chats | Sohbet ara |
| `popover.desktop.open` | Open chat | Sohbeti aç |
| `popover.desktop.appClosed` | ChatGPT is closed. Continues after you open it. | ChatGPT kapalı. Açtığınızda devam eder. |
| `popover.desktop.manualOnly` | Continue this chat by hand. | Bu sohbeti elle devam ettirin. |
| `popover.desktop.notifyOnly` | You'll be told when the limit is back. | Limit açılınca size haber verilir. |
| `settings.continue.desktop.mode` | ChatGPT desktop chats | ChatGPT masaüstü sohbetleri |
| `settings.continue.desktop.automatic` | Continue automatically | Otomatik devam et |
| `settings.continue.desktop.notifyOnly` | Only notify me | Yalnız haber ver |
| `settings.continue.desktop.off` | Off | Kapalı |
| `settings.continue.desktop.guardNew` | Guard new chats automatically | Yeni sohbetleri otomatik koru |
| `settings.continue.desktop.guardNewHelp` | Off: you choose which chats to guard from the menu. | Kapalıyken hangi sohbetlerin korunacağını menüden siz seçersiniz. |
| `engine.skip.desktopQueueBusy` | This chat already has queued messages, so nothing was sent. | Bu sohbette sırada bekleyen mesaj var, bu yüzden bir şey gönderilmedi. |
| `engine.skip.desktopNotPickedUp` | ChatGPT didn't pick up the message, so it was withdrawn. | ChatGPT mesajı almadı, mesaj geri çekildi. |
| `engine.skip.desktopFolderMissing` | The chat's project folder no longer exists. | Sohbetin proje klasörü artık yok. |
| `engine.skip.desktopUnsupported` | This ChatGPT version can't be continued automatically. | Bu ChatGPT sürümü otomatik devam ettirilemiyor. |
| `notify.desktopReady.title` | Your limit is back | Limitiniz açıldı |
| `notify.desktopReady.body` | A ChatGPT chat is waiting. Open it to continue. | Bir ChatGPT sohbeti bekliyor. Devam etmek için açın. |
| `notify.desktopClosed.title` | ChatGPT is closed | ChatGPT kapalı |
| `notify.desktopClosed.body` | Open ChatGPT and the guarded chat continues. | ChatGPT'yi açın, korunan sohbet devam etsin. |
| `diagnostics.desktop.title` | ChatGPT desktop chats | ChatGPT masaüstü sohbetleri |

---

## 6. Görevler

**Kademe:** ağır = `kodlayici-agir`, standart = `kodlayici`, hafif = `kodlayici-hafif`, mini = `kodlayici-mini`.
**Efor** (S/M/L) kapsam büyüklüğüdür, takvim süresi değildir. Her görev `scripts/test.sh` yeşilken biter.
Testlerde gerçek Codex süreci çalışmaz; `FakeAppServer`, sahte saat ve sahte ortam kullanılır.

### M0: Spike'lar (S6–S9)

- [x] **T0** (M, ağır, sahibiyle): S6–S9'u uygula, sonuçları `limit-guard-spike.md`'ye yaz, karar kapısını işlet.
  *Kabul:* A, A′ veya B kararı ve D35–D43 spec'te.
  - [x] S6, saklanan sohbetlerde (29.12.2026): boş liste döndü, sohbet yüklenmedi, kilit alınmadı.
  - [x] S6, masaüstü sohbeti açıkken. Kapalı hâli S8 ile birlikte bakılacak.
  - [x] S7 (12:41–12:43): 5/5, wake olmadan 3,0–9,6 sn'de tek tur; `client_id` eşleşti, ayarlar aynı kaldı.
  - [x] S9a (14:46, codex 0.180): ChatGPT kapalıyken eklenen öğe geri çekildi, açılışta tur başlamadı.
  - [x] S8, 1. tekrar (14:47): 20 sn'de alınmadı, wake'ten 0,8 sn sonra tek tur başladı, Terminal önde kaldı.
  - [x] S9a ve S8, 2. tekrar (17:11): aynı sonuç; wake'ten 0,8 sn sonra tek tur, odak değişmedi.
  - [x] S7'nin 0.180.0-alpha.5.1 üzerinde tekrarı (14:49): 6,7 sn, tek tur.
  - [ ] S9c: öğe kuyruktayken kullanıcının yazması. Kapıyı etkilemez, T9 testleri kapsar. (S9b, D39 nedeniyle gereksiz.)
  - [x] S11, kısmen: `thread/turns/list` limit duruşunu veriyor ve `.jsonl.zst` okunuyor; ikisi bir arada görülmedi.
  - [x] D35–D43 spec'te.
  - [x] **Karar: A.** S10, yayın kapısı olarak kalıyor.

### M1: Görme, seçme, haber verme (spike sonucundan bağımsız)

- [x] **T1 İndeks ve tarama** (M, standart): `ThreadIndex.swift`, `SessionScanner.swift`, `SessionState.swift`, `RolloutReader.swift`
  - *Kabul:* Masaüstü sohbetleri `host == .desktop` gelir; Terminal sonuçları birebir aynı; DB hatası "boş liste"den ayrılır.
  - *Testler:* `desktopOriginatorsAreScannedAsDesktop`, `nullOriginatorFallsBackToSessionMeta`, `missingNameColumnStillScansTerminal`,
    `desktopSubagentAndArchivedAreExcluded`, `firstMessageTitleIsNeverUsedAsName`, `compressedRolloutIsReportedNotDropped`, `unchangedRolloutIsNotReadAgain`
- [x] **T2 Durum ve ayarlar** (S, hafif): `AppState.swift`, `Settings.swift`, `SettingsLimits.swift`
  - *Testler:* `stateFromV011DecodesWithoutDesktopFields`, `unknownDesktopModeDecodesToOff`, `desktopGuardsSurviveRoundTrip`, `newChatGuardingIsOffByDefault`
- [x] **T3 Engine: hedef soyutlaması ve seçim** (L, ağır): `Engine.swift`, `EngineTypes.swift`, `Delivery.swift`
  - Önce davranış değiştirmeden `TabRef` → `GuardTarget`, ayrı commit. Sonra masaüstü seçimi, budama, bildirim.
  - *Kabul:* Mevcut `EngineTests` **değişmeden** geçer. §4.4 tablosundaki her tüketici için bir test vardır.
  - *Testler:* `desktopThreadIsNotGuardedByDefault`, `desktopGuardSurvivesRelaunch`, `failedIndexReadPrunesNoGuards`, `archivedThreadDropsGuard`,
    `autoGuardOnlyCoversThreadsCreatedAfterEnabling`, `untickBeatsAutoGuard`, `desktopActivityNeverTriggersAutoSpend`,
    `unguardedDesktopStopSendsNoNotification`, `notifyOnlyModeNeverDelivers`, `limitBackNotifiesGuardedDesktopOnce`
- [x] **T4 Sunum ve arayüz** (M, standart): `SessionsPresentation.swift`, `PopoverStatus.swift`, `GuardedTabsView.swift`, yeni `DesktopChatsView.swift`, `ContinueSettingsView.swift`
  - *Kabul:* Uzun ad, boş liste, açık/koyu görünüm ve VoiceOver etiketleri tamam.
  - *Testler:* `desktopRowStates`, `popoverShowsGuardedWaitingAndRecentOnly`, `statusCountsDesktopGuards`, `offModeHidesSection`
- [x] **T5 Sistem bağları** (S, standart): `AppEngineEnvironment.swift`, `EngineHost.swift`, `Notifier.swift`
  - ChatGPT durumu, `codex://threads/<id>` ile açma, "Sohbeti aç" bildirim eylemi, `onSendAgain`'e masaüstü. Yalnız geçerli UUID bağlantıya girer.
- [x] **T6 Metinler** (S, mini + `haiku-headless`): `L10n+*.swift`, iki `Localizable.strings`
  - *Kabul:* `LocalizationTests` geçer; en/tr anahtar kümeleri eşit; Türkçe gözden geçirildi.

### M2: Kuyrukla otomatik devam (A veya A′ kararıyla)

- [x] **T7 İstemci yeteneği** (S, hafif): `AppServerClient.swift`
  - *Testler:* `defaultHandshakeIsUnchanged`, `experimentalHandshakeSendsCapability`
- [x] **T8 `DesktopQueueDelivery`** (M, ağır): yeni `Delivery/DesktopQueueDelivery.swift`
  - *Testler (`FakeAppServer`):* `addSendsExactlyThreeKeys`, `nonEmptyQueueRefusesToAdd`, `addTimeoutNeverAddsTwice`,
    `methodNotFoundReportsUnsupported`, `withdrawReturnsServerAnswer`, `neverCallsTurnStartOrResume`
- [x] **T9 Engine: masaüstü teslimatı** (L, ağır): §4.5–4.7
  - *Testler:* `closedGateNeverEnqueues`, `staleGateReadNeverEnqueues`, `confirmedByClientId`, `wakesOnceAfterTwentySeconds`,
    `withdrawsAfterTwoMinutes`, `withdrawRaceCountsAsSentWhenClientIdAppears`, `ownerActivityWithdrawsQueuedItem`,
    `relaunchWithdrawsLeftoverItem`, `cancelWhileQueuedWithdraws`, `chatGPTClosedWaitsWithoutCountdown`,
    `missingFolderSendsNothing`, `sameFolderChatsContinueOneAtATime`, `loopGuardAppliesToDesktop`, `pauseStopsDesktopContinue`,
    `continueNowOnUnguardedDesktopStillNeedsGate`, `desktopWorksWithDaemonDown`
- [x] **T10 Tanılama** (S, hafif): `DiagnosticsCore.swift`, `Diagnostics.swift`
  - ChatGPT kurulu/çalışıyor, sürüm, kuyruk desteği. Sohbet adı veya yolu rapora girmez.
- [x] **T11 Bağımsız inceleme** (M, ağır; kodu yazmayan ajan): çift gönderim, kapı atlama, unutulan kuyruk öğesi ve Terminal gerilemesi.

### M3: Yayın

- [ ] **T12 S10 ve kabul** (S, sahibiyle): Gerçek limitte uçtan uca. **Yayın kapısı.**
- [x] **T13 Belgeler** (S, hafif): §7 ve ekran görüntüsü örnekleri (`ScreenshotFixture.swift`, kurmaca adlar).
- [ ] **T14 Sürüm** (S, mini): v0.2.0; commit, etiket ve yayın sahibinin onayıyla.
  - Not: sürüm numaraları hazır (0.2.0, build 200, commit `5f15d06`); etiket, push ve yayın yalnız sahibinin onayıyla yapılacak. Kutu bu yüzden işaretsiz.

**Sıra:** T1 ve T2 paralel → T3 → T4, T5, T6 paralel. T7 → T8 → T9 → T10 → T11. T7 ve T8, karar kapısından sonra M1 ile paralel yürüyebilir.

---

## 7. Sürüm ve belge etkisi

| Dosya | Değişiklik |
|---|---|
| `project.yml` | `MARKETING_VERSION 0.2.0`, `CURRENT_PROJECT_VERSION 200`. Yeni dosyalar için `xcodegen generate`; üretilen proje commit'lenir. |
| `Info.plist` / entitlements | Değişiklik beklenmiyor; URL açmak ek izin istemez. |
| `CHANGELOG.md` | *Added:* masaüstü sohbetlerini seçme ve otomatik devam. Kuyruk API'sinin deneysel olduğu yazılır. |
| `README.md` | Özellikler, gereksinimler, yol haritasında Phase 3. "Terminal'e yazmaz" ifadesi geçerli kalır. |
| `limit-guard-spec.md` | "Masaüstü süreçlerini yok say" ve kapsam dışı satırları, §7.3, §9 ve D35–D43. |
| `SECURITY.md` | Kuyruğa app-server üzerinden mesaj eklendiği; sohbet adlarının yalnız ekranda gösterildiği. |
| Yasal uyarı | Mevcut metin "Codex oturumlarınıza mesaj gönderebilir" diyor, kapsıyor. Sürümü yükseltmeye gerek görmüyorum. |

---

## 8. Riskler, etik ve geri alma

| # | Risk | Etki | Önlem |
|---|---|---|---|
| R1 | Deneysel kuyruk API'si değişir. | Devam çalışmaz | Her gönderimde `queue/list` yoklaması, D42, tanılama satırı; yedek aday `codex queue`. |
| R2 | Çift mesaj | Kullanım yanar | Önce liste, tek `clientUserMessageId`, otomatik yeniden gönderim yok. |
| R3 | OpenAI yerleşik otomatik devam ekler. | Çift devam | Göndermeden hemen önce etkinlik denetimi; ChatGPT güncellemelerinden sonra S7 tekrarı; gerekirse "yalnız haber ver". |
| R4 | Kapı kapalıyken kuyruk boşalır (#60318). | Boşa hata, döngü | D37 ve döngü koruması. |
| R5 | Unutulan öğe günler sonra çalışır. | İstenmeyen iş | 120 sn'de geri çekme, açılışta temizlik. **Kalan risk:** iki uygulama da o 120 sn içinde kapanır ve ChatGPT önce açılırsa öğe çalışabilir. |
| R6 | Proje arada değişmiştir. | Yanlış bağlamda iş | Kullanıcının tiki, klasör denetimi, geri sayım; belgede uyarı. |
| R7 | Tur onay isteğinde takılır. | Yarım kalır | Onay ayarına dokunulmaz; mevcut tanılama uyarısı masaüstünü de anlatır. |
| R8 | Wake odak çalar. | Rahatsızlık | S8 ölçer; kalırsa A′. |
| R9 | Sohbet adı ekran paylaşımında görünür. | Gizlilik | Yalnız kısa ad, günlük ve tanılamaya yazılmaz. |

**Kullanım koşulları ve etik.** Uygulama limiti aşmaz ve atlatmaz: sunucu "normal kullanım açık" demeden mesaj gitmez,
kullanıcı her sohbeti kendisi seçer, art arda devam sayısı sınırlıdır. Yine de otomatik kullanım OpenAI koşullarıyla çelişebilir.
Güncel koşullar bu araştırmada **okunmadı**; yayından önce sahibi gözden geçirmeli.

**Geri alma.** Kullanıcı: Ayarlar'da "Kapalı", ya da Duraklat. Sürüm: Other Versions… ile v0.1.1 (yalnız masaüstü tikleri silinir).
Kod: M2 ayrı commit dizisi; `desktopMode` varsayılanı `notifyOnly` yapılarak kod silinmeden B planına dönülür.

---

## 9. Açık sorular

| # | Soru | Önerim |
|---|---|---|
| Q1 | Yorum doğru mu: limitle duran sohbet, limit açılınca, tiklediğin sohbetlerde "devam et"? | Evet varsaydım |
| Q2 | Deneysel kuyruk API'sine dayanmak kabul mü? Alternatif yalnız bildirim. | Kabul; bozulursa bildirime düşer |
| Q3 | S7–S9 için atılabilir bir sohbete birkaç kısa mesaj gönderme izni var mı? | Gerekli; az miktarda kullanım harcar |
| Q4 | ChatGPT kapalıysa arka planda açılsın mı? | Hayır; haber ver ve bekle |
| Q5 | Kuyrukta kendi mesajın varsa? | Dokunma, haber ver |
| Q6 | Masaüstü kullanımı otomatik sıfırlama kredisi harcatabilsin mi? | Hayır; ayrı karar olsun |
| Q7 | Spike'lar başarısız olursa M1 (seç, haber ver, sohbeti aç) tek başına yayımlansın mı? | Evet |
| Q8 | Aynı klasördeki iki sohbet sırayla mı devam etsin? | Evet |
