# Meridian APRS — Roadmap

Each milestone represents a shippable increment with a focused scope. Features deferred beyond v1.0 are tracked in `docs/FUTURE_FEATURES.md`.

---

## Status

| Milestone | Focus | Status |
|---|---|---|
| v0.1 — Foundation | Flutter scaffold, map rendering, APRS-IS connection, basic station display | ✅ Complete |
| v0.2 — Packets | AX.25/APRS parser, packet log view, symbol rendering | ✅ Complete |
| v0.3 — TNC | KISS over USB serial, desktop platforms first | ✅ Complete |
| v0.4 — BLE | KISS over BLE, mobile platforms; KissTncTransport interface; TransportManager | ✅ Complete |
| v0.5 — Beaconing & Messaging | Manual/Auto/SmartBeaconing, one-to-one APRS messaging with retry, RF/APRS-IS TX toggle, My Station settings | ✅ Complete |
| v0.6 — Connection UI | Connection screen overhaul, segmented APRS-IS/BLE TNC/Serial TNC tabs, map polish | ✅ Complete |
| v0.7 — Android Background | MeridianConnectionService foreground service, persistent notification, bg packet capture + beaconing, auto-reconnect | ✅ Complete |
| v0.8 — Platform Parity | iOS Cupertino audit, Stadia Maps tile swap (TileProvider abstraction) | ✅ Complete |
| v0.9 — iOS Background | iOS background beaconing — background location + Live Activity | ✅ Complete |
| v0.10 — Map Experience | Viewport-adaptive APRS-IS filter, configurable time filter, track history polylines, map filters UI | ✅ Complete |
| v0.11 — Notifications | Background notifications, in-app banner system, notification preferences | ✅ Complete |
| v0.12 — Onboarding | BLE pairing flow in onboarding, APRS-IS connection before map, GPS centering on first launch, symbol picker + comment + location setup | ✅ Complete |
| v0.13 — Security | Passcode secure storage, APRS-IS filter configuration | ✅ Complete |
| v0.14 — Base-Callsign Matching | Capture-always cross-SSID message matching, addressee badges, conversation grouping | ✅ Complete |
| v0.17 — Groups & Bulletins | APRS group messaging (CQ/QST/ALL/custom), bulletins (BLN0-9 + named), matcher precedence, messaging tab restructure | ✅ Complete |
| v0.18 — Foundations | Architecture, testing, and dependency foundations that unblock subsequent performance, polish, and launch work | ✅ Complete |
| v0.19 — Performance | Performance pass — Selector adoption, MapScreen rebuild fix, ListView hygiene, SQLite spike, battery / memory / throughput baselines | ✅ Complete |
| v0.20 — BLE Plugin Replacement | Replaced `flutter_blue_plus` with `universal_ble` (BSD-3-Clause) behind the `BleDeviceAdapter` seam (#114, ADR-068) | ✅ Complete |
| v0.21 — Classic Bluetooth SPP | Classic Bluetooth SPP transport for KISS TNCs (ADR-069). Android shipped & hardware-validated on a TH-D75; desktop (Linux/Windows/macOS) carried forward to a follow-on phase; iOS excluded by platform restriction | ✅ Android shipped |
| v0.22 — Polish & A11y | Pre-launch polish — accessibility audit, iOS adaptive widget consistency, screen refactors, remaining widget tests; messaging / APRS-IS / TNC reliability fixes | ✅ Complete |
| v0.23 — Offline Maps | Saved map areas for portable / field / SAR use without cell service, on OpenFreeMap vector maps (ADR-078) | ✅ Complete |
| v0.24 — Backup & Restore | Working system backups on Android and iOS, and a backup file that needs no account or server | ✅ Complete |
| v1.0 — Launch | Final release pipeline — Android signing, iOS App Group, release-build CI, physical-device validation, tocall bump, store submission | — |

> **v0.15 and v0.16 numbers are skipped.** They were used historically as the "Battery & Performance" and "Bug Triage" milestones; the 2026-04-25 reorganization split that scope across v0.18/v0.19/v0.20 and the numbers are not reused.

---

## Milestone Detail

### ~~v0.9 — iOS Background Beaconing~~ ✅

Bring iOS to parity with Android's background beaconing capability.

- ✅ Background location permission handling (`_IosBackgroundLocationPrompt` in settings, `IosBackgroundService._requestBackgroundLocationIfNeeded`)
- ✅ Background packet capture while app is backgrounded (`voip` + `bluetooth-central` UIBackgroundModes keep process alive)
- ✅ Position beaconing while backgrounded (`location` UIBackgroundMode + "Always" permission; `BeaconingService` continues on main isolate)
- ✅ Live Activity for persistent status on the Dynamic Island / Lock Screen (`live_activities` package, `MeridianLiveActivity` extension)
- ✅ Auto-reconnect for APRS-IS and BLE TNC transports in background (`ReconnectableMixin` on both connection types)

⚠️ **Apple Developer Portal prerequisite:** App Group `group.com.meridianaprs.meridianAprs` must be created and enabled on both `com.meridianaprs.meridianAprs` and `com.meridianaprs.meridianAprs.MeridianLiveActivity` before Live Activities function.

---

### ~~v0.10 — Map Experience~~ ✅

Make the map functional at real-world scale with adaptive data fetching, time-bounded display, and track history.

- ✅ Viewport-adaptive APRS-IS server-side filter — bounding box (`b/`) derived from visible map bounds with 25% padding and a 50 km minimum floor; replaces fixed 100/150 km radius filters; 500ms debounce on camera idle
- ✅ Configurable time filter for stale station pruning — default 1 hr, hard-cut (stations older than the window are removed from the map and station list); prune runs every 60s and immediately on setting change
- ✅ Track history per station ��� `TimestampedPosition` list per station (capped at 500 entries); position history polylines on the map, bounded by the active time filter window
- ✅ Map filters UI — time window picker and show/hide tracks toggle, accessible from the map screen via a filter FAB (mobile) or toolbar button (tablet/desktop); active filter chip shown on map surface when non-default window is set; Map section in Settings screen with time filter picker

---

### ~~v0.11 — Notifications~~ ✅
Keep operators informed when Meridian is in the background.

- ✅ `NotificationService` — main-isolate dispatch to `flutter_local_notifications` (Android/iOS/macOS) and `local_notifier` (Windows/Linux)
- ✅ Four notification channels registered: `messages`, `alerts`, `nearby`, `system`
- ✅ Android `BigTextStyle` single + `InboxStyle` grouped (3+ conversations) notifications
- ✅ Android inline reply via `RemoteInput` action; terminated-app replies via SharedPreferences outbox
- ✅ iOS inline reply via `UNTextInputAction` / `DarwinNotificationCategory`; foreground delivery via `presentAlert: true`
- ✅ `InAppBannerOverlay` at app root — slide-in banner with callsign/preview/timestamp; full-width mobile, 320 px top-right desktop
- ✅ Banner suppressed when `MessageThreadScreen` for that callsign is active
- ✅ `NotificationPreferences` model — per-channel enabled/sound/vibration, persisted to SharedPreferences, default-on for messages+alerts
- ✅ Notifications settings section — per-channel toggles with sound/vibration sub-toggles (mobile only)
- ✅ Cold-start navigation via `getNotificationAppLaunchDetails()` post-frame
- ✅ Global `navigatorKey` wired to all three `MaterialApp`/`CupertinoApp` variants
- ✅ Nav badge persistence verified (no-op: `unreadCount` was already serialized in `MessageService`)
- ✅ Unit tests: `NotificationPreferences` round-trip, banner dispatch logic, inline reply routing, reply outbox drain
- ✅ ADRs 035–038 in `docs/DECISIONS.md`

---

### ~~v0.12 — Onboarding Improvements~~ ✅

Made the first-launch experience complete and self-sufficient.

- ✅ 7-step onboarding flow: Welcome → License Status → Callsign+SSID → Location → Station Identity → Connection → Beaconing
- ✅ BLE TNC selection in onboarding triggers BLE pairing flow (`BleScannerSheet` reused)
- ✅ APRS-IS selection initiates connection before landing on map
- ✅ GPS permission request in Location step; `LocationPickerScreen` fallback if denied
- ✅ Symbol picker and comment field (36-char cap) in Station Identity step
- ✅ `isLicensed` field added to `StationSettingsService`; unlicensed path skips callsign + beaconing steps
- ✅ `TxService` hard-rejects TX when `isLicensed == false`; `AprsIsConnection` uses N0CALL/-1
- ✅ Messaging compose/reply disabled when unlicensed
- ✅ `SymbolPickerDialog` extracted to `lib/ui/widgets/` for reuse across onboarding and settings
- ✅ Existing-user migration guard: pre-v0.12 users with callsign set skip onboarding
- ✅ Persistence unification: all fields committed via `StationSettingsService` setters immediately on advance
- ✅ ADRs 042–045 in `docs/DECISIONS.md`

---

### ~~v0.13 — Security~~ ✅

Harden credential handling and network filtering.

- ✅ `SecureCredentialStore` abstraction backed by `flutter_secure_storage` — Android `EncryptedSharedPreferences`, iOS/macOS Keychain, Windows Credential Manager, Linux libsecret, web encrypted IndexedDB
- ✅ APRS-IS passcode migrated from plaintext SharedPreferences to platform secure storage; `_keyPasscode` removed from `StationSettingsService`
- ✅ `ConnectionCredentials` value object introduced in Connection Core — removes `StationSettingsService` upward-layer import from `AprsIsConnection` (audit #45)
- ✅ `LatLngBox` replaces `LatLngBounds` in `AprsIsConnection.updateFilter` — removes `flutter_map` UI-layer dependency from Connection Core (audit #45)
- ✅ `AprsIsFilterConfig` / `AprsIsFilterPreset` model — Local / Regional / Wide / Custom presets; pad fraction + minimum radius; no station-window (client-side time filter covers that)
- ✅ APRS-IS Filter Settings section (`lib/screens/settings/sections/aprs_is_filter_section.dart`) — `SegmentedButton` preset selector + collapsible Advanced sliders
- ✅ `SettingsScreen` section split — 1,823-line file extracted to per-section files in `lib/screens/settings/sections/` (audit #42)
- ✅ `TxTransportPref` enum fully removed — `TxService` routing is unconditional Serial > BLE > APRS-IS per ADR-029; per-message IS/RF toggle removed from `MessageThreadScreen` (audit #48)
- ✅ Android foreground service `foregroundServiceType` aligned with ADR-025 — `connectedDevice` added alongside `dataSync|location`; `FOREGROUND_SERVICE_CONNECTED_DEVICE` permission declared (audit #44)
- ✅ ADRs 047–052 in `docs/DECISIONS.md`

---

### v0.14 — Base-Callsign Message Matching

Operators running multiple SSID stations can receive and display messages addressed to any SSID of their callsign.

- Capture-always architecture: all messages to any SSID of the operator's base callsign are persisted regardless of display preferences
- `showOtherSsids` toggle (default off) — controls conversation list and thread visibility; toggling is instant and non-destructive
- `notifyOtherSsids` toggle (default off, dependent on `showOtherSsids`) — controls OS notifications for cross-SSID messages
- Cross-SSID notification copy: `W1ABC-9 → your -7: <body>` makes the mismatch explicit
- Addressee badge on incoming bubbles when `addressee ≠ currentStation` — subdued chip showing `→ -7`
- Conversation-list grouping by base callsign when 2+ threads share a base call — non-collapsible group headers with aggregated unread count
- ACK behavior unchanged: exact-match only, always; cross-SSID messages are never ACKed
- New Settings → Messaging category with both toggles and live-interpolated helper text
- `stripSsid` / `normalizeCallsign` utilities in `lib/core/callsign/` (APRS `-0` equivalence handled)
- ADR-054 in `docs/DECISIONS.md`

---

### v0.17 — Groups & Bulletins

Protocol-complete APRS messaging — group messages (`CQ`, `QST`, `ALL`, custom clubs) and bulletins (`BLN0`–`BLN9` general, `BLN*NAME` named), with a matcher precedence that keeps ACK correctness intact. See `docs/milestones/v0.17-groups-and-bulletins.md` for the per-PR breakdown.

- Addressee matcher with load-bearing precedence order **Bulletin → Direct → Group** (ADR-055) — a direct message to a specific SSID must always resolve as direct even when the group name happens to be a prefix of that callsign
- Group subscriptions (built-in `ALL`/`CQ`/`QST` seeded idempotently, plus custom) with per-group `notify` / `matchMode` / `replyMode` — pure client-side filter, no server protocol
- Bulletin receive store with `(source, addressee)`-keyed upsert, retention sweeper, transport union (`RF` ∪ `APRS-IS`)
- Outgoing bulletins with fixed-interval retransmission + initial pulse + max lifetime (ADR-057); edit body resets count; edit interval-only does not
- `BulletinScheduler` on the main isolate with an injectable clock; parallel 30 s bulletin timer in the background isolate reads `OutgoingBulletin` list from prefs each tick
- Messaging tab split into Direct / Groups / Bulletins via platform-adaptive segmented control (ADR-059); shared `ChatBubble` widget for visual parity across direct + group surfaces
- APRS-IS filter extension (ADR-058): `g/BLN0..9` always, `g/BLN*NAME` per enabled subscription, filter-rebuild on subscription change
- Client-side bulletin distance filter (haversine) against operator manual position; RF + named groups never distance-filtered
- New notification channels (built-in groups, custom groups, general bulletins, subscribed bulletin groups, expired) with broadcast-noisy defaults muted and explicit-subscribe defaults on
- ADRs 055 (matcher precedence), 056 (group architecture), 057 (bulletin transmission), 058 (filter + notifications), 059 (tab restructure), 060 (FGS type revert)

---

### v0.18 — Foundations

Architecture, testing, and dependency foundations that unblock the subsequent performance, polish, and launch work. Nothing here is user-visible on its own; all of it removes friction or risk from later milestones.

- ✅ Inject `Clock` abstraction so time-dependent logic is deterministic in tests (#43)
- ✅ Service-level test coverage for `BeaconingService` (#52)
- ✅ Service-level test coverage for `TxService` Serial > BLE > APRS-IS routing hierarchy (#60)
- ✅ BeaconFAB widget regression guard — pin start/stop semantics in auto/smart modes, long-press cooldown, "Xm ago" label (#86, split from #53)
- ✅ Dependency upgrade: `flutter_local_notifications` v18 → v21 paired with `desugar_jdk_libs` refresh (#54, absorbed #66)
- ✅ Pin `flutter_blue_plus` to v1.x — v2 is proprietary-licensed and GPL-incompatible (ADR-065, #55); replacement plugin tracked as a pre-1.0 blocker (#114)
- ✅ CI platform matrix — add Android / iOS / macOS / Windows builds alongside the existing Linux-debug build (#50)
- ✅ Architecture cleanup: remove double subscription to `conn.lines` between `main.dart` and `ConnectionRegistry` (#56)

---

### v0.19 — Performance

Performance pass — measurable baselines and the structural fixes that move the needle. Battery, memory, and packet throughput each get a baseline so v1.0 has a defensible "good enough" answer.

- ✅ MapScreen rebuild fix (#51) — the per-packet `setState` in `_rebuildMarkers` is gone; render state (markers, polylines, counts, nearest WX) lives in a `ValueNotifier<MapRenderData>` threaded down to `MeridianMap`, where only the marker / polyline / overlay-chip leaves rebuild via `ValueListenableBuilder`. `MapScreen.build()` now reads display settings via `context.select` (not `watch`), so the scaffold, AppBar, FABs, and filter chips no longer rebuild on packet receipt. Also fixed the undebounced per-packet clustering: the `StationService` listener now diffs display settings and ignores packet-only notifies. Guarded by `test/widget/map_rebuild_hygiene_test.dart`, which pumps a packet burst and asserts the `MeridianMap` widget instance survives (chrome did not rebuild) while the marker layer grows — failing if a per-packet `context.watch` is ever reintroduced into the chrome. Remaining manual check: DevTools rebuild-count verification against a live feed on a device.
- ✅ Selector convention (#57) — documented `Selector` / `context.select` / `context.read` convention (comment block in `mobile_scaffold.dart`); narrowed the over-broad `context.watch<ConnectionRegistry>()` in the mobile + tablet scaffolds to a `(status, isAnyConnected)` record select, matching the existing desktop pattern. Audit confirmed the rest of the UI layer already uses `select`/`read` correctly.
- ✅ Non-builder `ListView` sweep (#58, absorbed #64) — PacketLogScreen packet list extracted into its own `_PacketList` `StatefulWidget` so incoming packets no longer re-inflate the filter chips. SettingsScreen category list (≤10) and PacketDetailSheet field rows (~25, modal) documented as intentionally eager.
- ✅ SQLite / drift evaluation spike (#87) — graduated from a decision doc into a full implementation (ADR-067). drift now backs stations, position history, packet log, conversations + message entries, and incoming + outgoing bulletins; multi-isolate access via `DriftIsolate` + `IsolateNameServer` resolves the ADR-057/061 foreground/background state drift. Configurable message/packet/station retention; per-DAO + cross-isolate integration tests.
- ⏭️ Background service battery drain — profiling report on Android + iOS, plus go/no-go on optimization sub-tasks (#88) — **deferred to post-v1.0** (needs real-world usage data)
- ⏭️ Memory audit — stress-test station count target (5k stable), identify allocation hotspots, document baseline (#89) — **deferred to post-v1.0**
- ⏭️ Packet processing throughput — establish baseline at ≥5 packets/second sustained, identify bottlenecks (#90) — **deferred to post-v1.0**

> v0.19 closed out with the structural fixes shipped (#51/#57/#58) and the drift persistence spike landed (#87). The three profiling-baseline items (#88/#89/#90) are deferred to the **post-v1.0** milestone, since meaningful baselines need real-world usage data after launch.

---

### v0.20 — BLE Plugin Replacement ✅ Complete

Replaced `flutter_blue_plus` (FBP) with **`universal_ble` ^2.0.0** (BSD-3-Clause, GPL-v3 compatible) — the follow-on to ADR-065, which pinned FBP to v1.x because v2 relicensed to a GPL-incompatible commercial license. See **ADR-068** for the full record.

The `BleDeviceAdapter` interface in `lib/core/transport/ble_tnc_transport_impl.dart` was rebuilt plugin-type-free; the swap landed there plus `lib/core/connection/ble_connection_impl.dart` (the connection layer's public API took a `BluetoothDevice` → now a `String deviceId`) and `lib/ui/widgets/ble_scanner_sheet.dart`.

Delivered:

- ✅ Audited FBP type leaks — found FBP reached **5 files** (not the assumed 2): the adapter, the scanner, the connection layer's public API + `transportFactory` hook, and both platform stubs
- ✅ Selected `universal_ble` (six-platform support; BSD-3-Clause). Alternatives (`flutter_reactive_ble` — no desktop; FBP fork — maintenance burden; `bluetooth_low_energy` — smaller community) recorded in ADR-068
- ✅ Rebuilt `BleDeviceAdapter` as a plugin-agnostic seam (neutral `BleGattService`/`BleLinkState`/`String` UUIDs); production impl `UniversalBleDeviceAdapter` uses universal_ble's per-device streams
- ✅ Connected-path now fully unit-tested through the fakeable seam (subscribe / notification RX / chunked TX); all tests green
- 🔶 Hardware validation — **partial (Android complete, iOS pending)**: Mobilinkd TNC4 (Android) and BTECH UV-Pro (Android) verified for scan / connect / TX beacon → aprs.fi; Mobilinkd TNC4 (iOS) still to validate. Checklist in ADR-068; tracked in #114
- ✅ ADR-068 documents the chosen plugin, the seam rebuild, dropped capabilities (`clearGattCache`, `requestConnectionPriority`), the MTU strategy, and the `autoConnect` Windows/Linux gap
- Tracked at #114; pre-1.0 blocker

---

### v0.21 — Classic Bluetooth SPP ✅ Android shipped

Classic Bluetooth SPP added as a fourth transport alongside APRS-IS, BLE TNC, and Serial TNC (ADR-069). Unlocks a meaningful slice of installed-base hardware — APRS-capable HTs and mobiles with built-in or add-on classic Bluetooth, and older Bluetooth-equipped TNCs that predate BLE.

**Critical platform caveat (documented in ADR-069):** iOS does not allow third-party apps to speak Classic Bluetooth SPP to non-MFi-certified accessories. This is a platform restriction, not a Meridian limitation:

- Android — shipped (v0.21)
- Linux, Windows, macOS — implementable; carried forward to the desktop follow-on phase
- iOS — not possible from the app; iOS users with classic-BT-only hardware need an external BLE↔Classic bridge

**Approach (ADR-069):** a thin native Kotlin platform channel (`meridian/classic_bt` + RX `EventChannel`) opening an RFCOMM socket over the standard SPP UUID, rather than a Flutter plugin — no maintained GPL-compatible Classic-SPP plugin exists, and a native channel is the only desktop path anyway. SPP is the **serial twin** of `SerialConnection`: a raw byte stream through the shared, transport-agnostic `KissFramer`, not the BLE/GATT model.

Shipped (Android):

- `ClassicBtTncTransport implements KissTncTransport` over a shared, single-sink `ClassicBtSppChannel`
- `ClassicBtConnection extends MeridianConnection with ReconnectableMixin` (active-polling reconnect, like Serial)
- `ConnectionType.classicBtTnc` / `PacketSource.classicBtTnc` (append-only); TX hierarchy now Serial > Classic > BLE > APRS-IS
- Merged "Bluetooth" segment in the Connection screen with a `[BLE | Classic]` `ChoiceChip` sub-selector; paired-device picker (no in-app scan — OS owns pairing); runtime `BLUETOOTH_CONNECT` request + legacy `BLUETOOTH` (`maxSdkVersion=30`)
- Reuses existing KISS framing, AX.25 decode, beaconing, and `ReconnectableMixin`
- **Hardware-validated on a Kenwood TH-D75:** RX in packet log, TX beacon keys the radio (confirmed on aprs.fi), background reconnect + background RX after screen lock

> **Radio setup note (TH-D75 and similar built-in TNCs):** the internal TNC only forwards decoded packets over KISS when it is in **KISS mode (e.g. "KISS 12")** *and the radio's own beaconing (BCON) is off* — with BCON on, the radio keeps the data path for its own APRS engine and won't pass frames to the host.

Deferred to the desktop follow-on phase (was Phase 3):

- Desktop Classic BT (Linux BlueZ/D-Bus first, then Windows/macOS) and enabling desktop BLE in the same validation pass — see [Future Features](FUTURE_FEATURES.md). Plan-mode required before that native work.

---

### Telemetry (interstitial, between v0.21 and v0.22)

Not a numbered milestone — a focused protocol-decoding effort delivered in two units.

- **Unit 1 — decode (shipped, #131/#132):** `T#` telemetry data reports, third-party traffic (`}`) unwrapping, positioned weather (`_` symbol), queries (`?`), capabilities (`<`), and Kenwood TH-D75 Mic-E device ID. Test fixtures anonymised to `N0CALL`-style placeholders.
- **Unit 2 — definitions (shipped, ADR-070):** PARM/UNIT/EQNS/BITS parsed into a distinct `TelemetryDefinitionPacket` (kept out of the message/conversation pipeline), accumulated per station by a drift-backed `TelemetryService`, and correlated to data reports (`addressee` ↔ `source`, SSID-specific). The packet detail sheet now renders labelled, EQNS-scaled, unit-tagged channels with a raw-number fallback. Introduced the app's first schema migration (v1 → v2, additive `telemetry_definitions` table).

---

### v0.22 — Polish & A11y ✅ Complete

Pre-launch polish, plus a reliability pass over messaging, APRS-IS, and the TNC connections.

Planned scope:

- ✅ Screen-reader pass — labels on map markers, clusters, the beacon button, connection status, and icon-only buttons; message banners are announced (#61). Not yet tried with TalkBack or VoiceOver
- ✅ Adaptive widget consistency — sliders, switches, spinners, and confirmation dialogs follow the platform; a test guards against regressions (#62). Not yet seen on an iPhone (#92)
- ✅ MapScreen helper extraction — `build()` went from ~380 lines to ~90 (#65)
- ✅ Widget tests — map, packet log, connection, settings, and messaging screens (#91)

Added along the way:

- **Messaging** — repeat ACKs and time-windowed duplicate handling (ADR-071), reply-ack IDs (#139), own-message echoes ignored (#117), failed group sends kept for resending (#159), duplicate bulletin sends stopped (#124)
- **APRS-IS** — survives malformed UTF-8 (#137), reconnects in the foreground (ADR-076), warns on a rejected login (#143), filter covers own callsign and groups (#141)
- **TNC** — UTF-8 text on RF (ADR-077), multi-port KISS and line-noise handling (#144), shared AX.25 frame building (#145), BLE pairing prompts and recovery (#157, #176)
- **Android** — background beacons go through `TxService` (ADR-075), built-in Kotlin (ADR-074), truthful background notification (#158)
- **Performance** — `StationService` no longer re-reads all history on every packet (#140)

---

### v0.23 — Offline Maps ✅ Complete

Save map areas for portable / field / SAR use without cell service. The map moves from Stadia raster tiles to OpenFreeMap vector tiles, whose terms allow it (ADR-078). Every platform except web gets offline areas.

In order:

- ✅ Keep downloaded areas working after OpenFreeMap publishes new data (#189)
- ✅ Switch the main map and location pickers to OpenFreeMap; remove Stadia and its API key (#188)
- ✅ Download, view, and delete offline areas (#190)
- ✅ Outline saved areas on the map, offline-only setting, storage used and clearing (#191)

Tried on a Pixel 10 Pro (Android 17), including airplane mode. Checks on iPhone, desktop, web, and older Android phones move to v1.0 (#188).

---

### v0.24 — Backup & Restore ✅ Complete

Keep an operator's messages and settings safe when a phone is lost or replaced.

- ✅ Make the system backups on Android and iOS work — leave out map data, which can push the app over Android's 25 MB limit, and the passcode, which is tied to the old phone (#197)
- ✅ Back up to a file and restore from it, including between Android and iPhone; no account or server (#198)

Both tried on a Pixel 10 Pro. Checks on iPhone and desktop, and moving a backup between Android and iPhone, move to v1.0 (#92).

Also done along the way, for v1.0:

- ✅ Corrected the About screen, and fixed the open source licenses page, which showed an error since v0.23 (#205)
- ✅ Firebase left out of the Android app; nothing used it (#205)
- ✅ Weekly release builds in CI, with a check that the Android one starts (#63)

---

### v1.0 — Launch

The release milestone — release pipeline, store readiness, and final field validation. No new features, except blocking a station, which the stores expect.

- Android release signing config (replace debug keystore + gitignored `key.properties`) (#46)
- iOS Live Activity App Group portal setup — `group.com.meridianaprs.meridianAprs` on both Runner and `MeridianLiveActivity` bundle IDs (#47)
- ✅ Overnight background survival on Android — no 6-hour limit, beaconing resumes after a reboot, battery exemption offered in Settings and onboarding (#100)
- ✅ Release-build CI (#63). A signed iOS archive is still to be tried (#47)
- Physical iPhone 16 Pro validation — Cupertino tier visual audit, iOS background beaconing, Live Activity, BLE TNC pairing (#92)
- Map checks on iPhone, macOS, Windows, Linux, web, and older Android phones, including what the map shows without a Vulkan 1.1 driver (#188)
- Real-world Smart Beaconing drive test — validate cadence under mixed-speed driving, tune defaults if needed (#93)
- Version 1.0 and tocall bump — `APMDN0` → next-tier `APMDN?` allocation (#207; see Pending Items)
- Screen reader check with TalkBack and VoiceOver (#206)
- License notices — what is left is a decision on the APRS symbols (#205)
- Privacy policy (#201) and a basic website to publish it on (#202)
- Store listings (#203), and privacy and permission declarations (#204)
- ✅ Block a station (#217)
- ✅ APRS-IS only with a licensed callsign; a refused login is shown (#226)
- Final CI/CD and release pipeline review; App Store + Play Store submission

### Web App

Meridian in the browser at `app.meridianaprs.com`. Has no version number and does not hold up v1.0.

- ✅ The web version builds and starts, and the release builds check it (#214)
- ✅ Relay for APRS-IS, which also serves the app (#222, ADR-084)
- ✅ One tab at a time, and a way to block callsigns in the relay (ADR-086)
- Go through the app in the usual browsers, on computers and phones (#223)
- Publish it (#224)
- Before it is open to everyone: APRS-IS operators, privacy policy, limits, telling users what is different (#225)

> **v0.15 and v0.16 numbers are skipped** — see Status table.

---

## Backlog / Deferred

Items that were filed as issues but deferred without scheduling. Each is tracked in `docs/FUTURE_FEATURES.md` and re-graduates to a milestone when its trigger condition is met.

- **Feature flags scaffold** (formerly #49) — staged-feature configuration via `lib/config/feature_flags.dart`. Re-graduates when the first staged feature is scoped (Contacts, Digipeater, Weather, or Directed Queries).
- **CallsignDisplay seam** (formerly #59) — preemptive seam to centralize callsign rendering. Re-graduates when the Contacts feature is scheduled.

---

## Pending Items

- **Tocall:** `APMDN?` allocated via `aprsorg/aprs-deviceid` (2026-04-19, Hessu OH7LZB). `APMDN0` is the active tocall for v0.x. All `TODO(tocall)` markers removed; `AprsIdentity.tocall` is the canonical definition.
- **macOS/Windows serial TNC testing:** Deferred from v0.4. Still pending physical hardware validation.
- **Map hosting:** OpenFreeMap allows commercial use but guarantees no uptime. Before charging for the app, consider its paid plan or hosting the tiles ourselves (ADR-078).
- **APRS Symbol Icon Set:** Deferred from v0.10. Standalone `meridian-aprs-symbols` repo (CC BY 4.0) — style guide, SVG generation, Figma polish, sprite sheets, integration into Meridian. Schedule TBD.

---

*Last updated: 2026-12-31*