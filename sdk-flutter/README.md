# Izlek Flutter SDK

Flutter için event toplama istemcisi: capture, kimlik, oturum, diskte kalıcı kuyruk ve gönderim. Wire formatı `spec/wire.md` (LA1) ile bire bir uyumludur; kodlayıcı `spec/vectors/wire.json` vektörlerini bayt bayt üretir (Web ve KMP SDK'larıyla aynı vektörler).

Android, iOS, macOS, Windows ve Linux'ta çalışır (`dart:io` gerekir; Flutter web için Web SDK kullanılır). Feature flags ve session replay bu pakette **yoktur**.

## Kurulum

Paket pub.dev'de yayımlı değil; git bağımlılığı olarak eklenir:

```yaml
dependencies:
  izlek:
    git:
      url: https://github.com/mucan54/izlek.git
      path: sdk-flutter
      ref: main   # ya da sabit bir commit
```

## Kullanım

```dart
import 'package:izlek/izlek.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  unawaited(Izlek.init(token: 'pk_…', host: 'https://in.example.com'));
  runApp(const App());
}

Izlek.capture('file_sent', {'bytes': 1024, 'files': 1});
Izlek.screen('Settings');
Izlek.identify('user-17', {'plan': 'pro'});
Izlek.reset(); // çıkışta
```

`init` beklenmeden diğer çağrılar yapılabilir: `init` bitene kadar sırayla tutulur, sonra uygulanır. `init` hiç çağrılmazsa çağrılar yok sayılır. Hiçbir public çağrı hata fırlatmaz.

Ekran takibi için (isteğe bağlı) adlandırılmış route'larda `screen` event'i yazan gözlemci:

```dart
MaterialApp(navigatorObservers: [IzlekNavigatorObserver()]);
GoRouter(observers: [IzlekNavigatorObserver()], …);
```

## API

| Çağrı | Davranış |
|---|---|
| `Izlek.init(token:, host:, …)` | Bir kez; sonraki çağrılar ilkinin `Future`'ını döner. |
| `capture(event, [props])` | Event kaydı; super props'un üzerine yazılır. |
| `screen(name, [props])` | `name = "screen"`, `props.screen = name`. |
| `identify(userId, [personProps])` | `user_id`'yi kaydeder, `identify` kaydı yazar. Aynı kimlikle tekrar çağrılırsa yalnızca `set_person` gider. |
| `setPersonProps(props)` | `set_person` kaydı. |
| `register(props)` / `unregister(key)` | Super props: her event'e eklenir, kalıcıdır. |
| `reset()` | Çıkış: `reset` kaydı eski kimlikle gider; yeni `anon_id`, boş `user_id`, yeni oturum. |
| `optOut()` / `optIn()` | `optOut` kuyruğu siler, sonraki çağrıları yok sayar; kalıcıdır. |
| `flush()` | Açık batch'i kapatır, kuyruğu gönderir; kuyruk boşalınca ya da gönderim engellenince tamamlanır. |
| `shutdown()` | İstemciyi durdurur (testler); ardından `init` yeniden çağrılabilir. |
| `Izlek.core` | Altta yatan `IzlekCore` (saf Dart; Flutter olmadan da kullanılabilir). |

`init` seçenekleri: `flushAt` (20), `flushInterval` (30 sn), `maxQueueBytes` (5 MB), `captureLifecycle` (true), `gzip` (true), `context` (her batch başlığına eklenecek sabit alanlar), `httpClient`.

Özellik değerleri: `null`, `bool`, `int` (int64), `double` (float64), `String`, `BigInt` (int64'e sığmazsa string), `DateTime` (UTC ISO 8601 string), `Enum` (`name`), `Uri` (string), `Duration` (ms, int64), `List`/`Map`/`Set` (JSON). Diğer türler yok sayılır. Sunucunun kaydı atmasına yol açacak özellikler (200'den fazlası, 128 bayttan uzun anahtar, 8192 bayttan uzun değer) istemcide atlanır.

## Otomatik davranışlar

- **Context** (batch başlığında): `platform` (`android`/`ios`/`macos`/`windows`/`linux`), `os`, `os_version`, `device_model`, `device_type` (`phone`/`tablet`/`desktop`), `app_version`, `app_build`, `locale`. Başlıktaki `sdk` alanı `flutter/0.1.0`'dır.
- **Yaşam döngüsü** (`captureLifecycle`): ilk açılışta `app_installed`, sürüm/build değişince `app_updated` (`previous_version`, `previous_build`), öne gelişte `app_opened` (`from_background`), arka plana geçişte `app_backgrounded`. Arka plana geçiş açık batch'i kapatıp gönderir.
- **Oturum**: son event'ten 30 dk sonra (öne gelişte de denetlenir) yeni `session_id`.
- **Kimlik sınırı**: bir batch başlığı tek kimlik taşır; `identify`, `reset` ve oturum değişimi açık batch'i kapatır.

## Gönderim ve kalıcılık

- Kapanan her batch `<application support>/izlek/<token>/q/<batch_id>.la1` dosyasına yazılır, `2xx` gelince silinir. Uygulama yeniden açıldığında kalanlar **aynı `batch_id`** ile yeniden gönderilir (`sent_at` yenilenir), sunucu tekrarları ayıklar. Teslim **en az bir kez**dir.
- 7 günden eski batch'ler atılır; toplam `maxQueueBytes`'ı aşarsa en eskiler atılır. Atılan kayıt sayısı sonraki batch'in `dropped_count` context alanında bildirilir.
- Durum kodları (`docs/design.md` §3.5): `2xx` sil · `400` at · `401/403` at + 1 saat dur (yeniden açılışlar arasında da) · `413` ikiye böl (yeni id'lerle) · `429`/`503` `Retry-After` kadar bekle · diğer her şey ve ağ hatası: 1 sn → 5 dk üstel backoff (%50–100 jitter).
- 1 KB üstü gövdeler gzip'lenir. Gönderim `POST <host>/v1/e`, `Authorization: Bearer pk_…`.
- Kimlik, super props ve opt-out `state.json`'da tutulur; tüm disk yazmaları sıralı ve atomiktir (geçici dosya + rename).

## Test

```sh
cd sdk-flutter
flutter pub get
flutter analyze
flutter test        # LA1 vektörleri + sahte sunucuya karşı kuyruk/gönderim/kimlik/yaşam döngüsü
```

`IzlekCore` gerçek bir izlek kurulumuna karşı da denendi: gzip'li ve gzip'siz batch'ler `200` aldı; `sdk`, `platform`, `app_version`, `user_id`, `screen` sütunları ve özellikler sorguda doğru göründü. Gerçek bir Android/iOS cihazında henüz çalıştırılmadı; `deviceContext()` ve yaşam döngüsü bağlantısı yalnızca derleme ve analiz düzeyinde doğrulandı.
