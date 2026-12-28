# battle_host

[![style: very good analysis][very_good_analysis_badge]][very_good_analysis_link]
[![License: MIT][license_badge]][license_link]

The **simulation host** of Battle Team, a 3D, massive, persistent, real-time team battle
game: a native executable that runs whole battles in memory (stack decisions 1, 6 and 7 of
the plan).

- **One process, several battles**, each started from a setup (teams, sections, units and
  the battle's own settings), on maps loaded once and shared by every battle and every
  mover on them (Flyweight).
- **Lazy state with a slow tick**: a unit's AP are read at any time from its last update
  and the battle's recovery rate; idle units cost nothing, and time where no timer is due
  is skipped. Timers run from seconds to days.
- **A core without I/O**: it takes a `Clock`, the seeded random of
  [battle_rules](https://github.com/hawkbee1/battle_rules) and ports (`MapSource`,
  `ErrorReporter`, `WriteAheadLog`, `LogSink`, `SnapshotStore`). Adapters in
  `lib/src/adapters/` read the plan and the maps from disk, report errors to Sentry, write
  the write-ahead log to disk and keep logs and snapshots in Appwrite Storage.
- **Nothing acknowledged is lost** (stack decision 2): an order is acknowledged once its
  log entry is synced to the write-ahead log; every 10 seconds the new entries go up as
  one compressed batch, and every 5 minutes a snapshot. A stopped battle is recovered from
  its latest snapshot and the log after it, replayed and checked entry by entry.
- **Server-managed sections** look like any other (AI-06). Each of their units has a fire
  check every 30 minutes (AI-07); its `Fire` orders, like every order the server gives its
  sections, go through the command handler with the origin `server` and are logged.

The Appwrite adapters use the buckets `bt_battle_logs` and `bt_battle_snapshots` of hawkbee's
`backend/appwrite.config.json`. Their contract tests on the local Appwrite are opt-in: tag
`appwrite`, with `APPWRITE_API_KEY` set (`dart_test.yaml`).

```sh
dart run battle_host run --plan <apps/battle_team/plan> --maps <built maps> --map <id> \
  [--days 1] [--seed 1] [--teams <count>]
```

`run` starts the process, loads the map and runs one battle with no order for the
simulated days, one commander per team. Errors go to Sentry when `SENTRY_DSN` is set
(`SENTRY_ENVIRONMENT`, `development` by default), to the error output otherwise. Maps are
built by [battle_map](https://github.com/hawkbee1/battle_map)'s `build_map`.

## Hosting

```sh
battle_host serve --plan <plan> --maps <built maps> --map <id> [--map <id>...] \
  --data <write-ahead logs> [--host-id <id>] [--port 8080] \
  [--public-address <url>] [--poll 10] [--lease 60]
```

`serve` is the process of one container. It prepares the path searches of its maps, then
every `--poll` seconds runs the battles placed on it and reports those that ended
(`BattlePlacement`, over hawkbee's `bt_battles`, `bt_battle_seeds`, `bt_battle_results`,
`bt_sections`, `bt_section_kept`, `bt_wars`, `bt_guilds` and `bt_hosts` tables):

- **Address**: it writes its `--public-address` and the time in its `bt_hosts` row. Clients
  ask the `bt_battle_host` function for the address of their battle's host; `bt_hosts`
  grants no client any permission. Live, the address is the host's `https://` name behind
  the reverse proxy that ends TLS; by default it is `http://<host-id>:<port>`, its name on
  the Docker network.
- **Placement**: it claims each `running` battle of its maps whose row has no `host`, or
  names a host whose `bt_hosts` row is older than `--lease`, by writing its `--host-id` (the
  container's `HOSTNAME` by default), and runs the battles that name it: recovered from
  their snapshot, or started from their rows. Its seed comes from `bt_battle_seeds`, which
  grants no client any permission: every signed-in account reads `bt_battles`, and with the
  seed a player could foresee the battle's draws. What each section keeps (money, spare
  weapons, units) comes from `bt_section_kept`, which grants none either: every signed-in
  account reads `bt_sections`, and other sections' units are hidden (decision 232). A
  battle it claims starts from its uploads,
  its own write-ahead log of it discarded. A battle it runs whose row names another host
  has moved: it stops running it, and its sockets close so that their clients look again.
- **End**: once a battle has a winner, its `BattleResult` goes to `bt_battle_results`,
  which grants no client any permission (it holds every section's units, decision 232).
  Then an update of its row sets status `ended` and the winner, which triggers the
  `end_battle` function; that function reads the result.

Every battle advances each second. Players and AI agents reach the endpoints on `--port`
(`GET /v1/socket`, `POST /v1/battles/<battle>/commands`). SIGTERM (`docker stop`)
snapshots every battle, waits for the uploads, then lets go of the battles all uploaded
and deletes its `bt_hosts` row, so that another container takes them at its next look.
Appwrite comes from `APPWRITE_ENDPOINT`, `APPWRITE_PROJECT_ID` and `APPWRITE_API_KEY`
(tables and storage scopes).

The Docker image is the AOT executable, the plan's data and the maps, on the Dart runtime
files (any linux/amd64 host):

```sh
# in the hawkbee checkout
docker/prepare.sh saint_lo saint_lo_1km mesnil_au_grain voiteur arlay charezier la_trinite vescles vieux
docker build -f docker/Dockerfile -t battle_host build/docker
APPWRITE_API_KEY=<key> docker compose -f docker/compose.yaml up -d
```

`docker/compose.yaml` runs two containers on the local Appwrite's network (`hermes-net`,
endpoint `http://appwrite-traefik/v1`), each on port 8080: `host-saint-lo` for `saint_lo`
its 1 km playtest slice `saint_lo_1km`, the 500 m map `mesnil_au_grain` and `voiteur`
(10 × 10 km around Voiteur shrunk to 1 km), published as 8081, and `host-3x2` for the
five 3 × 2 km maps (`arlay`, `charezier`, `la_trinite`, `vescles`, `vieux`), published as
8083. Every map a container serves must be in the image; keep each container's `/data`
volume. Its comments say how to reach the containers from the LAN and how to start a spare
container of `host-saint-lo`'s maps.

## Battle log

```sh
APPWRITE_ENDPOINT=… APPWRITE_PROJECT_ID=… APPWRITE_API_KEY=… \
  dart run battle_host log <battle>
```

prints a battle's log from `bt_battle_logs` as players will read it (`BattleLog` of
battle_stats), one row per line, tab-separated: date and time, battle time, player,
section, unit, unit type, action, result, origin and sequence number. It is for
development: with the server's key it shows every event, unfiltered by what each section
saw. Logs written before the start entry carried `BattleStartTime` have no date and time.

What players read is cut per section (M7.18): at each flush the update stream records, for
every section, what it learned of each logged entry, by the visibility of its updates
(`Battle.learned`, kept in the snapshots; a recovery records the replayed entries again).
When a battle has ended, `BattlePlacement` writes each section's log (`BattleLog.section`,
as `LogLine`s, one JSON object a line, gzip) to `bt_battle_logs` under
`sectionLogFileId(battle, section)`, before the battle's result. Players never read the
bucket: the `bt_battle_log` function reads their own section's file for them.

## Load test

`bin/load_test.dart` plays a 1,000-unit battle on a real map over a simulated day through
the host's one entry (`package:battle_host/load.dart`), and prints one machine-readable
line for each of P-01, P-02 and P-03 of the plan's `performance-tests.md`:

```sh
dart compile exe bin/load_test.dart -o /tmp/load_test
/tmp/load_test [--map saint_lo] [--units 1000] [--hours 24] [--battles 1] \
  [--server-managed 0] [--wal <folder>]
```

## Recorded streams

`tool/record_streams.dart` plays the scripted battle of the tests and writes what the
host sends each section, and its whole view at the end, to `battle_client`'s
`test/fixtures/streams/`. Run it again when a message or the update stream changes:

```sh
dart run tool/record_streams.dart
```

## Part of hawkbee

This repository is a git submodule of the
[hawkbee](https://github.com/hawkbee1/hawkbee) monorepo and **only builds inside
it** (pub workspace, `resolution: workspace`):

```sh
git clone --recurse-submodules https://github.com/hawkbee1/hawkbee.git
cd hawkbee && flutter pub get
```

The tests read the game data from the plan in that checkout
(`apps/battle_team/plan/data`) and build `battle_map`'s test map.

[license_badge]: https://img.shields.io/badge/license-MIT-blue.svg
[license_link]: https://opensource.org/licenses/MIT
[very_good_analysis_badge]: https://img.shields.io/badge/style-very_good_analysis-B22C89.svg
[very_good_analysis_link]: https://pub.dev/packages/very_good_analysis
