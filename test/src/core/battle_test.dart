import 'dart:io';

import 'package:battle_host/battle_host.dart';
import 'package:battle_map/battle_map.dart';
import 'package:battle_pathfinding/battle_pathfinding.dart';
import 'package:battle_protocol/battle_protocol.dart' as wire;
import 'package:battle_rules/battle_rules.dart';
import 'package:test/test.dart';

import '../../helpers/fixtures.dart';

void main() {
  late SharedMap map;

  setUp(() {
    map = SharedMap.load(
      id: 'valley',
      host: HostMapLoader(planData.terrain).load(valley),
      terrain: planData.terrain,
    );
  });

  Battle start([BattleSetup? setup]) => Battle.start(
    setup: setup ?? valleySetup(),
    map: map,
    definitions: planData,
  );

  group('Battle.start', () {
    test('HQ-01 decision 265 places each HQ, a unit of its team, at the '
        'starting point of its team count', () {
      final two = start();
      final three = start(valleySetup(teams: 3));
      final hq = planData.units.unitTypes['hq']!;

      expect(
        two.state.teams.keys.map((team) => two.state.hqOf(team)!.cell),
        equals(const [CellRef(0, 0), CellRef(11, 0)]),
      );
      expect(
        three.state.teams.keys.map((team) => three.state.hqOf(team)!.cell),
        equals(const [CellRef(0, 0), CellRef(11, 0), CellRef(0, 7)]),
      );
      for (final team in three.state.teams.values) {
        final unit = three.state.hqOf(team.id)!;
        expect(unit.id, equals(hqId(team.id)));
        expect(unit.type.id, equals(hq.id));
        expect(unit.sectionId, isNull);
        expect(unit.location, isA<Deployed>());
        expect(unit.health.current, equals(hq.stats.hp));
        expect(unit.pool.value, equals(hq.stats.apMax));
        expect(team.eliminated, isFalse);
      }
    });

    test(
      'RELIC-02 places the relics at their starting cells, with no owner',
      () {
        final relics = start().state.relics.values.toList();

        expect(relics.map((relic) => relic.id), [
          for (var i = 1; i <= 6; i++) 'relic-$i',
        ]);
        expect(relics.last.cell, equals(const CellRef(9, 6, surface: 'sky')));
        for (final relic in relics) {
          expect(relic.owner, isNull);
          expect(relic.capturePot, isNull);
          expect(relic.pushPot, isNull);
        }
      },
    );

    test('UNIT-31 every unit of a section starts in storage with full AP '
        'and HP and base morale (decision 212)', () {
      final battle = start();
      final units = [
        for (final unit in battle.state.units.values)
          if (unit.sectionId != null) unit,
      ];

      expect(units, hasLength(5));
      for (final unit in units) {
        expect(unit.location, isA<Stored>());
        expect(unit.pool.value, equals(unit.type.stats.apMax));
        expect(unit.pool.recoveryDelayS, equals(3600));
        expect(unit.health.current, equals(unit.type.stats.hp));
        expect(unit.morale, equals(planData.combat.morale.base));
      }
    });

    test('UNIT-18 a unit plays its evolved type and keeps its XP and section '
        '(UNIT-30)', () {
      final battle = start();
      final jeep = battle.state.units['jeep-1']!;
      final base = planData.units.unitTypes['jeep']!;

      expect(jeep.type.stats.hp, greaterThan(base.stats.hp));
      expect(jeep.health.current, equals(jeep.type.stats.hp));
      expect(jeep.tree.steps[EvolvableStat.hp], equals(5));
      expect(jeep.xp.earned, equals(1600));
      expect(jeep.sectionId, equals('s-1'));
      expect(battle.state.units['soldier-2']!.tree.steps, isEmpty);
      final section = battle.state.sections['s-1']!;
      expect((
        section.accountId,
        section.team,
        section.money,
        section.xp,
      ), equals(('a-1', 'team-1', 500, 120.0)));
      expect(section.lockedUntil, isNull);
    });

    test('a unit set up with a weapon starts with it ready; a section keeps '
        "its player's medals (SOC-29)", () {
      final battle = start(
        BattleSetup(
          battleId: 'b',
          mapId: 'valley',
          seed: 1,
          settings: planData.battle,
          teams: const [
            TeamSetup(
              id: 'red',
              sections: [
                SectionSetup(
                  id: 's-1',
                  accountId: 'a',
                  medals: {'gold': 2},
                  units: [
                    UnitSetup(id: 'u', type: 'soldier', weapon: 'machine_gun'),
                  ],
                ),
              ],
            ),
            TeamSetup(id: 'blue', sections: []),
          ],
        ),
      );

      final weapon = battle.state.units['u']!.weapon;
      expect((weapon.weapon!.id, weapon.rounds), equals(('machine_gun', 100)));
      expect(battle.state.sections['s-1']!.medals, equals({'gold': 2}));
    });

    test('decision 172 plays with its own settings, checked against the '
        'shared definitions', () {
      final settings = BattleSettings.parse(
        File('$planPath/data/battle.yaml')
            .readAsStringSync()
            .replaceFirst('recovery_delay_s: 3600', 'recovery_delay_s: 900'),
      );
      final battle = start(valleySetup(settings: settings));

      expect(battle.settings, same(settings));
      expect(battle.state.units['soldier-1']!.pool.recoveryDelayS, equals(900));
      expect(planData.battle.ap.recoveryDelayS, equals(3600));
    });

    test('refuses settings the definitions refuse', () {
      final settings = BattleSettings.parse(
        File('$planPath/data/battle.yaml').readAsStringSync().replaceFirst(
          RegExp(r'teams:\s*\n\s*count: \d+'),
          'teams:\n  count: 1',
        ),
      );

      expect(
        () => start(valleySetup(settings: settings)),
        throwsA(isA<GameDataException>()),
      );
    });

    test('refuses a team count the map has no starting points for', () {
      expect(() => start(valleySetup(teams: 4)), throwsArgumentError);
    });

    test('UNIT-30 a section brings its spare weapons', () {
      final battle = start(_withWeapons(const ['machine_gun', 'anti_tank']));

      expect(battle.state.sections['s-1']!.storedWeapons.weapons, [
        'machine_gun',
        'anti_tank',
      ]);
      expect(
        () => start(_withWeapons(const ['catapult'])),
        throwsArgumentError,
      );
    });

    test('refuses an unknown unit type and a repeated ID', () {
      BattleSetup withUnits(List<UnitSetup> units, {String section = 's-2'}) =>
          BattleSetup(
            battleId: 'b',
            mapId: 'valley',
            seed: 1,
            settings: planData.battle,
            teams: [
              const TeamSetup(
                id: 'red',
                sections: [SectionSetup(id: 's-1', accountId: 'a', units: [])],
              ),
              TeamSetup(
                id: 'blue',
                sections: [
                  SectionSetup(id: section, accountId: 'b', units: units),
                ],
              ),
            ],
          );

      expect(
        () => start(withUnits(const [UnitSetup(id: 'u', type: 'dragon')])),
        throwsArgumentError,
      );
      expect(
        () => start(
          withUnits(const [
            UnitSetup(id: 'u', type: 'soldier', weapon: 'catapult'),
          ]),
        ),
        throwsArgumentError,
      );
      expect(
        () => start(
          withUnits(const [
            UnitSetup(id: 'u', type: 'soldier'),
            UnitSetup(id: 'u', type: 'medic'),
          ]),
        ),
        throwsArgumentError,
      );
      expect(
        () => start(withUnits(const [], section: 's-1')),
        throwsArgumentError,
      );
      expect(
        () => start(
          valleySetup().copyTeams((teams) => [teams.first, teams.first]),
        ),
        throwsArgumentError,
      );
    });
  });

  group(UnitState, () {
    test('copies itself with the values given changed', () {
      final unit = start().state.units['soldier-1']!;

      final hurt = unit.copyWith(
        location: const Deployed(),
        health: unit.health.damaged(10),
        morale: 40,
      );

      expect(hurt.location, isA<Deployed>());
      expect(hurt.health.current, equals(unit.health.current - 10));
      expect(hurt.morale, equals(40));
      expect(hurt.pool, same(unit.pool));
      expect((hurt.id, hurt.sectionId, hurt.type), (unit.id, 's-1', unit.type));
    });
  });

  group('Battle.advanceTo', () {
    test('COMBAT-06 gives the orders of a unit that wait, in the order they '
        'run, and drops each when it runs', () {
      final battle = start();
      final unitId = battle.state.units.values.first.id;
      RunOrder run(int seq) => RunOrder(
        wire.Command(
          sender: const wire.Sender(accountId: 'a-1', sectionId: 's-1'),
          sentAt: Duration.zero,
          order: wire.Reload(unitId: unitId),
        ).stamped(origin: wire.Origin.player, seq: seq),
      );
      final late = run(1);
      final first = run(2);
      final tied = run(3);
      battle
        ..schedule(const Duration(seconds: 30), late)
        ..schedule(const Duration(seconds: 10), first)
        ..schedule(const Duration(seconds: 10), tied)
        ..schedule(const Duration(seconds: 5), const HoldEnds());

      expect(battle.waitingOf(unitId), [
        (const Duration(seconds: 10), first),
        (const Duration(seconds: 10), tied),
        (const Duration(seconds: 30), late),
      ]);
      expect(battle.waitingOf('nobody'), isEmpty);

      battle.advanceTo(const Duration(seconds: 15));

      expect(battle.waitingOf(unitId), [(const Duration(seconds: 30), late)]);

      battle.advanceTo(const Duration(seconds: 30));

      expect(battle.waitingOf(unitId), isEmpty);
    });

    test('COMBAT-02 gives the lazy AP of every unit and HQ at any time', () {
      final battle = start()
        ..change((state) {
          var next = state;
          for (final unit in state.units.values) {
            next = next.withUnit(
              unit.copyWith(
                pool: ApPool(
                  max: unit.pool.max,
                  recoveryDelayS: unit.pool.recoveryDelayS,
                  value: 0,
                  updatedAt: Duration.zero,
                ),
              ),
            );
          }
          return next;
        })
        ..advanceTo(const Duration(hours: 7, minutes: 30));
      for (final id in battle.state.units.keys) {
        expect(battle.apOf(id), equals(7.5), reason: id);
      }
      battle.advanceTo(const Duration(days: 2));
      for (final id in battle.state.units.keys) {
        expect(battle.apOf(id), equals(30), reason: 'COMBAT-01 cap, $id');
      }
    });

    test('decision 3 costs nothing for idle units: a day passes with the '
        'state untouched', () {
      final battle = start();
      final before = battle.state;

      for (var hour = 1; hour <= 24; hour++) {
        battle.advanceTo(Duration(hours: hour));
      }

      expect(battle.state, same(before));
      expect(battle.time, equals(const Duration(days: 1)));
      expect(battle.timersFired, isZero);
    });

    test('HQ-35 fires a lock end at its time, a day later', () {
      final battle = start()
        ..change(
          (state) => state.withSection(
            state.sections['s-1']!.lockedTo(const Duration(days: 1)),
          ),
        )
        ..schedule(const Duration(days: 1), const SectionUnlocks('s-1'))
        ..advanceTo(const Duration(hours: 23, minutes: 59));
      expect(
        battle.state.sections['s-1']!.lockedUntil,
        equals(const Duration(days: 1)),
      );
      expect(battle.timers, hasLength(1));

      battle.advanceTo(const Duration(days: 3));
      expect(battle.state.sections['s-1']!.lockedUntil, isNull);
      expect(battle.timersFired, equals(1));
      expect(battle.timers, isEmpty);
    });

    test('refuses to go back in time or to schedule in the past', () {
      final battle = start()..advanceTo(const Duration(hours: 1));

      expect(() => battle.advanceTo(Duration.zero), throwsArgumentError);
      expect(
        () => battle.schedule(Duration.zero, const SectionUnlocks('s-1')),
        throwsArgumentError,
      );
    });

    test('fails on a timer whose section is gone', () {
      final battle = start()
        ..schedule(const Duration(minutes: 1), const SectionUnlocks('s-9'));

      expect(
        () => battle.advanceTo(const Duration(hours: 1)),
        throwsStateError,
      );
    });
  });
}

extension on BattleSetup {
  BattleSetup copyTeams(List<TeamSetup> Function(List<TeamSetup>) change) =>
      BattleSetup(
        battleId: battleId,
        mapId: mapId,
        seed: seed,
        settings: settings,
        teams: change(teams),
      );
}

BattleSetup _withWeapons(List<String> weapons) => BattleSetup(
  battleId: 'b',
  mapId: 'valley',
  seed: 1,
  settings: planData.battle,
  teams: [
    TeamSetup(
      id: 'red',
      sections: [
        SectionSetup(id: 's-1', accountId: 'a', units: [], weapons: weapons),
      ],
    ),
    const TeamSetup(
      id: 'blue',
      sections: [SectionSetup(id: 's-2', accountId: 'b', units: [])],
    ),
  ],
);
