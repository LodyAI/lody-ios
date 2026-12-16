# UIKit smoke checks

The runner installs a signed native `Lody.app`, launches it with `--ui-verify`,
and opens independently resettable Debug scenes through `lody://debug` links.
There is no Metro server, React inspector or JavaScript UI bundle. Auth restoration,
OneSignal initialization and external networking are disabled in this mode.
Use these cases only for visual and interaction regressions. Exercise login, storage, sync, and recovery through [Self-Host E2E](../e2e/README.md).

## Run

Use Node 22 LTS, Xcode, AXe and ffmpeg. Install dependencies with `pnpm install`,
and `brew install xcodegen cmake`.
Generate with `pnpm prebuild`.

```sh
pnpm verify:simulator --name 'Native regression' -- bash -c '
  pnpm verify:build
  pnpm verify:ui --suite core --require-video --app /absolute/path/to/Lody.app
'
pnpm verify:ui --case create-parity --app /absolute/path/to/Lody.app
pnpm verify:ui --parallel --app /absolute/path/to/Lody.app
swift test --package-path packages/lody-core
```

`verify:build` prints the app path (`--json` returns structured output) and reuses
one Xcode DerivedData per checkout. Keep signing enabled. Never use a per-task
DerivedData or copy the checkout to a temporary directory. `verify:clean` reports
and reclaims leftover builds.

Omit `--udid` to lease a `Lody * Verify` Simulator. Build-plus-check commands share
`$LODY_VERIFY_UDID` inside `verify:simulator`. Parallel mode owns separate leases;
do not wrap it in a single-device lease. Explicit `--udid` is for caller-owned
simulators, including CI. Never create unmanaged local simulators.

The runner establishes the English software keyboard and offline baseline once
per batch, then launches a fresh app for each case. Run English only (`en`,
`en_US`). Individual cases default to light and dark; core suites default to light.
`--embedded` is accepted only for old callers and has no effect.

## Case inventory

The default phone run covers both batches. CI runs the two smaller core suites on a signed Release build.

| Selection           | Cases                                                                      |
| ------------------- | -------------------------------------------------------------------------- |
| `--suite core-home` | `navigation`, `home-grouping-crash`                                        |
| `--suite core-send` | `create-parity`, `create-composer-resize`, `send-scroll-normal`            |
| `--suite core`      | Both core suites                                                           |
| `--batch pages`     | Core Home plus `home-status-drag`, `morph`, `sheet-zoom-project`           |
| `--batch send`      | Core Send plus `create-keyboard`, `send-scroll-guide`, `send-scroll-queue` |
| iPad via `--case`   | `ipad-create`, `ipad-chrome`, `ipad-sidebar`                               |

`home-grouping-crash` (also in `pages`) launches the offline Home fixture with
`--ui-verify-sticky-groups`: 54 conversations across three projects. It switches
time/project/status grouping eight times while scrolled and checks that rows,
semantic headings and the app process survive. Run it in light and dark with:

```sh
pnpm verify:ui --case home-grouping-crash --require-video --app /absolute/path/to/Lody.app
```

`home-status-drag` uses AXe 2.1 or newer for `drag --hold`. It checks a straight
vertical drag within Focus, a drop onto an empty pin section, and the native menu
on a stationary long press. Run it with `--case home-status-drag --require-video`.

## Evidence and behavior

Each run writes `results.json`, environment/readiness timings, AX snapshots,
screenshots, per-case logs and video when requested. Missing scenes, timeouts and
missing required video fail the run. Review screenshots for visual correctness
and video for transitions; screenshot existence alone is not acceptance.

Use `UI.open_case` to enter fixtures, never scroll through the Debug menu. Batch
text entry; tap individual keys only when testing the key itself. Prefer observable
readiness over sleeps. Use `axe drag` for UIKit pan/edge gestures. Shared controls
must be exercised in every affected host.

Offline fixtures do not establish deployed Cloud/CLI compatibility, real APNs,
physical camera behavior or haptics. Those need separate app-authorized checks.
No desktop credentials, real turns or private user data belong in fixtures.

For visual/interaction requirement alignment only, export a finished run with
`acceptance-round.py` and ingest its claims through the acceptance tool. Ordinary
regression runs remain programmatic gates and are not ingested.
