import 'package:battle_host/battle_host.dart';
import 'package:battle_pathfinding/battle_pathfinding.dart';
import 'package:battle_protocol/battle_protocol.dart';
import 'package:battle_rules/battle_rules.dart';
import 'package:test/test.dart';

import '../../helpers/fixtures.dart';
import '../../helpers/orders.dart';
import '../../helpers/plain.dart';

void main() {
  group(FogOfWar, () {
    late FogFixture f;

    setUp(() => f = FogFixture());

    /// Puts [id] in storage.
    void store(String id) => f.battle.change(
      (state) => state.withUnit(
        state.units[id]!.copyWith(location: const Stored(), clearCell: true),
      ),
    );

    /// The sets of every section, as a fresh fog of war computes them.
    Map<String, List<List<String>>> fresh(Battle battle) {
      final fog = FogOfWar(
        battle: battle,
        world: battle.orders.world,
        vision: Vision(planData.terrain),
      );
      return {
        for (final section in battle.state.sections.keys)
          section: _sorted(fog.of(section)),
      };
    }

    Map<String, List<List<String>>> kept(Battle battle) => {
      for (final section in battle.state.sections.keys)
        section: _sorted(battle.orders.fog.of(section)),
    };

    group('what a section sees', () {
      test('MAP-29 a section knows its own units, wherever they are, its '
          "team's HQ, and no other unit out of its sight", () {
        expect(
          f.units('s-1'),
          equals({
            'hq-team-1',
            'commander-1',
            'soldier-1',
            'scout-1',
            'radio-1',
            'mortar-1',
            'truck-1',
          }),
        );
        expect(
          f.units('s-2'),
          equals({'hq-team-2', 'commander-2', 'soldier-2', 'soldier-4'}),
        );
        expect(f.units('s-3'), equals({'hq-team-1', 'soldier-3'}));
      });

      test('MAP-31 COMBAT-11 a unit out of range is not seen', () {
        f
          ..place('soldier-1', const CellRef(20, 15))
          ..place('soldier-2', const CellRef(22, 15));
        expect(f.units('s-1'), contains('soldier-2'));
        expect(f.units('s-2'), contains('soldier-1'));

        f.place('soldier-2', const CellRef(24, 15));
        expect(f.units('s-1'), isNot(contains('soldier-2')));
      });

      group('MAP-51 decision 267 camouflage', () {
        test('an enemy soldier is seen at 20 m and not at 22 m, nor fired '
            'at', () {
          f
            ..place('soldier-1', const CellRef(20, 15))
            ..place('soldier-2', const CellRef(22, 15));
          expect(f.units('s-1'), contains('soldier-2'));

          // 22.4 m: within the soldier's 30 m and its rifle's, but past the
          // 20 m its sight keeps toward 10 m of camouflage.
          f.place('soldier-2', const CellRef(22, 16));
          expect(f.units('s-1'), isNot(contains('soldier-2')));
          expect(
            f
                .send(const Fire(unitId: 'soldier-1', targetId: 'soldier-2'))
                .refusal
                ?.code,
            equals('target_not_seen'),
          );
        });

        test('a friend is never hidden: an ally is seen at 30 m', () {
          f
            ..place('soldier-1', const CellRef(20, 15))
            ..place('soldier-3', const CellRef(23, 15))
            ..place('soldier-2', const CellRef(20, 18));
          expect(f.units('s-1'), contains('soldier-3'));
          expect(f.units('s-3'), contains('soldier-1'));
          expect(f.units('s-1'), isNot(contains('soldier-2')));
        });

        test('a unit with no camouflage is seen at 30 m', () {
          f
            ..place('soldier-2', const CellRef(20, 15))
            ..place('truck-1', const CellRef(23, 15));
          expect(f.units('s-2'), contains('truck-1'));

          f.place('truck-1', const CellRef(24, 15));
          expect(f.units('s-2'), isNot(contains('truck-1')));
        });
      });

      test('MAP-31 decision 59 a unit in fog is not seen', () {
        // The scout sees a soldier 140 m away in clear weather, 50 m in fog.
        f
          ..place('scout-1', const CellRef(20, 15))
          ..place('soldier-2', const CellRef(26, 15));
        expect(f.units('s-1'), contains('soldier-2'));

        f.weather('fog');
        expect(f.units('s-1'), isNot(contains('soldier-2')));

        f.place('soldier-2', const CellRef(25, 15));
        expect(f.units('s-1'), contains('soldier-2'));
      });

      test('MAP-27 a unit behind a forest is not seen', () {
        f
          ..place('scout-1', const CellRef(10, 5))
          ..place('soldier-2', const CellRef(22, 5));
        expect(f.units('s-1'), isNot(contains('soldier-2')));

        // As far, with no wood in between.
        f.place('soldier-2', const CellRef(10, 17));
        expect(f.units('s-1'), contains('soldier-2'));
      });

      test('MAP-26 a unit behind a hill is not seen, nor fired at', () {
        f
          ..place('soldier-1', const CellRef(49, 15))
          ..place('soldier-2', const CellRef(51, 15));
        expect(f.units('s-1'), isNot(contains('soldier-2')));
        expect(
          f
              .send(const Fire(unitId: 'soldier-1', targetId: 'soldier-2'))
              .refusal
              ?.code,
          equals('target_not_seen'),
        );

        // As far, beside the ridge.
        f
          ..place('soldier-1', const CellRef(49, 5))
          ..place('soldier-2', const CellRef(51, 5));
        expect(f.units('s-1'), contains('soldier-2'));
      });

      test('MAP-33 standing higher, a unit sees farther', () {
        f
          ..place('soldier-1', const CellRef(51, 15))
          ..place('soldier-2', const CellRef(56, 15));
        expect(f.units('s-1'), isNot(contains('soldier-2')));

        f
          ..place('soldier-1', const CellRef(50, 15))
          ..place('soldier-2', const CellRef(55, 15));
        expect(f.units('s-1'), contains('soldier-2'));
      });

      test('UNIT-34 decision 184 observing widens the set, until it ends', () {
        f
          ..weather('fog')
          ..place('scout-1', const CellRef(20, 15))
          ..place('soldier-2', const CellRef(26, 15));
        expect(f.units('s-1'), isNot(contains('soldier-2')));

        expect(f.send(const Observe(unitId: 'scout-1')).refusal, isNull);
        expect(f.units('s-1'), contains('soldier-2'));

        f.wait(const Duration(minutes: 31));
        expect(f.units('s-1'), isNot(contains('soldier-2')));
      });

      test('MAP-30 COMBAT-11 a unit fires only at what it sees itself', () {
        f
          ..place('soldier-1', const CellRef(45, 5))
          ..place('scout-1', const CellRef(45, 3))
          ..place('soldier-2', const CellRef(47, 7));
        // The scout sees it; the soldier, in rifle range, does not: the
        // section knows it.
        expect(f.units('s-1'), contains('soldier-2'));
        expect(
          f
              .send(const Fire(unitId: 'soldier-1', targetId: 'soldier-2'))
              .refusal
              ?.code,
          equals('target_not_seen'),
        );
      });
    });

    group('radios', () {
      setUp(() {
        f
          ..place('soldier-2', const CellRef(30, 15))
          ..place('scout-1', const CellRef(40, 15))
          ..place('soldier-3', const CellRef(40, 5));
      });

      test('UNIT-36 MAP-29 a radio relays a scout report in its range to an '
          'allied section, and not one out of its range', () {
        expect(f.units('s-1'), contains('soldier-2'));
        expect(f.units('s-3'), isNot(contains('soldier-2')));

        f.place('radio-1', const CellRef(40, 10));
        expect(f.fog.reportingScouts('team-1'), equals({'scout-1'}));
        expect(f.units('s-3'), contains('soldier-2'));

        f.place('radio-1', const CellRef(60, 10));
        expect(f.fog.reportingScouts('team-1'), isEmpty);
        expect(f.units('s-3'), isNot(contains('soldier-2')));
      });

      test('UNIT-34 a stored scout or one of the other team reports '
          'nothing', () {
        f.place('radio-1', const CellRef(40, 10));
        store('scout-1');

        expect(f.fog.reportingScouts('team-1'), isEmpty);
        expect(f.fog.reportingScouts('team-2'), isEmpty);
      });

      test('decision 21 a unit of an allied section is seen only when one of '
          'the section units sees it', () {
        f
          ..place('radio-1', const CellRef(40, 10))
          ..place('soldier-1', const CellRef(30, 18));
        // The scout sees soldier-1, but reports enemies only.
        expect(f.units('s-3'), isNot(contains('soldier-1')));

        f.place('soldier-3', const CellRef(32, 18));
        expect(f.units('s-3'), contains('soldier-1'));
        expect(f.units('s-1'), contains('soldier-3'));
      });

      test('COMBAT-12 artillery fires at a position a scout of an allied '
          'section reports through a radio of its team', () {
        f
          ..place('mortar-1', const CellRef(0, 15))
          ..place('radio-1', const CellRef(40, 10))
          ..changeSection('radio-1', 's-3')
          ..changeSection('scout-1', 's-3');
        final target = centreOf(f.battle, const CellRef(30, 15));

        expect(
          f.send(FireAtPosition(unitId: 'mortar-1', target: target)).refusal,
          isNull,
        );

        f
          ..place('radio-1', const CellRef(60, 10))
          ..send(const Reload(unitId: 'mortar-1'))
          ..wait(const Duration(minutes: 1))
          ..changeUnit(
            'mortar-1',
            (unit) => unit.copyWith(
              pool: ApPool.full(
                max: unit.pool.max,
                recoveryDelayS: unit.pool.recoveryDelayS,
                at: f.battle.time,
              ),
            ),
          );
        expect(
          f
              .send(FireAtPosition(unitId: 'mortar-1', target: target))
              .refusal
              ?.code,
          equals('position_not_seen'),
        );
      });
    });

    group('what every section knows', () {
      test('MAP-49 decision 232 its own HQ, and an enemy HQ only while seen '
          'or reported', () {
        expect(f.units('s-1'), contains('hq-team-1'));
        expect(f.units('s-3'), contains('hq-team-1'));
        expect(f.units('s-1'), isNot(contains('hq-team-2')));

        f
          ..place('scout-1', const CellRef(70, 15))
          ..place('radio-1', const CellRef(70, 10));
        expect(f.units('s-1'), containsAll(['hq-team-1', 'hq-team-2']));
        expect(f.units('s-3'), containsAll(['hq-team-1', 'hq-team-2']));
        expect(f.units('s-2'), isNot(contains('hq-team-1')));

        // The HQ moves out of sight.
        f.place('hq-team-2', const CellRef(40, 0));
        expect(f.units('s-1'), isNot(contains('hq-team-2')));
        expect(f.units('s-3'), isNot(contains('hq-team-2')));
      });

      group('RELIC-30 decision 274 Q-REL-22 the relics out of its fog', () {
        Set<String> relics(String section) => f.fog.of(section).relics;

        /// Moves the relic [id] to [cell].
        void moveRelic(String id, CellRef cell) => f.battle.change(
          (state) => state.withRelic(state.relics[id]!.copyWith(cell: cell)),
        );

        test('no section sees a relic its units are far from', () {
          for (final section in ['s-1', 's-2', 's-3']) {
            expect(relics(section), isEmpty, reason: section);
          }
        });

        test('a unit that sees the ground a relic stands on shows it to its '
            'section, not to an ally, and no more once it walks away', () {
          f.place('soldier-1', const CellRef(40, 2));
          expect(relics('s-1'), contains('relic-1'));
          expect(relics('s-3'), isEmpty);
          expect(relics('s-2'), isEmpty);

          f.place('soldier-1', const CellRef(20, 15));
          expect(relics('s-1'), isEmpty);
        });

        test("its team's HQ shows a relic to every section of the team", () {
          f.place('hq-team-1', const CellRef(46, 3));
          expect(relics('s-1'), contains('relic-4'));
          expect(relics('s-3'), contains('relic-4'));
          expect(relics('s-2'), isEmpty);
        });

        test('a scout reporting through a radio shows a relic to every '
            'section of its team', () {
          f.place('scout-1', const CellRef(48, 8));
          expect(relics('s-1'), contains('relic-5'));
          expect(relics('s-3'), isEmpty);

          f.place('radio-1', const CellRef(48, 19));
          expect(relics('s-3'), contains('relic-5'));
          expect(kept(f.battle), equals(fresh(f.battle)));
        });

        test('a relic that moves into sight, or out of it, is shown or '
            'hidden', () {
          moveRelic('relic-3', const CellRef(1, 17));
          expect(relics('s-1'), {'relic-3'});
          expect(relics('s-3'), {'relic-3'});

          moveRelic('relic-3', const CellRef(44, 0));
          expect(relics('s-1'), isEmpty);
          f.battle.change((state) => state.withoutRelic('relic-1'));
          expect(relics('s-1'), isEmpty);
          expect(kept(f.battle), equals(fresh(f.battle)));
        });

        test('MAP-28 an object destroyed opens the line to a relic behind '
            'it', () {
          f.place('soldier-1', const CellRef(59, 5));
          moveRelic('relic-2', const CellRef(61, 5));
          expect(relics('s-1'), isEmpty);

          final worlds = f.battle.orders.worlds;
          worlds.hit(worlds.objectsOn(const CellRef(60, 5)).single, 1000000000);
          expect(relics('s-1'), {'relic-2'});
          expect(kept(f.battle), equals(fresh(f.battle)));
        });
      });

      test('HQ-18 a destroyed HQ is seen by nobody', () {
        f.place('soldier-1', const CellRef(77, 19));
        expect(f.units('s-1'), contains('hq-team-2'));

        f.battle.change((state) => state.withoutUnit('hq-team-2'));
        expect(f.units('s-1'), isNot(contains('hq-team-2')));
        expect(f.units('s-2'), isNot(contains('hq-team-2')));
      });

      group('HQ-52 decisions 263, 264 the HQ sees for its team', () {
        /// Moves the HQ of team-1 to [cell].
        void moveHq(CellRef cell) => f.place('hq-team-1', cell);

        test('decision 264 every section of the team sees within the '
            "HQ's vision range, with no manager", () {
          expect(f.battle.state.teams['team-1']!.managerAccountId, isNull);
          // The HQ sees 30 m: 20 m toward a soldier's camouflage.
          f.place('soldier-2', const CellRef(2, 19));

          expect(f.units('s-1'), contains('soldier-2'));
          expect(f.units('s-3'), contains('soldier-2'));
          expect(f.units('s-1'), contains('hq-team-1'));

          f.place('soldier-2', const CellRef(3, 19));
          expect(f.units('s-1'), isNot(contains('soldier-2')));
          expect(f.units('s-3'), isNot(contains('soldier-2')));
        });

        test('decision 237 the enemy team gets nothing of it', () {
          f
            ..place('soldier-3', const CellRef(78, 19))
            ..place('soldier-2', const CellRef(2, 19));

          // Team-2's HQ sees soldier-3; team-1's does not lend its sight.
          expect(f.units('s-2'), contains('soldier-3'));
          expect(f.units('s-2'), isNot(contains('soldier-1')));
          expect(f.units('s-1'), contains('soldier-2'));
        });

        test('HQ-51 a transfer changes nothing of what the team sees', () {
          f.place('soldier-2', const CellRef(2, 19));
          f.battle.change(
            (state) =>
                state.withTeam(state.teams['team-1']!.withManager('a-3')),
          );

          expect(f.units('s-1'), contains('soldier-2'));
          expect(f.units('s-3'), contains('soldier-2'));
          expect(kept(f.battle), equals(fresh(f.battle)));
        });

        test('HQ-10 a moved HQ sees from where it stands', () {
          f.place('soldier-2', const CellRef(30, 19));
          expect(f.units('s-3'), isNot(contains('soldier-2')));

          moveHq(const CellRef(29, 19));
          expect(f.units('s-3'), contains('soldier-2'));
          expect(kept(f.battle), equals(fresh(f.battle)));
        });

        test('MAP-49 it sees an enemy HQ in its sight', () {
          moveHq(const CellRef(77, 19));
          expect(f.units('s-1'), contains('hq-team-2'));
          expect(f.units('s-3'), contains('hq-team-2'));
        });

        test('HQ-18 a destroyed HQ sees nothing', () {
          f.place('soldier-2', const CellRef(2, 19));
          expect(f.units('s-1'), contains('soldier-2'));

          f.battle.change((state) => state.withoutUnit('hq-team-1'));
          expect(f.units('s-1'), isNot(contains('soldier-2')));
          expect(f.units('s-3'), isNot(contains('soldier-2')));
        });
      });

      test('throws an $ArgumentError for a section not in the battle', () {
        expect(() => f.fog.of('s-9'), throwsArgumentError);
      });
    });

    group('units leaving the field', () {
      setUp(() {
        f
          ..place('soldier-1', const CellRef(20, 15))
          ..place('soldier-2', const CellRef(22, 15));
      });

      test('HQ-29 a stored unit leaves every set but its own section', () {
        expect(f.units('s-2'), contains('soldier-1'));

        store('soldier-1');
        expect(f.units('s-2'), isNot(contains('soldier-1')));
        expect(f.units('s-1'), contains('soldier-1'));
      });

      test('COMBAT-54 a carried unit sees from its transport and is not seen '
          'on its own', () {
        f
          ..place('truck-1', const CellRef(21, 15))
          ..changeUnit(
            'soldier-1',
            (unit) => unit.copyWith(location: const Carried('truck-1')),
          );
        expect(f.units('s-2'), contains('truck-1'));
        expect(f.units('s-2'), isNot(contains('soldier-1')));
        expect(f.units('s-1'), contains('soldier-2'));
      });

      test('a unit gone from the battle leaves every set', () {
        f.battle.change((state) => state.withoutUnit('soldier-1'));
        expect(f.units('s-2'), isNot(contains('soldier-1')));
        expect(f.units('s-1'), isNot(contains('soldier-1')));
      });

      test('SOC-29 a unit that changes section is known as its new '
          'section unit', () {
        f.changeSection('soldier-2', 's-1');
        expect(f.units('s-1'), contains('soldier-2'));
        expect(f.units('s-2'), isNot(contains('soldier-2')));
      });
    });

    group('sync', () {
      test('runs once per tick of the host, and not when asked not to', () {
        f.place('soldier-2', const CellRef(5, 5));
        f.clock.advance(const Duration(seconds: 1));
        f.host.advance(see: false);
        expect(f.fog.linesChecked, isZero);

        f.wait(const Duration(seconds: 1));
        expect(f.fog.linesChecked, isPositive);
      });

      test('checks nothing again when nothing changed, and only what moved '
          'when one unit moves', () {
        for (final (index, id) in [
          'soldier-1',
          'scout-1',
          'radio-1',
          'soldier-3',
          'soldier-2',
          'soldier-4',
          'commander-2',
        ].indexed) {
          f.place(id, CellRef(20 + index * 2, 12 + index % 3));
        }
        f.wait(const Duration(seconds: 1));
        final first = f.fog.linesChecked;

        f.wait(const Duration(seconds: 1));
        expect(f.fog.linesChecked, equals(first));

        f
          ..place('soldier-4', const CellRef(22, 18))
          ..wait(const Duration(seconds: 1));
        // At most the lines from and to the one unit that moved, and from it
        // to the HQs.
        final units = f.battle.state.units.values.where((u) => u.onField);
        expect(
          f.fog.linesChecked - first,
          lessThanOrEqualTo((units.length - 1) * 2 + 2),
        );
        expect(kept(f.battle), equals(fresh(f.battle)));
      });

      test('MAP-28 an object destroyed opens the lines across it', () {
        f
          ..place('soldier-1', const CellRef(59, 5))
          ..place('soldier-2', const CellRef(61, 5));
        expect(f.units('s-1'), isNot(contains('soldier-2')));

        final worlds = f.battle.orders.worlds;
        worlds.hit(worlds.objectsOn(const CellRef(60, 5)).single, 1000000000);
        expect(f.units('s-1'), contains('soldier-2'));
      });

      test('keeps the sets a fresh fog of war computes, through moves, '
          'storage, weather, craters and observing', () {
        final random = XorshiftRandom(5);
        final ids = f.battle.state.units.keys.toList();
        for (var round = 0; round < 40; round++) {
          final id = ids[(random.nextDouble() * ids.length).floor()];
          final roll = random.nextDouble();
          if (roll < 0.1) {
            store(id);
          } else if (roll < 0.15) {
            f.weather(random.nextDouble() < 0.5 ? 'fog' : 'clear');
          } else if (roll < 0.2) {
            f
              ..place('mortar-1', const CellRef(30, 15))
              ..place('scout-1', const CellRef(34, 15))
              ..send(
                FireAtPosition(
                  unitId: 'mortar-1',
                  target: centreOf(f.battle, const CellRef(38, 15)),
                ),
              );
          } else if (roll < 0.25) {
            f
              ..place('scout-1', const CellRef(30, 14))
              ..send(const Observe(unitId: 'scout-1'));
          } else {
            f.place(
              id,
              CellRef(
                20 + (random.nextDouble() * 50).floor(),
                (random.nextDouble() * plainDepth).floor(),
              ),
            );
          }
          f.wait(const Duration(minutes: 7));
          expect(kept(f.battle), equals(fresh(f.battle)), reason: '$round');
        }
      });
    });

    group('recovery', () {
      test('a recovered host gives the same visible sets as a host that '
          'never stopped', () async {
        f
          ..place('soldier-1', const CellRef(20, 15))
          ..place('scout-1', const CellRef(40, 15))
          ..place('radio-1', const CellRef(40, 10))
          ..place('soldier-3', const CellRef(40, 5))
          ..place('soldier-2', const CellRef(30, 18))
          ..place('soldier-4', const CellRef(45, 2));
        f.host.snapshot('f-1');
        f
          ..send(
            Move(
              unitId: 'soldier-2',
              to: centreOf(f.battle, const CellRef(25, 15)),
            ),
            section: 's-2',
          )
          ..send(const Observe(unitId: 'scout-1'))
          ..wait(const Duration(minutes: 1));
        await f.host.settle();

        final other = f.hostOn(f.wal, f.logs, f.snapshots);
        final recovered = await other.recover('f-1');

        expect(kept(recovered), equals(kept(f.battle)));
        expect(kept(recovered)['s-3']!.first, contains('soldier-2'));
      });
    });
  });
}

/// The units of [sight], sorted, to compare.
List<List<String>> _sorted(SectionSight sight) => [
  sight.units.toList()..sort(),
  sight.relics.toList()..sort(),
];

extension on FogFixture {
  void changeUnit(String id, UnitState Function(UnitState unit) change) =>
      battle.change((state) => state.withUnit(change(state.units[id]!)));

  void changeSection(String id, String section) =>
      changeUnit(id, (unit) => unit.copyWith(owner: SectionOwner(section)));
}
