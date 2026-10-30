# Mantis na fizycznych urządzeniach iOS i Android

*Spike 2026-10-30, branch `spike/physical-devices`. Hacki oznaczone `SPIKE:`, nie do merge'a.
Poprawka Samsunga osobno: branch `fix/android-focus-popup`.*

## Wnioski

1. **Mantis działa na fizycznych urządzeniach obu platform.** Synteza dotyku w procesie działa na sprzęcie (iOS 18.3 i 26.5, Android 16): tapy, `Switch`, przewijanie, tekst, RNGH.
2. **Szybkość.**
   - Android (S22): **~5.3× szybciej niż Detox**, 17 s kontra 89 s na suite.
   - iOS: tap 105 ms z pełnym auto-wait (XCTest: 250–466 ms, sam tap bez czekania), asercja 6 ms (lookup XCTest: ~1.1 s). Mantis startuje w ~0.4 s, a runner XCTest potrzebuje dziesiątek sekund.
3. **Stabilność.**
   - Mantis: 18/18 na każdym urządzeniu przy przygotowanym telefonie.
   - Detox na S22: 16/18.
   - Mantis wykrywa zasłonięty element i nie klika na ślepo.
4. **Największe źródło flaków na sprzęcie to dialogi systemowe zapisu haseł** (Samsung Pass, iOS „Save Password?”). Mantis ich nie zamknie, bo są poza aplikacją. Trzeba przygotować urządzenie (autofill off), a dla reszty UI systemowego mieć fallback na XCTest lub argenta.
5. **iOS: transport tylko po USB, z agentem nasłuchującym na telefonie.**
   - Wi‑Fi wymaga ręcznej zgody na sieć lokalną i ma jitter: p95 94–143 ms na RPC.
   - Tunel CoreDevice jest niedostępny dla aplikacji.
   - USB (usbmuxd): **RTT 3–4 ms**, zero zgód. Zaimplementowane i zmierzone.
6. **Detox nie wspiera fizycznych iPhone'ów.** Na iOS device zostaje API Mantisa w stylu Playwright, z launchem przez `devicectl`.
7. **XCTest na fizycznym iPhonie** wymaga ręcznego przełącznika Enable UI Automation (z Touch ID lub Face ID) na każdym telefonie. Mantis tego nie potrzebuje.

## Wyniki

Urządzenia: iPhone SE 2 (iOS 18.3.1), iPhone 16e (iOS 26.5), Samsung S22 (Android 16). Aplikacja `example/` (RN 0.88, Fabric), Release z `MANTIS_E2E=1`. Scenariusze z `e2e/app.test.js`: login, counter, list, details, loading, form.

### Suite (6 testów, launch aplikacji w każdym)

| | Mantis | Baseline |
|---|---|---|
| S22 | **17 s, 18/18** (`MANTIS_NO_IDLE=1`); 73 s z launchem przez Detoxa | Detox **89 s, 16/18** (`list` flakuje); launch Detoxa ~9.7 s/test |
| iPhone SE, USB | **10.7–12.4 s, 18/18** | Detox: brak wsparcia |
| iPhone SE, Wi‑Fi | 14–18 s, 18/18 | |
| iPhone 16e, Wi‑Fi | 15–18 s, 26/30. Wszystkie błędy to dialog „Save Password?” | |

### Kroki (p50)

| | tap | fill | asercja | launch → agenty | RTT RPC p50 / p95 |
|---|---|---|---|---|---|
| S22 (`adb reverse`) | 105 ms | 119 ms | 16 ms | 0.58 s | 8–10 / 13–15 ms |
| iPhone SE, **USB** | **105 ms** | 301 ms | **6 ms** | 0.40 s (świeża instalacja 0.62 s) | **3–4 / 7–9 ms** |
| iPhone SE, Wi‑Fi | 227 ms | 392 ms | 26 ms | 0.40 s | 13–15 / 94–143 ms |
| iPhone 16e, Wi‑Fi | 145 ms | 308 ms | 21 ms | 0.45 s | 12 / 29–90 ms |

RNGH tap: SE po USB 113 ms (20/20), 16e po Wi‑Fi 165 ms (20/20).

### Baseline XCTest (`ProbeSpikeUITests`, sam tap bez czekania i weryfikacji)

| | iPhone SE | iPhone 16e |
|---|---|---|
| syntezator XCTest (jak WDA) | 267 ms | 250 ms |
| `XCUICoordinate.tap` | 466 ms | 372 ms |
| lookup elementu | 1115 ms | 1056 ms |
| 50 tapów bez czekania | nie doszły w 30 s | nie doszły w 30 s |
| `xcodebuild test`, cały przebieg | 113 s | 104 s |

## Co jest zrobione

- **Android:** poprawka focusu na Samsungu, branch `fix/android-focus-popup`. Po select-all toolbar zaznaczenia (`PopupWindow`) trzyma własny sfokusowany widok bez focusu okna, a agent brał go zamiast `EditText`.
- **iOS, transport USB** (branch spike'a):
  - Agent na urządzeniu nasłuchuje na `127.0.0.1:<mantisPort>` (Network.framework, WebSocket) i przekazuje dalej połączenie agenta JS, który dalej łączy się z `ws://localhost`.
  - Runner łączy się przez usbmuxd (`src/runner/usbmux.js`, bez nowych zależności). Włącza go `new App(port, "ios", { usb: <hardware UDID> })`; `setupMantis` sam to rozpoznaje.
  - Każde połączenie zaczyna się od `Runner.attach {role, token}` z tokenem z launch args, więc inna aplikacja na telefonie nie przejmie sterowania (sprawdzone).
  - Bramka runtime: agent na urządzeniu startuje tylko z `get-task-allow` i tokenem.
  - `launchApp` przez `devicectl` (z `--` przed argumentami aplikacji). `clearAppData` i uprawnienia na urządzeniu rzucają czytelny błąd.
  - Symulator bez zmian: suite Detox + Mantis 6/6.

## Decyzja: flaga dla buildów na urządzenie

Dziś `MANTIS_E2E=1` w buildzie na urządzenie kończy się `#error` (na spike'u zdjęte). Kierunek: **osobna flaga, ustawiana per konfiguracja**, żeby np. `Staging Release` mógł mieć Mantisa dla klikacza, a `Release` nigdy.

- **Compile-time:**
  - `MANTIS_E2E=1` jak dziś: symulator.
  - Nowa wartość `MANTIS_E2E=device` (albo osobne `MANTIS_DEVICE=1`): pozwala na urządzenie.
  - Inne wartości dalej są błędem.
  - Per konfiguracja: podspec bierze `$(MANTIS_E2E)` z build settings targetu poda, nie aplikacji, więc ustawienie w schemacie aplikacji tam nie dotrze. Dwie drogi: zmienna środowiskowa w jobie CI danej konfiguracji albo helper do `Podfile` (`post_install` ustawia `MANTIS_E2E` dla targetu `mantis` w wybranych konfiguracjach). Helper jest wygodniejszy i widoczny w repo.
- **Runtime, do przemyślenia przy stagingu:**
  - Staging rozprowadzany przez **TestFlight / Ad Hoc nie ma `get-task-allow`**, więc dzisiejsza bramka runtime wyłączy agenta.
  - Opcje: (a) staging dla klikacza instalowany jako development build (`devicectl install`); (b) przy fladze `device` bramką jest sam token (bez `-mantisToken` z launch args agent nie nasłuchuje, a launch args podaje tylko ktoś z Maca z podpiętym telefonem); App Store dalej blokuje compile-time flaga plus `check-release.sh` na `.ipa`.
  - Do sprawdzenia: czy `devicectl process launch` z argumentami działa dla aplikacji z Ad Hoc / TestFlight.
- **Android:** analogicznie flaga per wariant Gradle zamiast samego env. Dziś bramką jest blokada `.aab` i `check-release.sh`.

## Następne kroki

Kolejność według wartości do kosztu:

1. **Merge `fix/android-focus-popup`.** Mała, sprawdzona poprawka.
2. **Android na fizycznych urządzeniach w README** (działa już dziś):
   - checklista przygotowania: autofill off, `svc power stayon usb`, bez blokady ekranu, przełączniki producenta (Xiaomi);
   - runner ponawia `adb reverse` po reconnect.
3. **Klikacz na Androidzie z Mantisem.** Najszybszy realny zysk:
   - sprawdzić, czy aplikacja Jutro Medical jest na Fabric i czy zbuduje się wariant z `MANTIS_E2E=1` + `withMantis`;
   - podpiąć klikacza pod runner Mantisa (`snapshot`, `tap`/`fill` po lokatorze, `expect`), z argentem jako fallbackiem (patrz `docs/klikacz_plan.md`).
4. **Flaga dla urządzeń iOS** (decyzja wyżej): compile-time per konfiguracja, decyzja o bramce runtime dla stagingu, `check-release.sh` dla `.ipa`. Dopiero wtedy przenieść transport USB ze spike'a na czysty branch.
5. **Dokończyć iOS device:**
   - test na iOS 26 po USB (16e po kablu);
   - odpięcie kabla w trakcie testu;
   - `clearAppData` przez agenta w procesie;
   - README „Physical iPhone” (hardware UDID, przygotowanie: autofill haseł off, auto-lock off).
6. **Lepszy komunikat „covered”** dla systemowego sheetu w `UITextEffectsWindow`: „zasłonięte przez UI systemowe (np. zapis hasła)” zamiast `UIView (tag 0)`.
7. **Fallback na UI systemowe** (dialogi uprawnień, zapis haseł): argent physical iPhone (XCTest) wywoływany tylko wtedy, gdy Mantis zgłosi zasłonięcie przez okno systemowe.

## Pułapki zebrane po drodze

- `devicectl device process launch`: argumenty aplikacji po `--`, inaczej `-mantisPort` trafia do `devicectl`.
- Launch args iOS zaczynające się od `[` lub `(` są parsowane jako plist (tablica), nie jako string.
- usbmuxd zna iPhone'a po **hardware UDID** (np. `00008030-000A51A81E6B802E`), nie po identyfikatorze CoreDevice z `devicectl list devices`.
- Odpowiedź `ListDevices` usbmuxd ma pola `<data>`, więc `plutil -convert json` jej nie przyjmie.
- XCTest na urządzeniu: bez Enable UI Automation runner pada po ~64 s z `Timed out while enabling automation mode`.
- Detox na fizycznym Androidzie: `android.attached` z `ANDROID_SERIAL` działa bez zmian w konfiguracji.

## Jak powtórzyć

- iOS (USB): `DEVICE=<hardware UDID> APP_ID=<bundle id> node --test example/e2e/device-spike.js` (build: `MANTIS_E2E=1 xcodebuild ... -destination id=<UDID> DEVELOPMENT_TEAM=<team> -allowProvisioningUpdates`, install: `xcrun devicectl device install app`).
- Android: `ANDROID_SERIAL=<serial> MANTIS_NO_IDLE=1 E2E_RUNNER=mantis npx detox test -c android.release` w `example/`.
- Baseline XCTest: `xcodebuild test ... -only-testing:ProbeSpikeUITests`, wyniki w liniach `PROBE_Q4*`.
