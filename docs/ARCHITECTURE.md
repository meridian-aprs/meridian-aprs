# Architecture

## Overview

Meridian APRS is structured as a layered architecture. Each layer has a single responsibility and depends only on layers below it.

```
┌─────────────────────────────────────┐
│           UI Layer                  │  lib/ui/, lib/screens/
├─────────────────────────────────────┤
│         Service Layer               │  lib/services/
├─────────────────────────────────────┤
│   Persistence      │   Packet Core  │  lib/database/ (drift/SQLite)
│   (drift/SQLite)   │                │  lib/core/packet/, lib/core/ax25/
├─────────────────────────────────────┤
│        Transport Core               │  lib/core/transport/
├─────────────────────────────────────┤
│      Platform Channels              │  android/, ios/, linux/, macos/, windows/, web/
└─────────────────────────────────────┘
```

---

## Layer Responsibilities

### UI Layer (`lib/ui/`, `lib/screens/`)

Renders the application. Contains screens, widgets, and map integration. Observes state exposed by the Service Layer — it does not directly call transports or parsers. Uses Material 3. Target: modern, purpose-built ham radio tool aesthetics, not a utility app.

### Service Layer (`lib/services/`)

Orchestrates application logic. Manages connection lifecycle, routes incoming packets to the parser, maintains station state, and exposes streams/notifiers to the UI layer. Acts as the boundary between the platform-aware transport world and the pure-Dart packet world.

### Persistence Layer (`lib/database/`)

Structured/volumetric storage, backed by **drift** (MIT, type-safe SQLite ORM) since v0.19 (ADR-067). One database file (`meridian.db`) with eight tables — `stations`, `position_history`, `packets`, `conversations`, `message_entries`, `group_message_entries` (reserved, unused in v0.19), `bulletins`, `outgoing_bulletins`. Accessed only through DAOs (`StationDao`, `PacketDao`, `MessageDao`, `BulletinDao`), which the Service Layer constructs and injects. `database_provider.dart` owns DB creation and the multi-isolate wiring: the main isolate spawns a `DriftIsolate`, registers its `connectPort` under `meridian_drift_port` via `IsolateNameServer`, and the Android background isolate looks it up lazily so foreground and background share one store (resolves the ADR-057/061 state-drift). iOS is main-isolate-only (ADR-032); web opens the DB directly with no isolate machinery.

SharedPreferences is retained **only** for flat settings/preferences, onboarding state, and group subscriptions; credentials live in `SecureCredentialStore`. Schema is version 1, `onCreate`-only — no migration from the pre-v0.19 SharedPreferences JSON (a silent reset; stations/packets backfill from APRS-IS within minutes). DAO `prune*` methods take a clock-injected `DateTime cutoff` rather than calling `DateTime.now()`, preserving deterministic test clocks.

### Packet Core (`lib/core/packet/`, `lib/core/ax25/`)

Pure Dart. No platform imports, no FFI. Responsible for:
- AX.25 frame parsing (address fields, control, PID, information)
- APRS information field decoding (position, message, object, weather, telemetry, etc.)
- Encoding outgoing packets for transmit

**This layer must remain pure Dart** so it runs identically on all 6 platforms including web.

### Transport Core (`lib/core/transport/`)

Platform-aware. Responsible for moving bytes between the app and the outside world. Each transport implements a common abstract interface so the Service Layer is transport-agnostic.

Transports:
- **`AprsIsTransport`** — direct TCP socket connection to `rotate.aprs2.net:14580`
- **APRS-IS WebSocket** — WebSocket proxy for web platform (browser cannot open raw TCP)
- **`SerialKissTransport`** — KISS over USB serial via `flutter_libserialport`; desktop platforms only (Linux, macOS, Windows)
- **KISS/BLE** — via `flutter_blue_plus`; mobile platforms (iOS/Android); v0.4

### Platform Channels

Flutter's native integration layer. Used only where Flutter plugins do not cover a need. Minimize use — prefer community plugins.

---

## Platform Transport Matrix

| Transport | Linux | macOS | Windows | Android | iOS | Web |
|---|---|---|---|---|---|---|
| APRS-IS TCP | ✅ | ✅ | ✅ | ✅ | ✅ | ❌ |
| APRS-IS WebSocket proxy | — | — | — | — | — | ✅ |
| KISS/USB Serial | ✅ | ✅ | ✅ | ❌ | ❌ | ❌ |
| KISS/BLE | ❌ | ❌ | ❌ | ✅ | ✅ | ❌ |

The web platform cannot open raw TCP sockets. Web users connect through a relay in `worker/`, a Cloudflare Worker that also serves the app (ADR-084).

To run the web app: `flutter build web --no-web-resources-cdn`, then `npm install` once and `npm run dev` in `worker/`. `flutter run -d chrome` works too, but without APRS-IS.

To block a callsign, add it in capitals and without SSID as a key to the relay's `BLOCKED_CALLSIGNS` store, in the Cloudflare dashboard or from `worker/` with `npx wrangler kv key put --binding BLOCKED_CALLSIGNS --remote W1ABC "reason"`. Deleting the key unblocks it. Without `--remote` this changes only the local copy (ADR-086).

---

## Brand Assets

### Wordmarks (`assets/wordmarks/`)

Seven SVG variants — five light-mode originals plus two dark-mode variants:

| File | Use case |
|---|---|
| `wordmark-horizontal-primary.svg` | Default light — about screens, README, documentation |
| `wordmark-horizontal-primary-dark.svg` | Auto-selected in dark mode by `MeridianWordmark.horizontal()` |
| `wordmark-stacked-primary.svg` | Square/portrait contexts — onboarding welcome (light) |
| `wordmark-stacked-primary-dark.svg` | Auto-selected in dark mode by `MeridianWordmark.stacked()` |
| `wordmark-horizontal-mono-black.svg` | Print-like or light-background monochrome — explicit, no auto-switch |
| `wordmark-horizontal-mono-white.svg` | Fixed white monochrome — explicit, no auto-switch |
| `wordmark-stacked-mono-black.svg` | Square monochrome — explicit, no auto-switch |

Use via `MeridianWordmark` widget (`lib/ui/widgets/meridian_wordmark.dart`). The `.horizontal()` and `.stacked()` constructors automatically select the dark-mode SVG when `Theme.of(context).brightness == Brightness.dark`. Mono constructors render their explicit variant regardless of theme — use these when you need a fixed treatment.

**Dark-mode color convention:** Dark wordmarks use brand tone 80 (`#C8B0E8`) for the pin and neutral-95 (`#F2F1F3`) for text. This follows M3 convention: primary brand role shifts from tone 40 (light) to tone 80 (dark) to maintain legibility on dark surfaces (5.7:1 contrast vs neutral-10 — WCAG AA).

### Icon widget (`lib/ui/widgets/meridian_icon.dart`)

`MeridianIcon` renders the standalone Meridian pin for in-app UI contexts (empty states, about screens, onboarding). Auto-adapts to brightness using `meridian-icon-master.svg` (light, brand040 `#4D1D8C`) or `meridian-icon-master-dark.svg` (dark, brand080 `#C8B0E8`). Pass `size` to constrain.

**NOT for launcher icons** — Android adaptive icon and iOS home screen icon are managed by the OS, not this widget.

### Typography (`assets/fonts/`)

Inter (weights 400/500/600/700) is bundled offline and registered in `pubspec.yaml` as family `Inter`. It is used **only for the wordmark** — the app's default text theme uses platform defaults (Material 3 / Roboto on Android, SF Pro on iOS, M3 default on desktop). Do not change the app's `TextTheme` to use Inter without a separate ADR.

---

## Data Flow (Receive Path)

```
Transport (bytes) → KISS framing → AX.25 frame → APRS parser → Station model → UI
```

`AprsParser` is pure: `parse(...)` and `parseFrame(...)` both require a
`receivedAt: DateTime` argument and contain zero `DateTime.now()` calls. The
canonical transport-boundary stamp lives in `StationService._handleLine`,
which calls `_parser.parse(raw, transportSource: source, receivedAt: _clock().toUtc())`.
This keeps the parser deterministic for the same bytes (replay-friendly) and
puts arrival-time stamping on the side of the system that actually knows
when packets arrived.

### Connection-line ingestion

Each `MeridianConnection` exposes a `Stream<String> lines`. `ConnectionRegistry`
subscribes once per connection and re-emits each line as a tagged tuple onto
`registry.lines` (`Stream<({String line, ConnectionType source})>`). A single
production consumer attaches via `StationService.attach(registry)` at startup,
which routes each tagged line into `_handleLine` after mapping
`ConnectionType → PacketSource`. See ADR-063 — the registry remains the
broadcast hub but does not drive ingestion; future consumers (logging tap, TX
confirmation observer, replay capture) attach to `registry.lines` without any
plumbing changes.

## Data Flow (Transmit Path)

```
UI action → Service Layer → APRS encoder → AX.25 frame → KISS framing → Transport (bytes)
```

### Packet log data flow (v0.2+)

```
AprsIsTransport (raw lines)
  → StationService.packetStream (broadcast stream)
      → StationService.recentPackets (500-packet rolling buffer)
      → PacketLogScreen (real-time list, type filter chips)
          → tap → showPacketDetailSheet → PacketDetailSheet
```

`PacketLogScreen` seeds its local list from `recentPackets` on entry so the log is not empty when navigating to the screen after packets have already arrived. All subsequent packets arrive via `packetStream`.

---

## AprsPacket Sealed Class Hierarchy (v0.2+)

All decoded APRS packets are represented as a sealed class hierarchy rooted at `AprsPacket` (`lib/core/packet/aprs_packet.dart`).

```
AprsPacket (sealed)
  ├── PositionPacket   DTI: ! = / @
  ├── WeatherPacket    DTI: _
  ├── MessagePacket    DTI: :
  ├── ObjectPacket     DTI: ;
  ├── ItemPacket       DTI: )
  ├── StatusPacket     DTI: >
  ├── MicEPacket       DTI: ` '
  └── UnknownPacket    catch-all for unrecognised or malformed input
```

`AprsParser.parse()` reads the data type identifier (DTI — the first character of the APRS info field) and dispatches to a type-specific private method. The parser never throws: any input that cannot be decoded yields an `UnknownPacket` with a `reason` string and the raw info field preserved for debugging.

The sealed hierarchy enables exhaustive `switch` dispatch at the UI layer without dynamic casting. Because the hierarchy is sealed, the Dart compiler enforces that every subtype is handled — omitting a case is a compile error.

`UnknownPacket` is load-bearing: it ensures the packet log always has something to display, and it makes it easy to identify packet types that need parser improvements.

---

## AprsSymbolWidget — Symbol Rendering Abstraction (v0.2+)

`AprsSymbolWidget` (`lib/ui/widgets/aprs_symbol_widget.dart`) is a stateless widget that renders an APRS symbol given a `symbolTable` and `symbolCode` character.

The v0.2 implementation maps symbol codes to Material Design icons (the same approach as the v0.1 `SymbolResolver`). The widget API is the call contract — all callers on the map and in the packet log use `AprsSymbolWidget` rather than resolving icon data directly.

At v1.0, the implementation inside `AprsSymbolWidget` will be swapped to render from a proper APRS bitmap atlas or SVG set. Because all call sites use the widget, the swap is a single-file change with no ripple across screens or other widgets.

`AprsSymbolWidget.iconDataForSymbol()` is also exposed as a static helper for callers (such as map marker builders) that need `IconData` directly rather than a widget subtree.

---

## Responsive Layout Strategy (UI Foundation)

The UI layer uses three scaffold variants selected at runtime by window width:

| Width | Scaffold | Layout |
|---|---|---|
| < 600 px | `MobileScaffold` | Full-screen map, FAB cluster (bottom-right), bottom sheets |
| 600–1024 px | `TabletScaffold` | Collapsed `NavigationRail` (72 px) + map + collapsed bottom panel |
| > 1024 px | `DesktopScaffold` | Extended `NavigationRail` (240 px) + map + 320 px side panel |

`ResponsiveLayout` (`lib/ui/layout/responsive_layout.dart`) reads `MediaQuery.of(context).size.width` and returns the appropriate scaffold. All three scaffolds receive the same props: `StationService`, `MapController`, `markers`, `tileUrl`, and a settings navigation callback.

`MeridianMap` (`lib/ui/layout/meridian_map.dart`) isolates all flutter_map configuration so the three scaffolds share a single map widget with a clean interface.

---

## Theme System — Three-Tier Platform Architecture

Meridian uses a three-tier platform theme architecture. Each tier can evolve independently while sharing a common brand identity. All three tiers are fully implemented.

```
┌─────────────────────────────────────────────────────────┐
│                   Meridian ThemeController              │
│         (light/dark mode, seed color preference)        │
├─────────────────┬───────────────────┬───────────────────┤
│   Android Tier  │     iOS Tier      │   Desktop Tier    │
│  M3 Expressive  │  Cupertino (std)  │  M3 Static Brand  │
│  + Dynamic Color│  → Liquid Glass   │  Windows/macOS/   │
│  (Android 12+)  │    when Flutter   │  Linux            │
│  + Seed fallback│    supports it    │                   │
└─────────────────┴───────────────────┴───────────────────┘
```

### Brand Tokens (`lib/theme/meridian_colors.dart`)

All hardcoded color values live exclusively in `MeridianColors`. Surface and structural colors come from `Theme.of(context).colorScheme`.

| Token | Value | Usage |
|---|---|---|
| `primary` | `#2563EB` | Meridian Blue — seed input to theme tiers |
| `primaryDark` | `#1D4ED8` | Primary variant |
| `signal` | `#10B981` | Connected / received / active |
| `warning` | `#F59E0B` | Degraded connection / stale data |
| `danger` | `#EF4444` | Error / TX active indicator |

Semantic tokens (`signal`, `warning`, `danger`) carry APRS protocol meaning and must never shift with dynamic color.

### ThemeController (`lib/theme/theme_controller.dart`)

`ThemeController extends ChangeNotifier` manages two pieces of state: `themeMode` (`ThemeMode`, persisted as int under key `'theme_mode'`) and `seedColor` (`Color`, persisted as `toARGB32()` int under key `'seed_color'`). Provided at the app root via `provider`.

### App Root Platform Branching

`MeridianApp.build()` in `lib/main.dart` branches on platform before constructing the app widget:

```dart
if (!kIsWeb && Platform.isIOS) {
  // Returns CupertinoApp with buildIosTheme(brightness: resolvedBrightness)
}
if (!kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux)) {
  // Returns MaterialApp with buildDesktopTheme(seedColor: MeridianColors.primary)
  // No DynamicColorBuilder — desktop platforms do not support wallpaper color extraction
}
// Android: DynamicColorBuilder + MaterialApp with buildAndroidTheme()
```

`_resolveIosBrightness(ThemeMode)` maps `ThemeController.themeMode` to a `Brightness` for `CupertinoThemeData`. `ThemeMode.system` reads `WidgetsBinding.instance.platformDispatcher.platformBrightness`.

### Desktop Tier (`lib/theme/desktop_theme.dart`)

`buildDesktopTheme({required Color seedColor})` builds the light/dark `ThemeData` pair for Windows, macOS, and Linux:

- Material 3 (`useMaterial3: true`) with `ColorScheme.fromSeed(seedColor: seedColor)`.
- Fixed seed: callers always pass `MeridianColors.primary` — no user-configurable color picker on desktop.
- No `DynamicColorBuilder` wrapper, no M3 Expressive `ThemeExtension`.
- `themeMode` from `ThemeController` is respected for light/dark/system switching, identical to the Android branch.

### Android Tier (`lib/theme/android_theme.dart`)

`buildAndroidTheme({ColorScheme? dynamicLight, ColorScheme? dynamicDark, required Color seedColor})` builds the light/dark `ThemeData` pair:

- On Android 12+: uses `DynamicColorBuilder` wallpaper-derived schemes (passed in from `MeridianApp.build()`).
- On Android < 12, desktop, iOS: falls back to `ColorScheme.fromSeed(seedColor: seedColor)`.
- Applies M3 Expressive rounded shape ramp (sm=20px, md=28px) to `cardTheme`, `bottomSheetTheme`, `dialogTheme`, `floatingActionButtonTheme`.

`DynamicColorBuilder` wraps `MaterialApp` at the app root in `MeridianApp.build()`. It returns null schemes on platforms that don't support dynamic color — `buildAndroidTheme` handles this via the seed fallback.

`BaseMap` (`lib/map/base_map.dart`) draws the OpenFreeMap vector map in a light or dark style to match the theme. `OpenFreeMap` (`lib/map/open_free_map.dart`) hides the data version in tile URLs from MapLibre, so that downloaded areas survive new data (ADR-078). `OfflineAreas` (`lib/map/offline_areas.dart`) saves, updates and deletes areas through MapLibre's offline manager; each area is one MapLibre region per style, linked by their metadata. `OpenFreeMap` also knows whether maps are offline, by the user's choice or because the server can't be reached. It asks the server at most once a minute, or every 10 seconds while offline, and only while the map moves, so that it costs no battery in the background.

### Brand Assets

- **Source of truth (light)**: `assets/icons/meridian-icon-master.svg` — single compound path, `evenodd` fill-rule, 512×512 viewBox, brand040 fill `#4D1D8C`.
- **Source of truth (dark)**: `assets/icons/meridian-icon-master-dark.svg` — identical geometry, brand080 fill `#C8B0E8`.
- **In-app rendering**: use `MeridianIcon` widget — auto-selects light/dark variant from brightness.
- **Regenerating launcher icons**: `dart run flutter_launcher_icons` — reads PNG masters from `assets/icons/generated/`. **Do not regenerate with the dark icon** — launcher icon theming is managed by the OS.
- **Regenerating PNG masters** (if SVG source changes):
  ```bash
  # Light masters
  magick -density 300 -background none assets/icons/meridian-icon-master.svg -resize 1024x1024 assets/icons/generated/icon-1024.png
  magick -density 300 -background none assets/icons/meridian-icon-adaptive-fg.svg -resize 432x432 assets/icons/generated/icon-adaptive-fg-432.png
  magick -density 300 -background none assets/icons/meridian-icon-adaptive-bg.svg -resize 432x432 assets/icons/generated/icon-adaptive-bg-432.png
  # Dark splash masters (used by flutter_native_splash only)
  magick -density 300 -background none assets/icons/meridian-icon-master-dark.svg -resize 1024x1024 assets/icons/generated/icon-1024-dark.png
  magick -density 300 -background none assets/icons/meridian-icon-adaptive-fg-dark.svg -resize 432x432 assets/icons/generated/icon-adaptive-fg-432-dark.png
  ```
- **Regenerating splash screens**: `dart run flutter_native_splash:create` — reads config from `pubspec.yaml`. Outputs light and dark variants for Android pre-12, Android 12+, and iOS.
- **Linux**: icon bundled as `linux/meridian.png`; `.desktop` system integration deferred to v1.0 packaging.

---

## TNC Transport (v0.3+, extended in v0.4)

### `KissTncTransport` Interface

`KissTncTransport` (`lib/core/transport/kiss_tnc_transport.dart`) is the abstract interface for all hardware TNC transports. It operates at the raw byte level:

```dart
abstract interface class KissTncTransport {
  Stream<Uint8List> get frameStream;        // raw AX.25 bytes (KISS header stripped)
  Stream<ConnectionStatus> get connectionState;
  ConnectionStatus get currentStatus;
  bool get isConnected;
  Future<void> connect();
  Future<void> disconnect();
  Future<void> sendFrame(Uint8List ax25Frame);
}
```

Both `SerialKissTransport` (USB serial, desktop) and `BleTncTransport` (BLE, mobile) implement this interface. APRS parsing is **not** part of this interface — it is the service layer's responsibility, and arrival-time stamping happens at ingestion in `StationService` (see [Data Flow (Receive Path)](#data-flow-receive-path) for the parser/transport boundary contract).

### `TransportManager`

`TransportManager` (`lib/core/transport/transport_manager.dart`) is a `ChangeNotifier` that holds the currently active `KissTncTransport` and bridges its `frameStream` and `connectionState` to caller-facing broadcast streams. It provides `connectSerial(TncConfig)`, `connectBle(BluetoothDevice)`, and `disconnect()`. The `activeType` getter (`TransportType.none | .serial | .ble`) lets the UI show the correct label on the TNC status pill.

### `SerialKissTransport`

Implements `KissTncTransport`. Uses `flutter_libserialport` for serial I/O on desktop (Linux, macOS, Windows).

Internal pipeline:

```
serial bytes → KissFramer.addBytes → AX.25 frame bytes → frameStream
```

Platform guard: conditional export (`dart.library.io`) with `UnsupportedError` stub for web/mobile.

### `BleTncTransport` (v0.4)

Implements `KissTncTransport`. Uses `flutter_blue_plus` for BLE I/O on iOS and Android. Targets Mobilinkd-compatible devices via Mobilinkd's UART-over-BLE GATT service (UUIDs in `lib/core/transport/ble_constants.dart`).

Connection flow: `connect()` → negotiate MTU 512 → discover services → find TX/RX characteristics → subscribe to TX notifications → ready.

Internal pipeline:

```
BLE notify chunks → KissFramer.addBytes → AX.25 frame bytes → frameStream
```

Outgoing frames: `KissFramer.encode(ax25Frame)` → split into MTU-sized chunks → `rxChar.write(chunk, withoutResponse: false)`.

Platform guard: conditional export (`dart.library.io`) with `UnsupportedError` stub for web.

### KissFramer

Pure Dart KISS protocol framer (`lib/core/transport/kiss_framer.dart`). Stateful byte accumulator — feed raw bytes via `addBytes`, receive decoded AX.25 payloads on `frames` stream. Static `encode` wraps a payload for transmission. FEND/FESC/TFEND/TFESC constants follow the KISS TNC spec. Shared by both serial and BLE transports.

### Ax25Parser

Pure Dart AX.25 UI frame byte decoder (`lib/core/ax25/ax25_parser.dart`). Decodes the address block (destination, source, digipeaters), control byte, PID byte, and information field. Returns sealed `Ax25ParseResult` (`Ax25Ok` | `Ax25Err`). Never throws.

### TncPreset / TncConfig

- `TncPreset` (`lib/core/transport/tnc_preset.dart`): immutable preset for known TNC hardware (Mobilinkd TNC4 + Custom sentinel). `TncPreset.all` is the registry used by UI dropdowns.
- `TncConfig` (`lib/core/transport/tnc_config.dart`): runtime serial + KISS configuration. `fromPreset` factory, `toPrefsMap`/`fromPrefsMap` for SharedPreferences persistence.

### TncService

`ChangeNotifier` service (`lib/services/tnc_service.dart`) that owns a `TransportManager` internally. On each raw AX.25 frame from `TransportManager.frameStream`, it calls `AprsParser.parseFrame(frameBytes)` and feeds the resulting APRS line to `StationService.ingestLine`. Exposes `connectBle(BluetoothDevice)` for the BLE scanner UI. Persists `TncConfig` across restarts. Exposes `connectionState`, `currentStatus`, `lastErrorMessage`, `availablePorts()`, and `activeTransportType`.

---

## Beaconing Engine (v0.5)

### AprsEncoder

Pure Dart encoder (`lib/core/packet/aprs_encoder.dart`). Produces APRS-IS formatted strings from structured data. No platform imports.

- `encodePosition(...)` — uncompressed position packet (`DDmm.hhN/DDDmm.hhW`); DTI `!` (no messaging) or `=` (with messaging capability)
- `encodeMessage(...)` — APRS §14 message packet; addressee padded to 9 characters; `{id}` suffix when message ID provided
- `encodeAck(...)` / `encodeRej(...)` — ACK and REJ response packets
- Destination is `APMDN0` (via `AprsIdentity.tocall`). Tocall `APMDN?` allocated 2026-04-19 by Hessu OH7LZB — registration complete.

### Ax25Encoder

Pure Dart AX.25 UI frame encoder (`lib/core/ax25/ax25_encoder.dart`). Complements `Ax25Parser`.

- `buildAprsFrame(...)` — constructs an `Ax25Frame` from source callsign + SSID + APRS info field + optional digipeater alias list (default: WIDE1-1, WIDE2-1)
- `encodeUiFrame(Ax25Frame)` — serialises to raw AX.25 bytes: each address is 7 bytes (6-byte left-shifted ASCII callsign + SSID byte), end-of-address-list bit set on the last address, control=0x03 (UI), PID=0xF0 (no layer 3)

### SmartBeaconing

Pure Dart algorithm implementation (`lib/core/beaconing/smart_beaconing.dart`). Stateless utility class — fully unit-testable with no platform dependencies.

- `SmartBeaconingParams` — configuration value object with `const defaults` (APRSdroid-compatible values: fastSpeed=100 km/h, fastRate=180 s, slowSpeed=5 km/h, slowRate=1800 s, minTurnTime=15 s, minTurnAngle=28°, turnSlope=255). Serialises via `toMap`/`fromMap`.
- `SmartBeaconing.computeInterval(p, speedKmh)` — linear interpolation between slowRate and fastRate
- `SmartBeaconing.turnThreshold(p, speedKmh)` — `turnSlope/speed + minAngle`, capped at 180°
- `SmartBeaconing.shouldTriggerTurn(p, speed, headingChange, timeSinceLast)` — true when `|headingChange| >= threshold` and cooldown elapsed

### BeaconingService

`ChangeNotifier` service (`lib/services/beaconing_service.dart`). Owns GPS subscription, beacon timer, and TX dispatch.

- Modes: `BeaconMode.manual` (on-demand), `BeaconMode.auto` (fixed interval), `BeaconMode.smart` (SmartBeaconing™ algorithm)
- `beaconNow()` — requests current GPS position (`Geolocator.getCurrentPosition`), encodes position via `AprsEncoder.encodePosition`, sends via `TxService.sendLine`
- Auto mode: `Timer.periodic` with `autoIntervalS` (default 600 s, persisted as `beacon_interval_s`)
- Smart mode: `Geolocator.getPositionStream` subscription; fires `beaconNow()` on interval OR turn trigger
- Exposes `lastBeaconAt` (DateTime) for FAB display
- Persists mode and smart params to SharedPreferences

### TxService

Global TX transport router (`lib/services/tx_service.dart`). `ChangeNotifier`. Routes all outgoing packets using an unconditional Serial > BLE > APRS-IS hierarchy — see ADR-029 and ADR-051.

- `sendLine(String aprsLine)` — finds the first connected transport in hierarchy order and sends
- `sendBeacon(String aprsLine)` — fans out to every connection where `beaconingEnabled` is true
- `sendBulletin(...)` — APRS-IS and/or the first connected TNC, per the bulletin's flags
- `beaconTargets` / `bulletinTargets(...)` — the connections those two would use right now; empty when unlicensed. The background isolate's transmit requests are answered from these (ADR-075)
- `TxEvent` sealed class — `TxEventTncDisconnected` / `TxEventTncReconnected` drive UI banners
- No per-message or per-session routing override — `TxTransportPref` was removed in v0.13 (ADR-051)

---

## Messaging Architecture (v0.5)

### MessageService

`ChangeNotifier` service (`lib/services/message_service.dart`). Owns conversation state, retry scheduler, and ACK handling.

- `Conversation` — holds peer callsign, message list, unread count, last activity timestamp; sorted newest-first
- `MessageEntry` — localId (UUID), wireId (APRS message ID), text, timestamp, direction, `MessageStatus`
- `MessageStatus { pending, acked, retrying, failed, rejected }` — drives per-bubble status icons in the thread UI

Retry scheduler (per pending outbound message):
- Backoff delays: 30 / 60 / 120 / 240 / 480 seconds (APRS spec §14 guidance); see ADR-022
- One `Timer` per pending message; cancelled on ACK receipt
- After 5th retry without ACK: status → `failed`

Inbound handling:
- Subscribes to `StationService.packetStream`, filters `MessagePacket` addressed to `_settings.fullAddress`
- ACK/REJ lines routed to the outgoing message with that wire ID most recently put on the air (`MessageEntry.lastSendSeq`, a per-session counter set on send, retry and resend only when `TxService.sendLine` reports the line was handed to a connection; newest-first for entries not sent this session). IDs wrap at 999; a repeat ACK lands on the same entry and is a no-op
- Every copy of an exact-match message with an ID is ACKed, duplicates included; repeat ACKs for the same `source:wireId` are paced ≥ 10 s apart
- Duplicate suppression is time-windowed (`Map<key, expiry>`): `source + wireId + text` for 30 min (sliding), or `source + text` for 30 s when there is no ID; group keys are scoped by group name. Seeded from recent history on `loadHistory()` — see ADR-071
- Stored `localId` is unique per received message and deliberately distinct from the dedupe key, so a reused wire ID never overwrites an earlier row

Message ID counter:
- SharedPreferences key `message_id_counter` (int); incremented per send; wraps 999 → 001
- Formatted as zero-padded 3-digit string

---

## Android Background Service (v0.7)

### Overview

An Android foreground service keeps transport connections alive when Meridian is backgrounded. This prevents the OS from killing the app process and allows beaconing to continue.

**Key design decision:** The `flutter_foreground_task` `TaskHandler` runs in a background isolate and cannot access Provider-hosted services. All transport connections stay in the main Dart isolate; the background isolate runs only the beacon and bulletin timers while the app is backgrounded.

While the service runs, `MainActivity` keeps the main isolate's engine when Android closes the activity, and the next activity takes it over (ADR-083). Code on the main isolate can't assume that an activity exists.

### MeridianConnectionTask (`lib/services/meridian_connection_task.dart`)

`TaskHandler` running in the background isolate. Its `onRepeatEvent` fires every 60 seconds as a heartbeat to prevent aggressive OEM firmware (MIUI, OneUI) from terminating idle services. It also times background beacons and bulletins.

It transmits by sending `transmit_beacon` / `transmit_bulletin` to the main isolate, where `BackgroundServiceManager` hands the packet to `TxService` and replies with `transmit_ack`. If no ack arrives within 10 s (Android ended the app and restarted only the service), APRS-IS packets go out over a short-lived socket (`lib/core/transport/aprs_is_one_shot.dart`). See ADR-075.

Entry point: `startMeridianConnectionTask()` (top-level function, `@pragma('vm:entry-point')`).

### BackgroundServiceManager (`lib/services/background_service_manager.dart`)

`ChangeNotifier` on the main isolate. The sole bridge between the Android foreground service lifecycle and the application state.

Responsibilities:
- Listens to `TncService`, `StationService`, and `BeaconingService` via `addListener`
- Calls `FlutterForegroundTask.startService()` / `stopService()` based on user action
- Calls `FlutterForegroundTask.updateService()` (debounced 500 ms) to push notification content
- Exposes `BackgroundServiceState` for reactive UI (connection screen, nav icon badge)
- Handles `ACCESS_BACKGROUND_LOCATION` permission check with `AlertDialog` rationale before starting

`BackgroundServiceState` values:

| State | Meaning |
|---|---|
| `stopped` | Service not running. Normal foreground-app operation. |
| `starting` | Permission check or service startup in progress. |
| `running` | Foreground service active; transports kept alive. |
| `reconnecting` | Service running but a transport is reconnecting. APRS-IS retries by itself (ADR-076). |
| `error` | Startup failed (permission denied, API error). |

### Notification Content

The persistent notification shows two lines:

- **Title** — connection summary ("Meridian — TNC + APRS-IS", "Meridian — Reconnecting…", etc.)
- **Body** — beaconing status ("Auto beacon every 5m", "SmartBeaconing™ active", "Beaconing off") with last beacon time appended when active

### Platform Matrix

| Feature | Linux | macOS | Windows | Android | iOS | Web |
|---|---|---|---|---|---|---|
| Background keepalive | ❌ | ❌ | ❌ | ✅ v0.7 | ✅ v0.9 | ❌ |

### Android Manifest Requirements

Permissions: `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_LOCATION` (API 34+), `ACCESS_BACKGROUND_LOCATION`, `POST_NOTIFICATIONS` (API 33+), `RECEIVE_BOOT_COMPLETED`, `REQUEST_IGNORE_BATTERY_OPTIMIZATIONS`.

Service element: `com.pravera.flutter_foreground_task.service.ForegroundService` with `foregroundServiceType="location"` and `stopWithTask="false"`. Adding `dataSync` would make Android 15+ stop the service after 6 hours (ADR-082).

### Restarts

With "Allow all the time" location, Android starts the service again after a reboot or after ending it. The background isolate then sends `task_restarted`. If the main isolate answers, it stays in charge. Otherwise the background isolate continues beaconing over APRS-IS, if beaconing was on. Receiving and TNC connections need the main isolate, so they come back when the app is opened, and the notification says so.

---

## iOS Background Service (v0.9)

### Overview

iOS keeps the Meridian process alive via declared `UIBackgroundModes` rather than a foreground service. No separate background isolate is needed. The main Dart isolate continues to run, and `ConnectionRegistry`, `BeaconingService`, and `TxService` remain active while the app is backgrounded.

**UIBackgroundModes declared (`ios/Runner/Info.plist`):**

| Mode | Purpose |
|---|---|
| `voip` | Keeps APRS-IS TCP socket alive; iOS treats the process as hosting a real-time communication stream |
| `bluetooth-central` | Keeps BLE TNC connection alive; app continues receiving BLE packets while backgrounded |
| `location` | Delivers background GPS updates; required for SmartBeaconing heading/speed calculations |
| `fetch` | Background fetch opportunities (supplemental) |

**Background location permission:** "Always" (`NSLocationAlwaysAndWhenInUseUsageDescription`) is requested when the user switches to Auto or Smart beaconing mode. The `IosBackgroundService._requestBackgroundLocationIfNeeded()` checks the current permission level and signals the UI (via `needsBackgroundLocationPrompt`) to show a `CupertinoAlertDialog` directing the user to Settings.

### IosBackgroundService (`lib/services/ios_background_service.dart`)

Lightweight `ChangeNotifier` on the main isolate. Analogous to `BackgroundServiceManager` on Android, but simpler.

Responsibilities:
- Initializes `LiveActivities` with the App Group ID on startup
- Listens to `ConnectionRegistry` changes via `addListener` in `main.dart`; starts or ends the Live Activity accordingly
- Listens to `BeaconingService` changes; updates the Live Activity content and triggers background location permission check
- Exposes `needsBackgroundLocationPrompt` flag consumed by `_IosBackgroundLocationPrompt` in settings

`BackgroundServiceState` values: `stopped`, `running`, `error` (same enum shape as Android).

### Live Activity (`ios/MeridianLiveActivity/`)

SwiftUI widget extension (bundle ID: `com.meridianaprs.meridianAprs.MeridianLiveActivity`). Minimum deployment target: iOS 16.1 (gracefully absent on iOS 13.0–16.0 — background functionality is unaffected).

**Data flow:**
```
Dart (IosBackgroundService)
  └─ live_activities plugin (Map<String, dynamic> via App Group file share)
       └─ ActivityKit (iOS)
            ├─ Lock Screen banner (MeridianLockScreenView)
            └─ Dynamic Island (compact leading/trailing + expanded)
```

**Live Activity content (`LiveActivityContent`):**
- `connectedTransports: [String]` — display names of connected transports (e.g., `["APRS-IS", "BLE TNC"]`)
- `lastBeaconTimestamp: Date?` — timestamp of last successful beacon (shown as relative "3m ago")
- `beaconingActive: bool` — whether periodic beaconing is running
- `serviceStateLabel: String` — "Connected" or "Disconnected"

**App Group prerequisite:** `group.com.meridianaprs.meridianAprs` must be created in the Apple Developer portal and enabled on both targets. This is required for the `live_activities` plugin to share data between the Runner and the widget extension.

### iOS Info.plist Requirements (v0.9)

New keys added:
- `NSSupportsLiveActivities: true` — enables Live Activity API access
- `NSLocationAlwaysAndWhenInUseUsageDescription` — "Always" location permission rationale
- `NSLocationAlwaysUsageDescription` — legacy key for iOS < 11 (belt-and-suspenders)

The `NSLocationWhenInUseUsageDescription` and Bluetooth usage description keys already existed from v0.5/v0.4.

---

## Notification System (v0.11)

### Overview

v0.11 adds a full notification layer for incoming APRS messages. Delivery happens on the **main Dart isolate** on both platforms — there is no cross-isolate dispatch path needed because both Android (via `flutter_foreground_task` foreground service) and iOS (via VoIP `UIBackgroundMode`) keep the main isolate alive while backgrounded. See ADR-035.

### Channel Taxonomy

Four notification channels are registered at startup and serve as an extensible taxonomy for future alert types:

| Channel ID | Label | Default | Purpose |
|---|---|---|---|
| `messages` | Messages | Sound + vibration | Inbound APRS messages addressed to user |
| `alerts` | Alerts | Sound + vibration | WX/NWS alerts (reserved for future milestone) |
| `nearby` | Nearby | Vibration only | Nearby station activity (reserved) |
| `system` | System | Silent | Connection and TNC status (reserved) |

### `NotificationService` (`lib/services/notification_service.dart`)

`ChangeNotifier` service initialized in `main.dart` before `runApp`. Sits between `MessageService` and all platform delivery paths.

Responsibilities:
- Subscribes to `MessageService` via `addListener`; detects new inbound messages by comparing current vs. previous unread counts per callsign
- Checks `NotificationPreferences` (channel enabled, sound, vibration) before dispatching
- Dispatches system notifications via `flutter_local_notifications` on Android/iOS/macOS
- Dispatches desktop toasts via `local_notifier` on Windows/Linux (tap-to-navigate, no inline reply)
- Triggers `InAppBannerController` unless the user is already in that conversation's thread
- Handles inline reply action payloads from Android `RemoteInput` and iOS `UNTextInputAction`; routes reply text to `MessageService.sendMessage()`
- Handles cold-start navigation via `getNotificationAppLaunchDetails()` (post-frame callback)
- Drains a SharedPreferences reply outbox on startup for terminated-app inline replies

**Android:** `BigTextStyleInformation` for single messages; `InboxStyleInformation` grouped summary when 3+ conversations have unread messages. `RemoteInput` inline reply action on the `messages` channel.

**iOS:** `DarwinNotificationCategory('messages')` with `DarwinNotificationAction.text` for inline reply. Notifications present in foreground via `presentAlert: true` (handled automatically by `flutter_local_notifications` — no custom `AppDelegate` code needed).

**Background inline reply (terminated app):** The `@pragma('vm:entry-point')` top-level handler `onNotificationBackgroundResponse` writes replies to a SharedPreferences outbox (`notification_reply_outbox`). `NotificationService._drainReplyOutbox()` processes the queue on the next main-isolate startup.

**Navigation from notification tap:** A `GlobalKey<NavigatorState> navigatorKey` is declared in `lib/main.dart` and passed to all three `MaterialApp`/`CupertinoApp` instances. `NotificationService` holds a reference and calls `navigatorKey.currentState?.push(buildPlatformRoute(...))`.

### `InAppBannerOverlay` (`lib/ui/widgets/in_app_banner_overlay.dart`)

In-app slide-in notification banner. Wraps the home widget in `MeridianApp.build()` so it appears on every screen.

- **Mobile:** Full-width, anchored top, slides in from above using `SlideTransition`
- **Desktop (>1024 px):** Fixed-width (320 px), anchored top-right via `Positioned`
- Auto-dismisses after 4 seconds; swipe up to dismiss early; tap navigates to `MessageThreadScreen`
- Suppressed if `MessageThreadScreen` for that callsign is the current route (set via `NotificationService.setActiveThread`)

`InAppBannerController` is a `ChangeNotifier` that the overlay widget watches. Both it and `NotificationService` are added to the Provider tree in `main.dart`.

### `NotificationPreferences` (`lib/models/notification_preferences.dart`)

Immutable value object persisted to SharedPreferences (keys: `notif_channel_<id>`, `notif_sound_<id>`, `notif_vibration_<id>`). Defaults: all channels enabled; sound/vibration on for `messages` and `alerts`, off for `nearby` and `system`. `copyWithChannel`/`copyWithSound`/`copyWithVibration` return new instances; `NotificationService` holds the current instance and calls `notifyListeners()` after each update.

---

## Credential Storage (v0.13)

### SecureCredentialStore (`lib/core/credentials/`)

Platform-backed secure credential storage accessed via a clean abstract interface:

```dart
abstract interface class SecureCredentialStore {
  Future<String?> read(CredentialKey key);
  Future<void> write(CredentialKey key, String value);
  Future<void> delete(CredentialKey key);
  Future<bool> exists(CredentialKey key);
  Future<void> clear();
}
```

`CredentialKey` is a sealed class with a single member `aprsIsPasscode`. Keys are added only when a real credential is added — no placeholder slots.

**Platform backends** (via `flutter_secure_storage ^9.2.2`):

| Platform | Backend |
|---|---|
| Android | `EncryptedSharedPreferences` |
| iOS / macOS | Keychain |
| Windows | Windows Credential Manager |
| Linux | `libsecret` |
| Web | Encrypted IndexedDB (browser Web Crypto API) |

**Web caveat:** Web credential storage is not backed by a hardware security element. It is encrypted in browser storage, which offers lower tamper-resistance than native OS keystores. The web version says so in the About screen.

`FlutterSecureCredentialStore` is the production implementation. `FakeSecureCredentialStore` (in-memory `Map`) is used in unit tests to avoid platform channels.

The APRS-IS passcode migrated from plaintext SharedPreferences to `SecureCredentialStore` in v0.13. See ADR-047.

---

## Key Dependencies

| Package | Purpose |
|---|---|
| `flutter_map` | Map gestures, markers and tracks |
| `flutter_map_maplibre`, `maplibre` | Vector base map and offline areas (OpenFreeMap) |
| `flutter_blue_plus` | BLE transport (KISS/BLE) |
| `flutter_libserialport` | USB serial transport (KISS/USB) |
| `geolocator` | GPS/location access for beaconing (added v0.5) |
| `flutter_foreground_task` | Android foreground service keepalive (added v0.7) |
| `permission_handler` | Android permission requests (background location, notifications); iOS background location check (added v0.7, upgraded ^12.0.1 in v0.9) |
| `live_activities` | iOS Live Activity bridge — Dart → ActivityKit → Lock Screen / Dynamic Island (added v0.9). Its Android half needs Firebase, which `android/app/build.gradle.kts` leaves out |
| `flutter_local_notifications` | System notification dispatch on Android, iOS, and macOS; inline reply via RemoteInput/UNTextInputAction (added v0.11) |
| `local_notifier` | Desktop system tray toast notifications on macOS, Windows, and Linux (added v0.11) |
| `provider` | ChangeNotifier wiring throughout service layer |
| `flutter_secure_storage` | Platform-backed credential storage — Android EncryptedSharedPreferences, iOS/macOS Keychain, Windows Credential Manager, Linux libsecret (added v0.13) |
| `drift` / `drift_flutter` | Type-safe SQLite persistence for stations, position history, packets, conversations, messages, and bulletins; multi-isolate via `DriftIsolate` + `IsolateNameServer` (added v0.19, ADR-067) |
| `shared_preferences` | Flat settings, onboarding state, group subscriptions, beaconing config (structured/volumetric data moved to drift in v0.19) |
| `dynamic_color` | Android 12+ wallpaper-derived ColorScheme |
| `material_ui` / `cupertino_ui` | Material and Cupertino widget libraries, imported in place of `package:flutter/material.dart` / `cupertino.dart` (ADR-072) |

**Licenses:** Flutter collects those of Dart packages. `lib/config/bundled_licenses.dart` adds the rest from
`assets/licenses/`, and `maplibre_native` adds those of the map engine. After adding a plugin with native libraries, check
whether `android.txt` still covers them.

No third-party APRS or AX.25 libraries — parsing is implemented in-house in the Packet Core.
