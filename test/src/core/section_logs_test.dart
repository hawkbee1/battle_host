import 'package:battle_host/battle_host.dart';
import 'package:battle_pathfinding/battle_pathfinding.dart' show CellRef;
import 'package:battle_protocol/battle_protocol.dart';
import 'package:battle_rules/battle_rules.dart' show Deployed;
import 'package:battle_stats/battle_stats.dart';
import 'package:test/test.dart';

import '../../helpers/plain.dart';
import '../../helpers/scripted_battle.dart';

/// Keeps every unit [sectionId] ever knew: its sight at each update.
final class _Seen implements SectionSubscriber {
  new(this.battle, this.sectionId);

  final Battle battle;
  final String sectionId;
  final units = <String>{};

  @override
  void send(HostMessage message) =>
      units.addAll(battle.orders.fog.of(sectionId).units);
}

/// Every ID a line names.
Set<String> _named(LogLine line) => {
  ?line.unitId,
  ?line.action?.target,
  for (final result in line.results) ?result.subject,
};

/// The log of each section of [battleId] so far.
Future<Map<String, List<LogLine>>> _sectionLogs(
  SimulationHost host,
  String battleId,
) async => {
  for (final id in host[battleId]!.state.sections.keys)
    id: await host.sectionLog(battleId, id),
};

/// Checks that no section's log names a unit the section never knew.
Future<Map<String, List<LogLine>>> _expectNothingUnseen(
  SimulationHost host,
  String battleId,
  Map<String, _Seen> seen,
  Set<String> everyUnit,
) async {
  final logs = await _sectionLogs(host, battleId);
  for (final MapEntry(key: section, value: lines) in logs.entries) {
    final unseen = everyUnit.difference(seen[section]!.units);
    final named = {for (final line in lines) ..._named(line)};
    expect(named.intersection(unseen), isEmpty, reason: section);
  }
  return logs;
}

void main() {
  group('M7.18 the sections logs of a scripted battle', () {
    for (final weather in ['clear', 'fog']) {
      test("decision 237 a section's log, in $weather weather, holds nothing "
          'of units it never saw', () async {
        final s = ScriptedHost.alone();
        await s.begin();
        s.battle.change(
          (state) => BattleState(
            victory: state.victory,
            units: state.units,
            sections: state.sections,
            teams: state.teams,
            relics: state.relics,
            delta: state.delta,
            offers: state.offers,
            dropped: state.dropped,
            weather: weather,
          ),
        );
        final seen = {
          for (final id in ['s-1', 's-2']) id: _Seen(s.battle, id),
        };
        for (final MapEntry(:key, :value) in seen.entries) {
          s.host.subscribe('b-1', key, value);
        }
        for (final step in script) {
          step(s);
        }

        final logs = await _expectNothingUnseen(s.host, 'b-1', seen, {
          ...s.battle.state.units.keys,
        });

        expect(logs['s-1'], isNotEmpty);
        expect(logs['s-2'], isNotEmpty);
        expect(
          logs['s-2']!.where((line) => line.action != null),
          everyElement(
            isA<LogLine>().having((line) => line.sectionId, 'section', 's-2'),
          ),
        );
      });
    }

    test('decision 234 a hit by an unseen shooter keeps the hit and drops '
        'the shooter, and the log survives a restart', () async {
      final f = FogFixture();
      final places = {
        // Soldier-4 stands on the ridge, 20 m above the mortar, 20 m away:
        // its height bonus lets it see the mortar through its camouflage;
        // the mortar, lower, sees no farther than 20 m less the height
        // (MAP-33, MAP-51).
        'mortar-1': const CellRef(52, 16),
        'soldier-4': const CellRef(50, 15),
      };
      f.battle.change((state) {
        var next = state;
        for (final MapEntry(key: id, value: cell) in places.entries) {
          next = next.withUnit(
            next.units[id]!.copyWith(location: const Deployed(), cell: cell),
          );
        }
        return next;
      });
      final seen = {
        for (final id in ['s-1', 's-2', 's-3']) id: _Seen(f.battle, id),
      };
      for (final MapEntry(:key, :value) in seen.entries) {
        f.host.subscribe('f-1', key, value);
      }
      f.host
        ..see()
        // The shots come after the snapshot: a recovery replays them.
        ..snapshot('f-1');
      await f.host.settle();
      expect(f.battle.orders.fog.of('s-1').units, isNot(contains('soldier-4')));
      expect(f.battle.orders.fog.of('s-2').units, contains('mortar-1'));
      var hits = 0;
      for (var shot = 0; shot < 10 && hits == 0; shot++) {
        f.clock.advance(const Duration(seconds: 2));
        f.host.advance();
        final handled = f.host.submit(
          'f-1',
          const Command(
            sender: Sender(accountId: 'a-2', sectionId: 's-2'),
            sentAt: Duration.zero,
            order: Fire(unitId: 'soldier-4', targetId: 'mortar-1'),
          ),
          origin: Origin.player,
        );
        expect(handled.refusal, isNull);
        final mortar = f.battle.state.units['mortar-1']!.health;
        hits = mortar.current < mortar.max ? 1 : 0;
      }
      expect(hits, 1, reason: 'one of ten shots hits');
      f
        ..clock.advance(const Duration(seconds: 1))
        ..host.advance();
      await f.host.settle();
      final every = {...f.battle.state.units.keys};
      final logs = await _expectNothingUnseen(f.host, 'f-1', seen, every);
      final hit = logs['s-1']!.singleWhere(
        (line) => line.results.any((result) => result.kind == 'hit_by_unseen'),
      );

      expect(hit.unitId, 'mortar-1');
      expect(hit.sectionId, 's-1');
      expect(hit.unitType, 'mortar');
      expect(hit.action, isNull);
      expect(hit.results.single.subject, 'mortar-1');
      expect(hit.results.single.damage, greaterThan(0));
      expect(logs['s-3']!.expand(_named), isNot(contains('soldier-4')));
      expect(
        logs['s-2']!.where((line) => line.action?.kind == 'fire'),
        isNotEmpty,
      );

      // decision 249: the whole log holds what no section saw, shooters too.
      final whole = await f.host.wholeLog('f-1');
      expect(whole.expand(_named), contains('soldier-4'));
      expect(logs['s-1']!.expand(_named), isNot(contains('soldier-4')));
      expect(
        whole.expand((line) => line.results).map((result) => result.kind),
        isNot(anyOf(contains('hit_by_unseen'), contains('fired_unknown'))),
      );
      expect(
        whole.where((line) => line.sectionId == 's-2' && line.action != null),
        isNotEmpty,
      );

      // A restart: the recovered battle keeps what each section learned.
      final again = f.hostOn(f.wal, f.logs, f.snapshots);
      f.host.release('f-1');
      await again.recover('f-1');
      expect(await _sectionLogs(again, 'f-1'), logs);
    });
  });
}
