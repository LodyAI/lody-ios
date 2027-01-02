# Native UI regression verification

The runner installs a signed native `Lody.app`, launches it with `--ui-verify`,
and opens independently resettable Debug scenes through `lody://debug` links.
There is no Metro server, React inspector or JavaScript UI bundle. Auth restoration,
OneSignal initialization and external networking are disabled in this mode.
These smokes cover native interaction and geometry only. Use the [self-host driver](../e2e/README.md) for end-to-end behavior.

## Run

Use Node 22 LTS, Xcode, AXe and ffmpeg. Install dependencies with `pnpm install`,
and `brew install xcodegen cmake`.
Generate with `pnpm prebuild`.

```sh
pnpm verify:simulator --name 'Native regression' -- bash -c '
  app=$(pnpm --silent verify:build) && pnpm verify:ui --suite core --require-video --app "$app"
'
pnpm verify:ui --case create-keyboard --app /absolute/path/to/Lody.app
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

## Case inventory

`run.py --help` lists the cases in `smoke_cases.py`. CI runs the light-only
`core-home` (navigation and grouping) and `core-send` (keyboard and normal send
scroll) suites. Use `--case` for light and dark recordings.

- The `pages` batch covers edge navigation, schedule cards, pinned headers during regrouping, status drags, creation morphs and project sheet zoom.
- `directory-browser` dismisses the home folder warning, opens two nested folders and checks the transition into a newly created folder.
- `output-card` checks that the task and changed-file chevrons line up inside the card, including the row with diff counts.
- `schedule-card` opens the same task from a chat receipt and the Schedules tab. It checks both return paths, leaving during a delayed load, retrying a failed load and opening the last chat.
- The `send` batch covers keyboard dismissal, switching computers with a prefilled PR draft (`create-overview`), composer resizing and send-scroll landing for normal, guide and queue modes. The preview keeps the submitted ID and author across Ack, queue and history. The checks follow the working timer, two independent Steer receipts and a single queued row through handoff.
- Run `ipad-sidebar`, `ipad-create`, `ipad-chrome`, `ipad-today-pin` and `pad-layout` individually to lease an iPad.

`pad-layout` checks rotation and size-class changes with a retained conversation,
its draft and sheets, and returns to Chats to exercise a row after each compact
handoff. Its width overrides preserve window bounds and do not simulate a held
resize handle. For window-resize changes, also enable Windowed Apps on a leased
iPad Simulator and record a physical corner drag across the compact/regular
boundary: enlarge then shrink without lifting, shrink then enlarge, and enlarge
then shrink with a release between them. Check Chats rows and Schedules after
release, including gestures that end on either side of the boundary. A live
process alone is insufficient: a detached list can leave an otherwise responsive
tab bar above blank content. AXe 1.8 derives landscape touch mapping from the app
window; use portrait hardware coordinates for this windowed check.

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
