# Girafana

Native SwiftUI app for iPhone, iPhone Duo, iPad, macOS, and Apple TV (a wallboard that rotates through dashboards; plus iOS/iPadOS WidgetKit extensions) connecting directly to any self-hosted Grafana OSS instance over its HTTP API (`/api/ds/query`, Alertmanager, Prometheus rules, and Loki datasource proxy), with zero WebViews and no image renderer.

## Features
- **Multi-Server Support:** Connect multiple Grafana instances (e.g. Production, Staging, Homelab) with isolated Keychain tokens, per-server favorites, instant switching from the toolbar or macOS Menu Bar, and cross-server background alert monitoring.
- **Batched native dashboard rendering:** Executes panel queries grouped by datasource in parallel via `POST /api/ds/query` and renders `stat` (with inline sparklines and multi-series status pills), radial `gauge`, horizontal `bargauge`, `piechart` donut (`SectorMark`), `timeseries` (interactive scrubbing + area gradients + bars), aligned `table` (with row inspector), and `logs` panels natively.
- **Display & Layout configuration:** Customize Text Size (`Compact`, `Standard`, `Large`, `Wallboard`), Layout Density, Grid Columns, Appearance (`System`, `Light`, `Dark`), and Stat Sparklines directly from any dashboard toolbar (`AA`) or Settings.
- **Automatic Dashboard Rotation:** Cycle through all dashboards or favorites on a configurable timer (`15s` to `5m`) with pause/skip controls, countdown progress bar, and optional keep-screen-awake for desk stands and wallboards.
- **Native macOS app & Menu Bar:** Built from the same SwiftUI codebase with a live Menu Bar alert monitor, keyboard shortcuts (`⌘R`, `⌘⇧R`, `⌘]`/`⌘[`, `⌘1`-`⌘4`), and background alert polling.
- **Alerts & Notifications:** Monitors both Grafana Alertmanager and Prometheus alert rules with live badges and native notifications.
- **Loki Logs Explorer:** Dynamic Level/Server/Unit filters, one-tap `Errors` and `Hide SSH` presets, structured JSON log rendering, Live Tail, and split-pane JSON inspection on wide screens.
- **Configurable Home Screen & Lock Screen Widgets:**
  - **Girafana Panels** (Small, Medium 2x2 up to 4 cards, Large 3x2 up to 6 cards): Pick different panels and time ranges per widget via Edit Widget, with tap-to-refresh and dashboard deep links.
  - **Girafana Alerts** (Home Screen + Lock Screen Circular, Rectangular, Inline): Live Grafana and Prometheus alert status.

## Sample Dashboards
- [girafana-showcase.json](dashboards/girafana-showcase.json): Test dashboard exercising every supported panel type and threshold state.
- [girafana-demo.json](dashboards/girafana-demo.json): Clean zero-PII demo dashboard (`Orbit Cloud · Production`) ready for screenshots and demos.

## Build it yourself
You can build Girafana from this repository and run it on your own devices. Girafana Pro is sold as an in-app purchase in the App Store version.

You need a Mac with Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), and an Apple account. With a free account, your build expires after 7 days and has no push notifications or iCloud sync. A paid Apple Developer account ($99 a year) removes these limits.

1. Use your own team and bundle IDs. In `project.yml`, set `DEVELOPMENT_TEAM` to your team ID. Then replace `app.girafana` with a prefix you own. This command does that and leaves the background task ID alone. Change `com.example.girafana` to your own prefix before you run it:

   ```sh
   perl -pi -e 's/app\.girafana(?!\.alertcheck)/com.example.girafana/g' project.yml
   ```

2. Run `xcodegen generate`, open `Girafana.xcodeproj` and run a scheme: `Girafana` for iPhone and iPad, `GirafanaMac` for Mac or `GirafanaTV` for Apple TV.
3. Pro features stay locked, because your build can't buy from the App Store. To use them in a Debug build, use Pro Entitlement Override in Settings > Developer (Debug).

### Instant Push
In your own build, Instant Push needs a paid Apple Developer account. Only an APNs key from the team that signs the app can push to it, so `relay.girafana.app` can't reach your build. Run your own relay in hosted mode with your own key:

1. Create an APNs key at [developer.apple.com > Keys](https://developer.apple.com/account/resources/authkeys/list).
2. Run [girafana-relay](https://github.com/girafana/girafana-relay) with `APNS_KEY_FILE`, `APNS_KEY_ID`, `APNS_TEAM_ID`, `APNS_TOPIC` (your app's bundle ID) and `RELAY_PUBLIC_URL` (the address where your devices and Alertmanager reach the relay). Its README lists every setting.
3. Set `defaultRelayURL` in `Girafana/PushRelay/PushRelayManager.swift` to that address and build again.

## Checks
`scripts/ci.sh` generates the Xcode project with XcodeGen, builds the iOS and Mac apps with their extensions and the Apple TV app, and runs the unit tests on a simulator of its own. CI runs it for every pull request and every push to `main` (`.github/workflows/ci.yml`). On a pull request from a fork, these checks run only after a maintainer approves the run.

## License
[MIT](LICENSE). The license doesn't cover the name Girafana or the giraffe logo. If you publish your own build, give it its own name and icon.
