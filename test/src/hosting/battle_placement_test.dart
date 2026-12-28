import 'dart:io';

import 'package:battle_backend/battle_backend.dart';
import 'package:battle_host/battle_host.dart';
import 'package:battle_protocol/battle_protocol.dart';
import 'package:battle_rules/battle_rules.dart';
import 'package:battle_stats/battle_stats.dart' show LogLine;
import 'package:hawkbee_schema/hawkbee_schema.dart';
import 'package:test/test.dart';

import '../../helpers/fixtures.dart';
import '../../helpers/orders.dart' show snapshotOf;

const String _battles = AppwriteIds.battlesTableId;
const String _results = AppwriteIds.battleResultsTableId;

/// Puts the row of [section], and what it [kept] in the table no client
/// reads.
Future<void> putSection(Rows rows, SectionRow section, KeptSection kept) async {
  await rows.put(AppwriteIds.sectionsTableId, section.id, section.toData());
  await rows.put(
    AppwriteIds.sectionKeptTableId,
    section.id,
    KeptRow(kept: kept).toData(),
  );
}

/// A war `w-1` with a running battle `b-1` on the valley: `s-1` (team-1,
/// chief of `g-1`, a commander with a tree and a machine gun, spare
/// weapons) and `s-2` (team-2, a commander).
Future<MemoryRows> warRows({
  String mapId = 'valley',
  String? host,
  Map<String, int> tree = const {'hp': 2},
  Map<String, Object?> settings = const {},
}) async {
  final rows = MemoryRows();
  await rows.put(
    AppwriteIds.warsTableId,
    'w-1',
    const WarRow(id: 'w-1', minStartingMoney: 500).toData(),
  );
  await putSection(
    rows,
    const SectionRow(id: 's-1', warId: 'w-1', accountId: 'a-1', guildId: 'g-1'),
    KeptSection(
      money: 700,
      xp: 40,
      weapons: const ['anti_tank'],
      units: [
        KeptUnit(
          id: 'c-1',
          type: 'commander',
          xpEarned: 12,
          xpUnspent: 3,
          tree: tree,
          weapon: 'machine_gun',
        ),
      ],
    ),
  );
  await putSection(
    rows,
    const SectionRow(id: 's-2', warId: 'w-1', accountId: 'a-2'),
    const KeptSection(
      money: 100,
      xp: 0,
      units: [KeptUnit(id: 'c-2', type: 'commander')],
    ),
  );
  await rows.put(
    AppwriteIds.guildsTableId,
    'g-1',
    const GuildRow(id: 'g-1', warId: 'w-1', roles: {'s-1': 'chief'}).toData(),
  );
  await rows.put(
    _battles,
    'b-1',
    BattleRow(
      id: 'b-1',
      warId: 'w-1',
      mapId: mapId,
      settings: settings,
      status: BattleStatus.running,
      host: host,
      teams: const {
        'team-1': ['s-1'],
        'team-2': ['s-2'],
      },
    ).toData(),
  );
  await rows.put(
    AppwriteIds.battleSeedsTableId,
    'b-1',
    const SeedRow(seed: 3).toData(),
  );
  return rows;
}

/// Rows where another host always wins the claim of a battle.
final class _LosingRows implements Rows {
  new(this.inner);

  final MemoryRows inner;

  @override
  Future<void> put(String table, String id, RowData data) => inner.put(
    table,
    id,
    table == _battles && data['host'] != null
        ? {...data, 'host': 'host-2'}
        : data,
  );

  @override
  Future<void> update(String table, String id, RowData data) =>
      inner.update(table, id, data);

  @override
  Future<RowData?> get(String table, String id) => inner.get(table, id);

  @override
  Future<List<Row>> find(String table, Map<String, Object> equal) =>
      inner.find(table, equal);

  @override
  Future<void> delete(String table, String id) => inner.delete(table, id);
}

/// Rows that remember their writes in order: whole rows put, or updates of
/// some columns.
final class _RecordingRows implements Rows {
  new(this.inner);

  final MemoryRows inner;

  /// `put` or `update`, the table, the row and the columns of each write,
  /// in order.
  final writes = <(String, String, String, RowData)>[];

  @override
  Future<void> update(String table, String id, RowData data) {
    writes.add(('update', table, id, data));
    return inner.update(table, id, data);
  }

  @override
  Future<void> put(String table, String id, RowData data) {
    writes.add(('put', table, id, data));
    return inner.put(table, id, data);
  }

  @override
  Future<RowData?> get(String table, String id) => inner.get(table, id);

  @override
  Future<List<Row>> find(String table, Map<String, Object> equal) =>
      inner.find(table, equal);

  @override
  Future<void> delete(String table, String id) => inner.delete(table, id);
}

SimulationHost hostOn({
  MemorySnapshotStore? snapshots,
  MemoryLogSink? logs,
  MemoryWriteAheadLog? wal,
}) => SimulationHost(
  clock: ManualClock(DateTime.utc(2026, 11, 6)),
  maps: MapLibrary(
    source: MemoryMapSource({'valley': valley}),
    terrain: planData.terrain,
  ),
  definitions: planData,
  reporter: RecordingErrorReporter(),
  snapshots: snapshots,
  logs: logs,
  wal: wal,
);

void main() {
  late RecordingErrorReporter reporter;

  setUp(() => reporter = RecordingErrorReporter());

  BattlePlacement placementOf(
    Rows rows,
    SimulationHost host, {
    String hostId = 'host-1',
    BattleLogStore? battleLogs,
  }) => BattlePlacement(
    rows: rows,
    host: host,
    hostId: hostId,
    mapIds: const {'valley'},
    address: 'http://$hostId:8080',
    reporter: reporter,
    battleLogs: battleLogs,
  );

  Future<HostRow?> hostRow(Rows rows, String hostId) async =>
      switch (await rows.get(AppwriteIds.hostsTableId, hostId)) {
        final data? => HostRow.fromData(data),
        null => null,
      };

  /// Writes the `hosts` row of [hostId], last seen at [seenAt].
  Future<void> seen(Rows rows, String hostId, DateTime seenAt) => rows.put(
    AppwriteIds.hostsTableId,
    hostId,
    HostRow(address: 'http://$hostId:8080', seenAt: seenAt).toData(),
  );

  Future<BattleRow> battleRow(Rows rows) async =>
      BattleRow.fromData('b-1', (await rows.get(_battles, 'b-1'))!);

  /// The result of `b-1`, in the table no client reads.
  Future<BattleResult> storedResult(Rows rows) async =>
      ResultRow.fromData((await rows.get(_results, 'b-1'))!).result;

  group(BattlePlacement, () {
    test('stack decision 1 claims a running battle of its map, records '
        'where it runs and starts it from its rows', () async {
      final rows = await warRows();
      final host = hostOn();

      expect(await placementOf(rows, host).sync(), ['b-1']);

      expect((await battleRow(rows)).host, 'host-1');
      final state = host['b-1']!.state;
      expect(host['b-1']!.random.seed, 3);
      expect(host['b-1']!.minStartingMoney, 500);
      final s1 = state.sections['s-1']!;
      expect(
        (s1.team, s1.accountId, s1.money, s1.xp),
        ('team-1', 'a-1', 700, 40.0),
      );
      expect((s1.guildId, s1.guildChief), ('g-1', true));
      expect(s1.storedWeapons.weapons, ['anti_tank']);
      expect(state.sections['s-2']!.guildChief, isFalse);
      final c1 = state.units['c-1']!;
      expect(c1.tree.steps, {EvolvableStat.hp: 2});
      expect((c1.xp.earned, c1.xp.unspent), (12.0, 3.0));
      expect(c1.weapon.weapon!.id, 'machine_gun');
    });

    test('stack decision 1 runs a battle placed on it, and leaves the '
        'battles of other live hosts, other maps and other statuses', () async {
      final mine = await warRows(host: 'host-1');
      final theirs = await warRows(host: 'host-2');
      await seen(theirs, 'host-2', DateTime.utc(2026, 11, 6));
      final elsewhere = await warRows(mapId: 'saint_lo');
      final planned = await warRows();
      await planned.put(
        _battles,
        'b-1',
        (await battleRow(planned))
            .copyWith(status: BattleStatus.planned)
            .toData(),
      );

      final host = hostOn();
      final placement = placementOf(mine, host);
      expect(await placement.sync(), ['b-1']);
      expect(await placement.sync(), isEmpty);
      for (final rows in [theirs, elsewhere, planned]) {
        expect(await placementOf(rows, hostOn()).sync(), isEmpty);
      }
      expect((await battleRow(theirs)).host, 'host-2');
    });

    test('stack decision 1 lets a battle go when another host won its '
        'claim', () async {
      final losing = _LosingRows(await warRows());
      final host = hostOn();

      expect(await placementOf(losing, host).sync(), isEmpty);
      expect(host['b-1'], isNull);
    });

    test('stack decision 2 recovers a battle that has a snapshot', () async {
      final rows = await warRows();
      final snapshots = MemorySnapshotStore();
      final logs = MemoryLogSink();
      final wal = MemoryWriteAheadLog();
      final first = hostOn(snapshots: snapshots, logs: logs, wal: wal);
      await placementOf(rows, first).sync();
      await first.settle();
      final second = hostOn(snapshots: snapshots, logs: logs, wal: wal);

      expect(await placementOf(rows, second).sync(), ['b-1']);

      expect(second['b-1']!.state.units.keys, first['b-1']!.state.units.keys);
    });

    test('COMBAT-02 decision 238 plays a battle with the settings its row '
        'overrides, and the plan for the rest', () async {
      final rows = await warRows(
        settings: {
          'ap': {'recovery_delay_s': 1},
          'test_units': true,
        },
      );
      final host = hostOn();

      await placementOf(rows, host).sync();

      final battle = host['b-1']!;
      expect(battle.settings.ap.recoveryDelayS, 1);
      expect(battle.settings.testUnits, isTrue);
      expect(battle.settings.ap.max, planData.battle.ap.max);
      expect(battle.state.units['c-1']!.pool.recoveryDelayS, 1);
      expect(battle.state.units[hqId('team-1')]!.pool.recoveryDelayS, 1);
    });

    test('COMBAT-02 a battle recovered from its snapshot keeps its own '
        'settings', () async {
      final rows = await warRows(
        settings: {
          'ap': {'recovery_delay_s': 1},
          'test_units': true,
        },
      );
      final snapshots = MemorySnapshotStore();
      final logs = MemoryLogSink();
      final wal = MemoryWriteAheadLog();
      final first = hostOn(snapshots: snapshots, logs: logs, wal: wal);
      await placementOf(rows, first).sync();
      await first.settle();
      final second = hostOn(snapshots: snapshots, logs: logs, wal: wal);

      expect(await placementOf(rows, second).sync(), ['b-1']);

      final battle = second['b-1']!;
      expect(battle.settings.ap.recoveryDelayS, 1);
      expect(battle.settings.testUnits, isTrue);
      expect(battle.state.units['c-1']!.pool.recoveryDelayS, 1);
    });

    test(
      'reports a battle whose row holds settings the plan refuses',
      () async {
        final rows = await warRows(
          settings: {
            'ap': {'recovery_delay_s': 0},
          },
        );

        expect(await placementOf(rows, hostOn()).sync(), isEmpty);
        expect(reporter.reports.single.$1, isA<GameDataException>());
        expect(reporter.reports.single.$2, 'b-1');
      },
    );

    test('reports a battle that fails to start and tries again', () async {
      final rows = await warRows(tree: const {'wings': 1});
      final host = hostOn();
      final placement = placementOf(rows, host);

      expect(await placement.sync(), isEmpty);
      expect(reporter.reports.single.$1, isA<FormatException>());
      expect(reporter.reports.single.$2, 'b-1');

      final fixed = await warRows();
      await rows.put(
        AppwriteIds.sectionKeptTableId,
        's-1',
        (await fixed.get(AppwriteIds.sectionKeptTableId, 's-1'))!,
      );
      expect(await placement.sync(), ['b-1']);

      final missing = await warRows();
      await missing.delete(AppwriteIds.sectionsTableId, 's-2');
      expect(await placementOf(missing, hostOn()).sync(), isEmpty);
      expect(reporter.reports.last.$1, isA<StateError>());
    });

    test('takes the seed of a battle from the seeds table, which no client '
        'reads, and reports a battle that has none', () async {
      final rows = await warRows();
      await rows.put(
        AppwriteIds.battleSeedsTableId,
        'b-1',
        const SeedRow(seed: 987654321).toData(),
      );
      final host = hostOn();

      expect(await rows.get(_battles, 'b-1'), isNot(contains('seed')));
      expect(await placementOf(rows, host).sync(), ['b-1']);
      expect(host['b-1']!.random.seed, 987654321);

      final unseeded = await warRows();
      await unseeded.delete(AppwriteIds.battleSeedsTableId, 'b-1');
      expect(await placementOf(unseeded, hostOn()).sync(), isEmpty);
      expect(
        (reporter.reports.single.$1 as StateError).message,
        contains(AppwriteIds.battleSeedsTableId),
      );
      expect(reporter.reports.single.$2, 'b-1');
    });

    test('decision 232 takes what a section keeps from its own table, which '
        'no client reads, and reports a battle with a section that keeps '
        'nothing', () async {
      final rows = await warRows();
      final host = hostOn();

      expect(
        await rows.get(AppwriteIds.sectionsTableId, 's-1'),
        isNot(contains('kept')),
      );
      expect(await placementOf(rows, host).sync(), ['b-1']);
      final section = host['b-1']!.state.sections['s-1']!;
      expect((section.money, section.xp), (700, 40.0));

      final empty = await warRows();
      await empty.delete(AppwriteIds.sectionKeptTableId, 's-2');
      expect(await placementOf(empty, hostOn()).sync(), isEmpty);
      expect(
        (reporter.reports.single.$1 as StateError).message,
        contains(AppwriteIds.sectionKeptTableId),
      );
      expect(reporter.reports.single.$2, 'b-1');
    });

    test('SOC-17 decision 232 writes the result of a battle once it has '
        'ended in the results table, which no client reads and end_battle '
        'reads, never in its row', () async {
      final rows = await warRows();
      final host = hostOn();
      final placement = placementOf(rows, host);
      await placement.sync();
      expect(await placement.report(), isEmpty);

      host['b-1']!.change(
        (state) => state
            .withUnit(
              state.units['c-1']!.copyWith(
                xp: const UnitXp(earned: 20, unspent: 11),
              ),
            )
            .withSection(state.sections['s-1']!.withWallet(xp: 42))
            .withVictory(
              VictoryState(
                relicOwners: state.victory!.relicOwners,
                teams: state.victory!.teams,
                winner: const BattleWon(
                  team: 'team-1',
                  kind: VictoryKind.lastHq,
                ),
              ),
            ),
      );

      expect(await placement.report(), ['b-1']);
      expect(await placement.report(), isEmpty);
      final row = await battleRow(rows);
      expect(
        (row.status, row.winner, row.host),
        (BattleStatus.ended, 'team-1', 'host-1'),
      );
      expect(await rows.get(_battles, 'b-1'), isNot(contains('result')));
      final result = await storedResult(rows);
      expect(result.winner, 'team-1');
      // 2 section XP is the 20 % share of 10 XP its units earned (UNIT-14).
      expect(result.earned['s-1'], closeTo(10, 1e-9));
      expect(result.earned['s-2'], 0);
      final s1 = result.sections['s-1']!;
      expect((s1.money, s1.xp), (700, 42.0));
      expect(s1.weapons, ['anti_tank']);
      final c1 = s1.units.single;
      expect(c1.toJson(), {
        'id': 'c-1',
        'type': 'commander',
        'xp_earned': 20.0,
        'xp_unspent': 11.0,
        'tree': {'hp': 2},
        'weapon': 'machine_gun',
      });
      expect(result.sections['s-2']!.units.single.weapon, isNull);
    });

    test('SOC-17 writes the result of an ended battle, then updates only its '
        'status and winner: Appwrite starts end_battle on an update, not on '
        'the upsert of a whole row, and end_battle reads the result', () async {
      final rows = _RecordingRows(await warRows());
      final host = hostOn();
      final placement = placementOf(rows, host);
      await placement.sync();
      host['b-1']!.change(
        (state) => state.withVictory(
          VictoryState(
            relicOwners: state.victory!.relicOwners,
            teams: state.victory!.teams,
            winner: const BattleWon(team: 'team-2', kind: VictoryKind.lastHq),
          ),
        ),
      );
      // Written by somebody else while the battle ran.
      await rows.inner.update(_battles, 'b-1', {'stats_done': true});
      rows.writes.clear();

      expect(await placement.report(), ['b-1']);

      expect(
        [for (final (write, table, id, _) in rows.writes) (write, table, id)],
        [('put', _results, 'b-1'), ('update', _battles, 'b-1')],
      );
      expect(rows.writes.last.$4.keys, unorderedEquals(['status', 'winner']));
      final row = await battleRow(rows);
      expect(
        (row.status, row.winner, row.statsDone),
        (BattleStatus.ended, 'team-2', true),
      );
      expect((await storedResult(rows)).winner, 'team-2');
    });

    test("decision 249 writes an ended battle's whole log before its "
        'result, and tries again when it fails', () async {
      final rows = await warRows();
      final host = hostOn();
      final logs = _FailingOnceLogs();
      final placement = placementOf(rows, host, battleLogs: logs);
      await placement.sync();
      host['b-1']!.change(
        (state) => state.withVictory(
          VictoryState(
            relicOwners: state.victory!.relicOwners,
            teams: state.victory!.teams,
            winner: const BattleWon(team: 'team-2', kind: VictoryKind.lastHq),
          ),
        ),
      );

      expect(await placement.report(), isEmpty);
      expect((await battleRow(rows)).status, BattleStatus.running);
      expect(await rows.get(_results, 'b-1'), isNull);
      expect(reporter.reports.last.$2, 'b-1');
      expect(await placement.report(), ['b-1']);
      expect(logs.inner.logOf('b-1'), isNotEmpty);
      expect(
        logs.inner.logOf('b-1')!.map((line) => line.player).toSet(),
        containsAll({'a-1', null}),
      );
    });

    test('does not report a battle whose row is gone', () async {
      final rows = await warRows();
      final host = hostOn();
      final placement = placementOf(rows, host);
      await placement.sync();
      host['b-1']!.change(
        (state) => state.withVictory(
          VictoryState(
            relicOwners: state.victory!.relicOwners,
            teams: state.victory!.teams,
            winner: const BattleWon(team: 'team-2', kind: VictoryKind.lastHq),
          ),
        ),
      );
      await rows.delete(_battles, 'b-1');

      expect(await placement.report(), isEmpty);
    });
  });

  group('SOC-30 a newcomer joins a running battle', () {
    /// What the backend's join writes: the section of `a-3` in the war, and
    /// its id in the team of the battle's row (SOC-02, SOC-30).
    Future<void> joinWar(
      Rows rows, {
      String id = 's-3',
      String team = 'team-2',
      KeptSection kept = const KeptSection(
        money: 500,
        xp: 0,
        units: [KeptUnit(id: 's-3-commander', type: 'commander')],
      ),
      bool section = true,
    }) async {
      if (section) {
        await putSection(
          rows,
          SectionRow(id: id, warId: 'w-1', accountId: 'a-3'),
          kept,
        );
      }
      final row = await battleRow(rows);
      await rows.put(
        _battles,
        'b-1',
        row
            .copyWith(
              teams: {
                ...row.teams,
                team: [...row.teams[team]!, id],
              },
            )
            .toData(),
      );
    }

    Iterable<LogEntry> admissions(MemoryWriteAheadLog wal) => wal
        .read('b-1')
        .entries
        .where((entry) => entry.command?.order is AdmitSection);

    test(
      'admits the section a newcomer created to the team of the row of '
      'the battle, with its money and its commander in storage, once',
      () async {
        final rows = await warRows();
        final wal = MemoryWriteAheadLog();
        final host = hostOn(wal: wal);
        final placement = placementOf(rows, host);
        await placement.sync();
        await joinWar(rows);

        // The battle runs already: nothing begins, the section is admitted.
        expect(await placement.sync(), isEmpty);

        final section = host['b-1']!.state.sections['s-3']!;
        expect(
          (section.team, section.accountId, section.money, section.xp),
          ('team-2', 'a-3', 500, 0.0),
        );
        expect(host['b-1']!.state.units['s-3-commander']!.sectionId, 's-3');
        await placement.sync();
        final entries = admissions(wal).toList();
        expect(entries, hasLength(1));
        expect(entries.single.command!.origin, Origin.server);
        expect(
          entries.single.command!.sender,
          const Sender(accountId: 'a-3', sectionId: 's-3'),
        );
        expect(reporter.reports, isEmpty);
      },
    );

    test('admits a newcomer to the other team when its row says so', () async {
      final rows = await warRows();
      final host = hostOn();
      final placement = placementOf(rows, host);
      await placement.sync();
      await joinWar(rows, team: 'team-1');

      await placement.sync();

      expect(host['b-1']!.state.sections['s-3']!.team, 'team-1');
    });

    test('stack decision 2 a battle recovered from its snapshot and log '
        'has the newcomer: the log holds the admission', () async {
      final rows = await warRows();
      final snapshots = MemorySnapshotStore();
      final logs = MemoryLogSink();
      final wal = MemoryWriteAheadLog();
      final first = hostOn(snapshots: snapshots, logs: logs, wal: wal);
      await placementOf(rows, first).sync();
      await first.settle();
      await joinWar(rows);
      await placementOf(rows, first).sync();
      expect(first['b-1']!.state.sections, contains('s-3'));
      final second = hostOn(snapshots: snapshots, logs: logs, wal: wal);

      expect(await placementOf(rows, second).sync(), ['b-1']);

      expect(snapshotOf(second['b-1']!), snapshotOf(first['b-1']!));
      expect(second['b-1']!.state.sections, contains('s-3'));
      expect(reporter.reports, isEmpty);
    });

    test('reports a section whose row is missing, and admits it at the '
        'next sync once the row is there', () async {
      final rows = await warRows();
      final host = hostOn();
      final placement = placementOf(rows, host);
      await placement.sync();
      await joinWar(rows, section: false);

      await placement.sync();

      expect(reporter.reports.single.$1, isA<StateError>());
      expect(reporter.reports.single.$2, 'b-1');
      expect(host['b-1']!.state.sections, isNot(contains('s-3')));
      await putSection(
        rows,
        const SectionRow(id: 's-3', warId: 'w-1', accountId: 'a-3'),
        const KeptSection(
          money: 500,
          xp: 0,
          units: [KeptUnit(id: 's-3-commander', type: 'commander')],
        ),
      );

      await placement.sync();

      expect(host['b-1']!.state.sections, contains('s-3'));
    });

    for (final (name, kept) in [
      (
        'section XP',
        const KeptSection(
          money: 500,
          xp: 5,
          units: [KeptUnit(id: 's-3-commander', type: 'commander')],
        ),
      ),
      (
        'a spare weapon',
        const KeptSection(
          money: 500,
          xp: 0,
          weapons: ['anti_tank'],
          units: [KeptUnit(id: 's-3-commander', type: 'commander')],
        ),
      ),
      (
        'a tree step',
        const KeptSection(
          money: 500,
          xp: 0,
          units: [
            KeptUnit(id: 's-3-commander', type: 'commander', tree: {'hp': 1}),
          ],
        ),
      ),
      (
        'unit XP',
        const KeptSection(
          money: 500,
          xp: 0,
          units: [
            KeptUnit(id: 's-3-commander', type: 'commander', xpEarned: 1),
          ],
        ),
      ),
      (
        'another weapon',
        const KeptSection(
          money: 500,
          xp: 0,
          units: [
            KeptUnit(
              id: 's-3-commander',
              type: 'commander',
              weapon: 'machine_gun',
            ),
          ],
        ),
      ),
    ]) {
      test('SOC-18 reports and does not admit a section that is not a new '
          'one, since it has $name: an admission carries none', () async {
        final rows = await warRows();
        final host = hostOn();
        final placement = placementOf(rows, host);
        await placement.sync();
        await joinWar(rows, kept: kept);

        await placement.sync();

        expect(reporter.reports.single.$1, isA<StateError>());
        expect(host['b-1']!.state.sections, isNot(contains('s-3')));
      });
    }

    test(
      'reports an admission the battle refuses, and changes nothing',
      () async {
        final rows = await warRows();
        final host = hostOn();
        final placement = placementOf(rows, host);
        await placement.sync();
        // The newcomer's commander has the ID of a unit the battle has.
        await joinWar(
          rows,
          kept: const KeptSection(
            money: 500,
            xp: 0,
            units: [KeptUnit(id: 'c-1', type: 'commander')],
          ),
        );
        final units = host['b-1']!.state.units.length;

        await placement.sync();

        expect(
          (reporter.reports.single.$1 as StateError).message,
          contains('unit_exists'),
        );
        expect(host['b-1']!.state.sections, isNot(contains('s-3')));
        expect(host['b-1']!.state.units, hasLength(units));
      },
    );

    test('does not admit to a battle that moved to another host', () async {
      final rows = await warRows();
      final host = hostOn();
      final placement = placementOf(rows, host);
      await placement.sync();
      await joinWar(rows);
      final row = await battleRow(rows);
      await rows.put(
        _battles,
        'b-1',
        row.copyWith(host: () => 'host-2').toData(),
      );

      await placement.sync();

      expect(host['b-1'], isNull);
    });
  });

  group('M6 Issue 6 where a battle runs', () {
    final now = DateTime.utc(2026, 11, 6);

    test('writes its public address and the time at each sync', () async {
      final rows = await warRows();
      final host = hostOn();
      final placement = placementOf(rows, host);

      await placement.sync();
      expect(
        (await hostRow(rows, 'host-1'))!.toData(),
        HostRow(address: 'http://host-1:8080', seenAt: now).toData(),
      );

      (host.clock as ManualClock).advance(const Duration(seconds: 10));
      await placement.sync();
      expect(
        (await hostRow(rows, 'host-1'))!.seenAt,
        now.add(const Duration(seconds: 10)),
      );
    });

    test('takes over the battle of a host not seen for its lease, or with '
        'no row, from the uploads', () async {
      for (final last in [now.subtract(const Duration(minutes: 1)), null]) {
        final rows = await warRows();
        final snapshots = MemorySnapshotStore();
        final logs = MemoryLogSink();
        final gone = hostOn(snapshots: snapshots, logs: logs);
        await placementOf(rows, gone, hostId: 'host-2').sync();
        await gone.settle();
        if (last == null) {
          await rows.delete(AppwriteIds.hostsTableId, 'host-2');
        } else {
          await seen(rows, 'host-2', last);
        }
        final next = hostOn(snapshots: snapshots, logs: logs);

        expect(await placementOf(rows, next).sync(), ['b-1']);

        expect((await battleRow(rows)).host, 'host-1');
        expect(next['b-1']!.state.units.keys, gone['b-1']!.state.units.keys);
      }
    });

    test('leaves the battle of a host seen within its lease', () async {
      final rows = await warRows(host: 'host-2');
      await seen(rows, 'host-2', now.subtract(const Duration(seconds: 59)));

      expect(await placementOf(rows, hostOn()).sync(), isEmpty);
      expect((await battleRow(rows)).host, 'host-2');
    });

    test('discards its own write-ahead log of a battle it claims: another '
        'host may have run it since', () async {
      final rows = await warRows();
      final wal = MemoryWriteAheadLog();
      final stale = hostOn(wal: wal);
      await placementOf(rows, stale).sync();
      expect(wal.read('b-1').entries, isNotEmpty);
      await rows.put(
        _battles,
        'b-1',
        (await battleRow(rows)).copyWith(host: () => null).toData(),
      );
      final again = hostOn(wal: wal);

      // A start at position 0 over the stale log would be refused.
      expect(await placementOf(rows, again).sync(), ['b-1']);
      expect(reporter.reports, isEmpty);
    });

    test('stops running a battle that moved to another host, and claims it '
        'again once free', () async {
      final rows = await warRows();
      final host = hostOn();
      final placement = placementOf(rows, host);
      await placement.sync();
      await seen(rows, 'host-2', now);
      await rows.put(
        _battles,
        'b-1',
        (await battleRow(rows)).copyWith(host: () => 'host-2').toData(),
      );

      expect(await placement.sync(), isEmpty);
      expect(host['b-1'], isNull);
      expect(host.failed, isEmpty);
      expect(
        () => host.subscribe('b-1', 's-1', _Silent()),
        throwsArgumentError,
      );

      await rows.put(
        _battles,
        'b-1',
        (await battleRow(rows)).copyWith(host: () => null).toData(),
      );
      expect(await placement.sync(), ['b-1']);
    });

    test('lets go of its battles all uploaded when it leaves, and of its '
        'row', () async {
      final rows = await warRows();
      final host = hostOn();
      final placement = placementOf(rows, host);
      await placement.sync();

      // Its first snapshot is not uploaded yet.
      await placement.leave();
      expect((await battleRow(rows)).host, 'host-1');
      expect(host['b-1'], isNotNull);
      expect(await hostRow(rows, 'host-1'), isNull);

      await host.settle();
      await placement.leave();
      expect((await battleRow(rows)).host, isNull);
      expect(host['b-1'], isNull);
    });

    test('keeps the battles it runs whose row names another host or is '
        'gone when it leaves', () async {
      final rows = await warRows();
      final host = hostOn();
      final placement = placementOf(rows, host);
      await placement.sync();
      await host.settle();
      await rows.put(
        _battles,
        'b-1',
        (await battleRow(rows)).copyWith(host: () => 'host-2').toData(),
      );

      await placement.leave();
      expect((await battleRow(rows)).host, 'host-2');

      await rows.delete(_battles, 'b-1');
      await placement.leave();
      expect(await rows.get(_battles, 'b-1'), isNull);
      expect(host['b-1'], isNotNull);
    });
  });

  group('resultOf', () {
    test('SOC-47 counts all the section XP of a battle with no setup as '
        'earned in it, and none with no section share', () async {
      final rows = await warRows();
      final host = hostOn();
      await placementOf(rows, host).sync();
      final battle = host['b-1']!
        ..change(
          (state) => state.withVictory(
            VictoryState(
              relicOwners: state.victory!.relicOwners,
              teams: state.victory!.teams,
              winner: const BattleWon(team: 'team-2', kind: VictoryKind.lastHq),
            ),
          ),
        );

      final result = resultOf(battle, null);

      expect(result.winner, 'team-2');
      expect(result.earned['s-1'], closeTo(200, 1e-9));
      expect(result.earned['s-2'], 0);

      final units = File('$planPath/data/units.yaml').readAsStringSync();
      final withoutShare = GameData.parse(
        units: units.replaceFirst(
          'section_xp_share: 0.2',
          'section_xp_share: 0',
        ),
        combat: File('$planPath/data/combat.yaml').readAsStringSync(),
        terrain: File('$planPath/data/terrain.yaml').readAsStringSync(),
        battle: File('$planPath/data/battle.yaml').readAsStringSync(),
        economy: File('$planPath/milestones/economy.yaml').readAsStringSync(),
        medals: File('$planPath/data/medals.yaml').readAsStringSync(),
      );
      expect(withoutShare.units.progression.sectionXpShare, 0);
      final shareless = Battle.restore(
        battle.save(),
        map: battle.map,
        definitions: withoutShare,
      );
      expect(resultOf(shareless, null).earned, {'s-1': 0.0, 's-2': 0.0});
    });
  });
}

final class _Silent implements SectionSubscriber {
  @override
  void send(HostMessage message) {}
}

/// Battle logs whose first write fails.
final class _FailingOnceLogs implements BattleLogStore {
  final inner = MemoryBattleLogStore();
  var _failed = false;

  @override
  Future<void> write(String battleId, List<LogLine> lines) {
    if (!_failed) {
      _failed = true;
      throw StateError('storage down');
    }
    return inner.write(battleId, lines);
  }
}
