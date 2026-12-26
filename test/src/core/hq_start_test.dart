import 'package:battle_host/battle_host.dart';
import 'package:battle_map/battle_map.dart';
import 'package:battle_pathfinding/battle_pathfinding.dart';
import 'package:test/test.dart';

import '../../helpers/fixtures.dart';
import '../maps/saint_lo_test.dart' show builtMaps;

/// The fixture map's side, in cells of 2 m: 200 m square.
const _side = 100;

/// Its starting points, one per side, by team count.
const _starts = {
  2: [CellRef(5, 50), CellRef(95, 50)],
  3: [CellRef(5, 50), CellRef(95, 50), CellRef(50, 5)],
  4: [CellRef(5, 50), CellRef(95, 50), CellRef(50, 5), CellRef(50, 95)],
};

/// A flat map of [terrain], [_side] cells square, with a relic in the
/// middle.
SharedMap _fixture(String terrain) => SharedMap.load(
  id: 'square',
  host: HostMap(
    navigation: NavigationMap(
      cellSizeM: 2,
      width: _side,
      depth: _side,
      ground: List.filled(_side * _side, NavCell(height: 0, terrain: terrain)),
      waterTerrains: waterTerrainsOf(planData.terrain),
    ),
    objects: const {},
    hqStarts: _starts,
    relicStarts: const [CellRef(50, 50)],
  ),
  terrain: planData.terrain,
);

/// The valley setup on [mapId], with [teams] teams and [seed].
BattleSetup _setupOn(String mapId, {required int teams, int seed = 7}) {
  final setup = valleySetup(teams: teams);
  return BattleSetup(
    battleId: setup.battleId,
    mapId: mapId,
    seed: seed,
    settings: setup.settings,
    teams: setup.teams,
  );
}

/// The HQ cells of [battle], team by team.
List<CellRef> _hqCells(Battle battle) => [
  for (final team in battle.state.teams.keys) battle.state.hqOf(team)!.cell!,
];

/// The starting areas of [teams] teams on [map].
List<StartArea> _areasOf(SharedMap map, int teams) => startAreas(
  width: map.host.navigation.width,
  depth: map.host.navigation.depth,
  starts: map.host.hqStarts[teams]!,
  settings: planData.battle.hqStart,
);

/// Whether each HQ of [battle] is in its area and at a place an HQ may
/// start at.
void _expectInAreas(Battle battle, SharedMap map) {
  final cells = _hqCells(battle);
  final areas = _areasOf(map, cells.length);
  final ground = map.startGround(planData);
  for (final (index, cell) in cells.indexed) {
    expect(areas[index].contains(cell), isTrue, reason: '$cell');
    expect(ground.hqFits(cell, map.host.relicStarts), isTrue, reason: '$cell');
  }
}

void main() {
  group('HQ-01 decision 271 the HQ places drawn at the start', () {
    late MapLibrary built;

    setUpAll(() {
      built = MapLibrary(
        source: const DirectoryMapSource(builtMaps),
        terrain: planData.terrain,
      );
    });

    Battle startOn(SharedMap map, {required int teams, int seed = 7}) =>
        Battle.start(
          setup: _setupOn(map.id, teams: teams, seed: seed),
          map: map,
          definitions: planData,
        );

    test('two seeds on vieux give two pairs of places, each in its band '
        'and valid; one seed gives the same places twice', () {
      final map = built.load('vieux');
      final first = startOn(map, teams: 2);
      final second = startOn(map, teams: 2, seed: 8);

      _expectInAreas(first, map);
      _expectInAreas(second, map);
      expect(_areasOf(map, 2).map((area) => (area as StartBand).side), [
        MapSide.west,
        MapSide.east,
      ]);
      expect(_hqCells(second), isNot(equals(_hqCells(first))));
      expect(_hqCells(startOn(map, teams: 2)), equals(_hqCells(first)));
    });

    test('on mesnil_au_grain the west band is behind the river, where no '
        'pushed relic goes: the west HQ takes its starting point, the east '
        'one is drawn in its band', () {
      final map = built.load('mesnil_au_grain');
      final areas = _areasOf(map, 2);
      final ground = map.startGround(planData);

      for (final seed in const [7, 8]) {
        final [west, east] = _hqCells(startOn(map, teams: 2, seed: seed));

        expect(west, equals(map.host.hqStarts[2]!.first));
        expect(areas.first.contains(west), isFalse);
        expect(areas.last.contains(east), isTrue);
        expect(ground.hqFits(east, map.host.relicStarts), isTrue);
      }
    });

    test('3 and 4 teams take their own sides', () {
      final map = _fixture('grass');

      for (final teams in const [3, 4]) {
        final battle = startOn(map, teams: teams);

        _expectInAreas(battle, map);
        expect(
          _areasOf(map, teams).map((area) => (area as StartBand).side),
          MapSide.values.take(teams),
        );
        expect(_hqCells(battle), isNot(equals(_starts[teams])));
      }
    });

    test('5 teams on saint_lo are each in their circle', () {
      final map = built.load('saint_lo');
      final battle = startOn(map, teams: 5);

      _expectInAreas(battle, map);
      expect(_areasOf(map, 5), everyElement(isA<StartCircle>()));
      expect(_hqCells(battle), isNot(equals(map.host.hqStarts[5])));
    });

    test("an HQ takes the map's starting point when no draw is valid", () {
      final battle = startOn(_fixture('forest_floor'), teams: 2);

      expect(_hqCells(battle), equals(_starts[2]));
    });

    test('a battle restored from its snapshot, and one recovered from its '
        'log, has its HQs where they started', () async {
      final map = built.load('mesnil_au_grain');
      final battle = startOn(map, teams: 2);
      final restored = Battle.restore(
        decodeSnapshot(
          encodeSnapshot(battle.save(), startedAt: DateTime.utc(2026)),
          definitions: planData,
        ).memento,
        map: map,
        definitions: planData,
      );
      expect(_hqCells(restored), equals(_hqCells(battle)));

      final wal = MemoryWriteAheadLog();
      final logs = MemoryLogSink();
      final snapshots = MemorySnapshotStore();
      SimulationHost host() => SimulationHost(
        clock: ManualClock(DateTime.utc(2026)),
        maps: built,
        definitions: planData,
        reporter: RecordingErrorReporter(),
        wal: wal,
        logs: logs,
        snapshots: snapshots,
      );
      final first = host();
      final live = first.start(_setupOn(map.id, teams: 2));
      await first.settle();
      final recovered = await host().recover(live.id);

      expect(_hqCells(live), equals(_hqCells(battle)));
      expect(_hqCells(recovered), equals(_hqCells(live)));
    });
  });
}
