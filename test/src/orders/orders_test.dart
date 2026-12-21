import 'package:battle_host/battle_host.dart';
import 'package:battle_pathfinding/battle_pathfinding.dart' hide CraterDug;
import 'package:battle_protocol/battle_protocol.dart';
import 'package:battle_rules/battle_rules.dart';
import 'package:test/test.dart';

import '../../helpers/fixtures.dart';
import '../../helpers/orders.dart';

void main() {
  late OrdersFixture f;

  setUp(() => f = OrdersFixture());

  WeaponType weaponType(String id) => planData.combat.weaponTypes[id]!;

  void place(String id, CellRef cell) =>
      f.changeUnit(id, (unit) => unit.copyWith(cell: cell));

  /// Brings soldier-2 within 15 m of soldier-1 and commander-1: in rifle
  /// range and in their sight, through its camouflage (decisions 266, 267).
  void closeIn() => place('soldier-2', const CellRef(1, 1));

  void hurt(String id, double hp) => f.changeUnit(
    id,
    (unit) => unit.copyWith(
      health: Health(current: hp, max: unit.health.max),
    ),
  );

  String? refusalOf(Order order, {String section = 's-1'}) =>
      f.send(order, section: section, account: 'a-${section[2]}').refusal?.code;

  List<BattleEvent> eventsOf(Order order) {
    final handled = f.send(order);
    expect(handled.refusal, isNull, reason: '$order');
    return handled.events;
  }

  /// The events the battle made on its own since the last command.
  List<BattleEvent> hostEvents() => [
    for (final entry in f.entries.reversed.takeWhile((e) => e.command == null))
      ...entry.events,
  ];

  group('waiting orders (Q-CBT-41, deferred from M4.11)', () {
    test('Q-CBT-41 a shot waiting for its weapon is carried out when its '
        'wait ends', () {
      const fire = Fire(unitId: 'soldier-1', targetId: 'soldier-2');
      closeIn();
      eventsOf(fire);
      final nextShotAt = f.unit('soldier-1').weapon.nextShotAt;
      final ap = f.unit('soldier-1').pool.apAt(f.battle.time);

      final events = eventsOf(fire);
      final seq = f.entries.last.command!.seq!;
      expect(events, equals([OrderDelayed(seq: seq, until: nextShotAt)]));
      // Nothing is paid before it runs.
      expect(f.unit('soldier-1').pool.apAt(f.battle.time), ap);

      f.wait(nextShotAt - f.battle.time);
      expect(hostEvents().whereType<Attacked>(), hasLength(1));
      expect(f.entries.last.at, equals(nextShotAt));
    });

    test('a shot waiting for its weapon whose target died before the wait '
        'ends is refused when it ends', () {
      const fire = Fire(unitId: 'soldier-1', targetId: 'soldier-2');
      closeIn();
      f
        ..send(fire)
        ..send(fire);
      final seq = f.entries.last.command!.seq!;
      final nextShotAt = f.unit('soldier-1').weapon.nextShotAt;

      f.battle.change((state) => state.withoutUnit('soldier-2'));
      f.wait(nextShotAt - f.battle.time);

      expect(
        hostEvents(),
        equals([OrderRefused(seq: seq, reason: 'unknown_target')]),
      );
    });

    test("COMBAT-06 a heal beyond the medic's AP is refused, and accepted "
        'once they have recovered', () {
      hurt('soldier-1', 50);
      f.drain('medic-1');
      const heal = Heal(unitId: 'medic-1', targetId: 'soldier-1');

      expect(refusalOf(heal), equals('not_enough_ap'));
      expect(f.unit('soldier-1').health.current, equals(50));

      // heal_ap 10 at 1 AP per hour.
      f.wait(const Duration(hours: 10));
      expect(
        eventsOf(heal),
        equals([
          const UnitHealed(unitId: 'medic-1', targetId: 'soldier-1', hp: 70),
        ]),
      );
    });
  });

  group('movement', () {
    test('MAP-04 a move without a path follows a searched one', () {
      final from = f.unit('soldier-1').cell;
      final events = eventsOf(
        Move(unitId: 'soldier-1', to: centreOf(f.battle, const CellRef(4, 1))),
      );

      final soldier = f.unit('soldier-1');
      expect(soldier.cell, equals(const CellRef(4, 1)));
      expect(soldier.movingFrom, equals(from));
      expect(soldier.movingSince, equals(f.battle.time));
      final arrives = soldier.movingUntil!;
      expect(
        events,
        equals([MoveStarted(moverId: 'soldier-1', arrivesAt: arrives)]),
      );
      expect(arrives, greaterThan(Duration.zero));
      expect(soldier.pool.apAt(arrives), lessThan(30));
    });

    test('stack decision 8 checks the client path cell by cell', () {
      expect(
        refusalOf(
          Move(
            unitId: 'soldier-1',
            to: centreOf(f.battle, const CellRef(1, 0)),
            path: const [Cell(1, 2), Cell(1, 1), Cell(1, 0)],
          ),
        ),
        isNull,
      );
      expect(
        refusalOf(
          Move(
            unitId: 'jeep-1',
            to: centreOf(f.battle, const CellRef(6, 2)),
            path: const [Cell(4, 2), Cell(5, 2), Cell(6, 2)],
          ),
        ),
        equals('impassable'),
      );
      expect(
        refusalOf(
          Move(
            unitId: 'jeep-1',
            to: centreOf(f.battle, const CellRef(4, 1)),
            path: const [Cell(3, 1), Cell(4, 1)],
          ),
        ),
        equals('path_not_from_mover'),
      );
      expect(
        refusalOf(
          Move(
            unitId: 'jeep-1',
            to: centreOf(f.battle, const CellRef(4, 1)),
            path: const [Cell(4, 2), Cell(40, 1)],
          ),
        ),
        equals('off_map'),
      );
    });

    test('refuses a goal off the map or out of reach', () {
      expect(
        refusalOf(Move(unitId: 'soldier-1', to: Position.metres(-50, 10, 10))),
        equals('off_map'),
      );
      expect(
        refusalOf(
          Move(unitId: 'jeep-1', to: centreOf(f.battle, const CellRef(8, 0))),
        ),
        isNull,
      );
      expect(
        refusalOf(
          Move(unitId: 'jeep-1', to: centreOf(f.battle, const CellRef(11, 7))),
        ),
        equals('no_path'),
      );
    });

    test('a carried unit and a unit with a loaded mortar do not '
        'move', () {
      final to = centreOf(f.battle, const CellRef(1, 1));
      expect(
        refusalOf(Move(unitId: 'mortar-1', to: to)),
        equals('weapon_loaded'),
      );
      place('medic-1', const CellRef(2, 2));
      f.send(const Embark(unitId: 'medic-1', transportId: 'truck-1'));
      expect(refusalOf(Move(unitId: 'medic-1', to: to)), equals('carried'));
    });

    test('COMBAT-09 a move interrupts a build: its AP are lost, its progress '
        'kept, and any unit may resume it', () {
      eventsOf(
        const Build(
          unitId: 'engineer-1',
          structure: 'wall',
          cells: [Cell(3, 4)],
        ),
      );
      f.wait(const Duration(minutes: 1));

      final events = eventsOf(
        Move(unitId: 'engineer-1', to: centreOf(f.battle, const CellRef(2, 4))),
      );
      expect(
        events.last,
        equals(
          const WorkInterrupted(unitId: 'engineer-1', workId: 'wall@(3, 4)'),
        ),
      );
      final work = f.unit('engineer-1').work!;
      expect(work.action.startedAt, isNull);
      expect(work.action.progress, greaterThan(0));

      expect(
        refusalOf(const Resume(unitId: 'soldier-1', workId: 'trap@(0, 0)')),
        equals('unknown_work'),
      );
      final resumed = eventsOf(
        const Resume(unitId: 'soldier-1', workId: 'wall@(3, 4)'),
      );
      expect(
        resumed,
        equals([
          WorkResumed(
            unitId: 'soldier-1',
            workId: 'wall@(3, 4)',
            endsAt: f.battle.time + const Duration(minutes: 4),
          ),
        ]),
      );
      expect(f.unit('engineer-1').work, isNull);
      f.wait(const Duration(minutes: 4));
      expect(hostEvents().single, isA<StructureBuilt>());
    });

    group('the HQ, a unit of its team (decision 265)', () {
      final hq = hqId('team-1');
      final heal = planData.units.unitTypes['hq']!.heal!;
      const near = CellRef(0, 1);

      UnitState hqUnit() => f.unit(hq);

      void addSection(String id, String team) => f.battle.change(
        (state) => state.withSection(
          SectionState(
            id: id,
            accountId: 'a-${id[2]}',
            team: team,
            money: 0,
            xp: 0,
          ),
        ),
      );

      test("HQ-01 stands at its team's starting point, owned by its team", () {
        final unit = hqUnit();
        expect(unit.cell, equals(const CellRef(0, 0)));
        expect(unit.sectionId, isNull);
        expect(unit.isOwnedByTeam('team-1'), isTrue);
        expect(unit.location, isA<Deployed>());
        expect(f.battle.state.hqOf('team-1')?.id, equals(hq));
      });

      test('decision 265 it has no section, where a shooter or a prisoner '
          'needs one', () {
        expect(f.unit('soldier-1').requiredSectionId, equals('s-1'));
        expect(() => hqUnit().requiredSectionId, throwsStateError);
      });

      test('HQ-10 decision 236 a section that signs in during its move gets '
          'its arrival time, and where and when its move started', () {
        final from = hqUnit().cell!;
        final since = f.battle.time;
        eventsOf(Move(unitId: hq, to: centreOf(f.battle, const CellRef(1, 0))));
        f.wait(const Duration(minutes: 30));
        SectionViews views() => SectionViews(f.battle);
        UnitView seen() => views()
            .whole('s-1', f.battle.orders.fog.of('s-1'))
            .units
            .singleWhere((unit) => unit.unitId == hq);

        expect(hqUnit().movingUntil, isNotNull);
        expect(seen().movingUntil, equals(hqUnit().movingUntil));
        expect(seen().movingFrom, equals(views().positionOf(from)));
        expect(seen().movingSince, equals(since));

        f.wait(const Duration(hours: 2));
        expect(seen().movingUntil, isNull);
        expect(seen().movingFrom, isNull);
        expect(seen().movingSince, isNull);
      });

      test('HQ-10 the manager moves the HQ', () {
        final free = eventsOf(
          Move(unitId: hq, to: centreOf(f.battle, const CellRef(1, 0))),
        );
        expect(free.single, isA<MoveStarted>());
        expect(hqUnit().cell, equals(const CellRef(1, 0)));
        expect(
          refusalOf(Move(unitId: hq, to: Position.metres(-5, 5, 10))),
          equals('off_map'),
        );
      });

      test('HQ-14 a 10 m move on flat grass costs 2 AP and takes 2 hours', () {
        final before = hqUnit().pool.apAt(f.battle.time);
        eventsOf(Move(unitId: hq, to: centreOf(f.battle, const CellRef(1, 0))));
        final moved = hqUnit();
        expect(
          moved.movingUntil! - f.battle.time,
          equals(const Duration(hours: 2)),
        );
        expect(moved.pool.apAt(f.battle.time), closeTo(before - 2, 1e-6));
      });

      group("HQ-09 only its team's manager orders it", () {
        test('another section of its team is refused', () {
          addSection('s-3', 'team-1');

          expect(
            refusalOf(
              Move(unitId: hq, to: centreOf(f.battle, const CellRef(1, 0))),
              section: 's-3',
            ),
            equals('not_manager'),
          );
        });

        test('a section of another team is refused', () {
          expect(
            refusalOf(
              Move(unitId: hq, to: centreOf(f.battle, const CellRef(1, 0))),
              section: 's-2',
            ),
            equals('not_your_unit'),
          );
        });
      });

      test('HQ-14 refuses an HQ move beyond its AP', () {
        final cell = hqUnit().cell;
        f.drain(hq);
        final to = centreOf(f.battle, const CellRef(1, 0));

        expect(refusalOf(Move(unitId: hq, to: to)), equals('not_enough_ap'));
        expect(hqUnit().cell, equals(cell));
        // 10 m at 0.2 AP per metre: back within a day at 1 AP per hour.
        f.wait(const Duration(days: 1));
        expect(eventsOf(Move(unitId: hq, to: to)).single, isA<MoveStarted>());
      });

      test('HQ-12 a unit in the path of the HQ ends its move order', () {
        final blocked = eventsOf(
          Move(
            unitId: hq,
            to: centreOf(f.battle, const CellRef(3, 0)),
            path: const [Cell(0, 0), Cell(1, 0), Cell(2, 0), Cell(3, 0)],
          ),
        );
        expect(blocked, hasLength(2));
        expect(
          blocked.last,
          equals(
            MoveStopped(
              moverId: hq,
              at: centreOf(f.battle, const CellRef(1, 0)),
            ),
          ),
        );
        expect(hqUnit().cell, equals(const CellRef(1, 0)));
      });

      group('HQ-17 it has no weapon, is never stored nor deployed', () {
        test('a shot is refused', () {
          expect(
            refusalOf(Fire(unitId: hq, targetId: 'soldier-2')),
            equals('no_weapon'),
          );
        });

        test('a store is refused', () {
          expect(refusalOf(Store(unitId: hq)), equals('never_stored'));
        });

        test('a recall is refused', () {
          expect(refusalOf(Recall(unitId: hq)), equals('never_stored'));
        });

        test('a deploy is refused', () {
          expect(refusalOf(Deploy(unitId: hq)), equals('not_stored'));
        });

        test('a weapon swap is refused', () {
          expect(
            refusalOf(SwapWeapon(unitId: hq, weapon: 'rifle')),
            equals('not_allowed'),
          );
        });
      });

      group('HQ-50 the HQ heals', () {
        test('a unit of its team in range, from its own AP, for no money '
            'and no XP', () {
          hurt('soldier-1', 50);
          place('soldier-1', near);
          final money = f.battle.state.sections['s-1']!.money;
          final xp = f.battle.state.sections['s-1']!.xp;

          expect(
            eventsOf(Heal(unitId: hq, targetId: 'soldier-1')),
            equals([
              UnitHealed(unitId: hq, targetId: 'soldier-1', hp: 50 + heal.hp),
            ]),
          );
          expect(f.unit('soldier-1').health.current, equals(50 + heal.hp));
          expect(
            hqUnit().pool.apAt(f.battle.time),
            closeTo(hqUnit().pool.max - heal.ap, 1e-6),
          );
          expect(hqUnit().xp.earned, equals(0));
          expect(f.battle.state.sections['s-1']!.money, equals(money));
          expect(f.battle.state.sections['s-1']!.xp, equals(xp));
        });

        test('a unit on another surface is refused', () {
          place('soldier-1', const CellRef(0, 1, surface: 'sky'));

          expect(
            refusalOf(Heal(unitId: hq, targetId: 'soldier-1')),
            equals('too_far'),
          );
        });

        test('an enemy, an HQ and an unknown target are refused', () {
          place('soldier-2', near);

          expect(
            refusalOf(Heal(unitId: hq, targetId: 'soldier-2')),
            equals('target_not_friendly'),
          );
          expect(
            refusalOf(Heal(unitId: hq, targetId: hq)),
            equals('target_not_healable'),
          );
          expect(
            refusalOf(Heal(unitId: hq, targetId: 'nobody')),
            equals('unknown_target'),
          );
          place('medic-1', near);
          expect(
            refusalOf(Heal(unitId: 'medic-1', targetId: hq)),
            equals('target_not_healable'),
          );
        });

        test('a pool short of heal_ap is refused until it recovers', () {
          place('soldier-1', near);
          f.drain(hq);

          expect(
            refusalOf(Heal(unitId: hq, targetId: 'soldier-1')),
            'not_enough_ap',
          );
          f.wait(const Duration(hours: 10));
          expect(
            eventsOf(Heal(unitId: hq, targetId: 'soldier-1')),
            hasLength(1),
          );
        });

        test('a unit of another section of its team is healed too', () {
          addSection('s-3', 'team-1');
          f.changeUnit(
            'soldier-2',
            (unit) => unit.copyWith(
              owner: const SectionOwner('s-3'),
              cell: near,
              health: Health(current: 30, max: unit.health.max),
            ),
          );

          expect(
            eventsOf(Heal(unitId: hq, targetId: 'soldier-2')),
            equals([
              UnitHealed(unitId: hq, targetId: 'soldier-2', hp: 30 + heal.hp),
            ]),
          );
        });

        test('a unit exactly heal_range_m away is healed, one cell further '
            'is not', () {
          final cell = hqUnit().cell!;
          place('soldier-1', CellRef(cell.x, cell.y + 2));
          expect(
            eventsOf(Heal(unitId: hq, targetId: 'soldier-1')),
            hasLength(1),
          );

          place('soldier-1', CellRef(cell.x, cell.y + 3));
          expect(
            refusalOf(Heal(unitId: hq, targetId: 'soldier-1')),
            equals('too_far'),
          );
        });

        test('a stored unit and an enemy HQ are not targets', () {
          f.changeUnit(
            'soldier-1',
            (unit) => unit.copyWith(location: const Stored(), clearCell: true),
          );

          expect(
            refusalOf(Heal(unitId: hq, targetId: 'soldier-1')),
            'unknown_target',
          );
          place(hqId('team-2'), const CellRef(1, 1));
          expect(
            refusalOf(Heal(unitId: hq, targetId: hqId('team-2'))),
            'target_not_friendly',
          );
        });

        test('healing while the HQ moves keeps its move', () {
          place('soldier-1', near);
          eventsOf(
            Move(unitId: hq, to: centreOf(f.battle, const CellRef(1, 0))),
          );
          final moving = hqUnit();

          eventsOf(Heal(unitId: hq, targetId: 'soldier-1'));

          final after = hqUnit();
          expect(after.movingUntil, moving.movingUntil);
          expect(after.cell, moving.cell);
          expect(after.health, moving.health);
        });
      });
    });

    test('MAP-38 a radio moves on a floating island like any unit; an '
        'encampment never goes onto one', () {
      final island = centreOf(f.battle, const CellRef(9, 5, surface: 'sky'));
      place('radio-1', const CellRef(9, 5, surface: 'sky'));
      f.changeUnit(
        'camp-1',
        (unit) => unit.copyWith(
          location: const Deployed(),
          cell: const CellRef(9, 4),
        ),
      );

      expect(
        refusalOf(Move(unitId: 'camp-1', to: island)),
        'island_unreachable',
      );
      expect(
        refusalOf(
          Move(
            unitId: 'camp-1',
            to: centreOf(f.battle, const CellRef(9, 4)),
            path: const [
              Cell(9, 4),
              Cell(9, 5, island: 'sky'),
              Cell(9, 4),
            ],
          ),
        ),
        'island_unreachable',
      );
      final across = centreOf(f.battle, const CellRef(10, 5, surface: 'sky'));
      expect(refusalOf(Move(unitId: 'radio-1', to: across)), isNull);
      expect(f.unit('radio-1').cell, const CellRef(10, 5, surface: 'sky'));
    });
  });

  group('no order, no action', () {
    test('AI-01 decision 156 a unit without an order does nothing, even with '
        'an enemy in sight', () {
      final before = stateOf(f.battle);

      f.wait(const Duration(hours: 3));
      expect(f.entries.where((entry) => entry.command == null), isEmpty);
      expect(stateOf(f.battle), equals(before));
    });

    test(
      "AI-02 an offline player's unit stays passive and can be attacked",
      () {
        expect(f.battle.state.teams['team-2']!.managerAccountId, isNull);
        closeIn();
        eventsOf(const Fire(unitId: 'commander-1', targetId: 'soldier-2'));

        f.wait(const Duration(hours: 3));
        expect(hostEvents(), isEmpty);
        expect(f.unit('soldier-2').weapon.rounds, equals(10));
      },
    );
  });

  group('the HQ manager', () {
    void join(String section, String account, Map<String, int> medals) =>
        f.battle.change(
          (state) => state.withSection(
            SectionState(
              id: section,
              accountId: account,
              team: 'team-1',
              money: 0,
              xp: 0,
              medals: medals,
            ),
          ),
        );

    List<BattleEvent> logIn(String section, String account) => f
        .send(
          const EnterBattle(),
          section: section,
          account: account,
          origin: Origin.server,
        )
        .events;

    test('HQ-07 decision 220 the first player of a team to log in manages '
        'its HQ', () {
      expect(
        logIn('s-2', 'a-2'),
        equals([const ManagerChanged(team: 'team-2', accountId: 'a-2')]),
      );
      expect(f.battle.state.teams['team-2']!.managerAccountId, 'a-2');
      expect(logIn('s-2', 'a-2'), isEmpty);
    });

    test('HQ-07 decision 220 a higher-ranking player who logs in takes the '
        'role; a lower-ranking one does not', () {
      join('s-3', 'a-3', {'gold': 1});
      join('s-4', 'a-4', {});
      // a-1 outranks a-4 on his commander's XP.
      f.changeUnit(
        'commander-1',
        (unit) => unit.copyWith(xp: const UnitXp(earned: 100)),
      );

      expect(logIn('s-4', 'a-4'), isEmpty);
      expect(
        logIn('s-3', 'a-3'),
        equals([const ManagerChanged(team: 'team-1', accountId: 'a-3')]),
      );
      expect(logIn('s-1', 'a-1'), isEmpty);
      expect(
        refusalOf(
          Move(
            unitId: hqId('team-1'),
            to: centreOf(f.battle, const CellRef(1, 0)),
          ),
        ),
        equals('not_manager'),
      );
    });

    test('HQ-07 decision 227 a player who logs in takes the role from a '
        'delegate only by ranking above the player who would hold it', () {
      join('s-1', 'a-1', {'silver': 1});
      join('s-3', 'a-3', {'gold': 1});
      join('s-4', 'a-4', {});
      join('s-5', 'a-5', {'bronze': 1});
      expect(
        eventsOf(const DelegateHq(accountId: 'a-4')),
        equals([const ManagerChanged(team: 'team-1', accountId: 'a-4')]),
      );

      // a-5 ranks above the delegate a-4, not above a-1.
      expect(logIn('s-5', 'a-5'), isEmpty);
      expect(logIn('s-1', 'a-1'), isEmpty);
      expect(f.battle.state.teams['team-1']!.managerAccountId, 'a-4');
      expect(
        logIn('s-3', 'a-3'),
        equals([const ManagerChanged(team: 'team-1', accountId: 'a-3')]),
      );
      expect(f.battle.state.teams['team-1']!.holderAccountId, 'a-3');
    });

    test('decision 227 the holder delegated to who logs in later keeps the '
        'role, as its holder', () {
      join('s-4', 'a-4', {'gold': 1});
      eventsOf(const DelegateHq(accountId: 'a-4'));

      expect(logIn('s-4', 'a-4'), isEmpty);
      final team = f.battle.state.teams['team-1']!;
      expect((team.managerAccountId, team.holderAccountId), ('a-4', 'a-4'));
    });

    test('decision 220 only the server tells that a player logs in', () {
      final refusal = f
          .send(const EnterBattle(), section: 's-2', account: 'a-2')
          .refusal!;
      expect((refusal.link, refusal.code), (CheckLink.right, 'not_server'));
      expect(f.battle.state.teams['team-2']!.managerAccountId, isNull);
    });
  });

  group('shots', () {
    test('COMBAT-11 a unit fires at a target it sees', () {
      closeIn();
      final events = eventsOf(
        const Fire(unitId: 'commander-1', targetId: 'soldier-2'),
      );

      final attack = events.single as Attacked;
      expect(attack.attackerId, equals('commander-1'));
      expect(attack.weapon, equals('rifle'));
      expect(f.unit('commander-1').weapon.rounds, equals(9));
      expect(f.unit('commander-1').pool.apAt(f.battle.time), equals(25));
    });

    test('COMBAT-11 a unit does not fire at what it does not see', () {
      // 22.4 m: in rifle range, past the 20 m a soldier sees of another.
      place('soldier-1', const CellRef(7, 2));
      place('soldier-2', const CellRef(9, 3));

      expect(
        refusalOf(const Fire(unitId: 'soldier-1', targetId: 'soldier-2')),
        equals('target_not_seen'),
      );
      expect(
        refusalOf(const Fire(unitId: 'soldier-1', targetId: 'ghost')),
        equals('unknown_target'),
      );
      expect(
        refusalOf(const Fire(unitId: 'radio-1', targetId: 'soldier-2')),
        equals('no_weapon'),
      );
    });

    test('a target beyond the range of the weapon is out of range', () {
      f.changeUnit(
        'engineer-1',
        (unit) =>
            unit.copyWith(weapon: WeaponState.ready(weaponType('explosive'))),
      );

      expect(
        refusalOf(const Fire(unitId: 'engineer-1', targetId: 'soldier-2')),
        equals('out_of_range'),
      );
    });

    test(
      'COMBAT-25 a weapon with no airborne factor cannot fire at a flyer',
      () {
        f.changeUnit('soldier-2', (unit) => unit.copyWith(flying: true));

        expect(
          refusalOf(const Fire(unitId: 'mortar-1', targetId: 'soldier-2')),
          equals('cannot_hit_flying'),
        );
      },
    );

    test('decision 247 a fire order never aims at a friend: a unit or the HQ '
        'of its own team', () {
      expect(
        refusalOf(const Fire(unitId: 'soldier-1', targetId: 'commander-1')),
        equals('target_is_friendly'),
      );
      expect(
        refusalOf(Fire(unitId: 'commander-1', targetId: hqId('team-1'))),
        equals('target_is_friendly'),
      );
      final commander = f.unit('commander-1').health;
      expect(commander.current, equals(commander.max));
    });

    test('COMBAT-34 a charge hurts every unit around it, friend or foe, and '
        'a killed unit drops its weapon (COMBAT-29)', () {
      f.changeUnit(
        'engineer-1',
        (unit) =>
            unit.copyWith(weapon: WeaponState.ready(weaponType('explosive'))),
      );
      place('soldier-2', const CellRef(2, 3));

      final events = eventsOf(
        FireAtPosition(
          unitId: 'engineer-1',
          target: centreOf(f.battle, const CellRef(2, 3)),
        ),
      );

      final attack = events.first as Attacked;
      expect(attack.hit, isTrue);
      expect(
        attack.impacts.map((i) => (i.targetId, i.friendly, i.result)),
        unorderedEquals([
          ('engineer-1', true, ImpactResult.killed),
          ('soldier-2', false, ImpactResult.killed),
        ]),
      );
      expect(events.whereType<WeaponDropped>(), hasLength(2));
      expect(f.battle.state.units, isNot(contains('soldier-2')));
      expect(f.battle.state.dropped, hasLength(2));
    });

    test('COMBAT-12 indirect fire needs a position its section sees or a '
        'scout reports', () {
      final events = eventsOf(
        FireAtPosition(
          unitId: 'mortar-1',
          target: centreOf(f.battle, const CellRef(6, 2)),
        ),
      );
      expect(events.first, isA<Attacked>());

      expect(
        refusalOf(
          FireAtPosition(
            unitId: 'soldier-1',
            target: centreOf(f.battle, const CellRef(6, 2)),
          ),
        ),
        equals('not_indirect'),
      );
      expect(
        refusalOf(
          FireAtPosition(unitId: 'mortar-1', target: Position.metres(-9, 9, 9)),
        ),
        equals('off_map'),
      );
    });

    test('decision 244 a pound is one shot per order', () {
      final gun = planData.combat.weaponTypes['mortar']!;
      final before = f.unit('mortar-1').pool.apAt(f.battle.time);

      final events = eventsOf(
        FireAtPosition(
          unitId: 'mortar-1',
          target: centreOf(f.battle, const CellRef(6, 2)),
        ),
      );

      expect(events.whereType<Attacked>(), hasLength(1));
      expect(
        before - f.unit('mortar-1').pool.apAt(f.battle.time),
        gun.apPerShot,
      );
      expect(f.unit('mortar-1').weapon.rounds, 0);
      // No standing order: nothing waits, and no shot follows however long
      // the battle goes on.
      expect(f.battle.waitingOf('mortar-1'), isEmpty);
      f.wait(const Duration(minutes: 2));
      expect(
        f.entries.expand((entry) => entry.events).whereType<Attacked>(),
        hasLength(1),
      );
      expect(f.unit('mortar-1').weapon.rounds, 0);
    });

    test('COMBAT-55 a mortar shot splashes and deforms the ground', () {
      f = OrdersFixture(seed: 50);
      const aimed = CellRef(6, 2);
      final gun = planData.combat.weaponTypes['mortar']!;
      // An enemy and a friend on the aimed cell take the splash, whoever
      // they are; soldier-3, 22 m away, takes none.
      place('soldier-2', aimed);
      place('soldier-1', aimed);

      final events = eventsOf(
        FireAtPosition(unitId: 'mortar-1', target: centreOf(f.battle, aimed)),
      );

      final attack = events.whereType<Attacked>().single;
      expect(attack.hit, isTrue);
      expect(
        attack.impacts.map((i) => (i.targetId, i.friendly)),
        unorderedEquals([('soldier-2', false), ('soldier-1', true)]),
      );
      final damage = gun.baseDamage;
      expect(f.unit('soldier-2').health.current, 100 - damage);
      expect(f.unit('soldier-1').health.current, 100 - damage);
      expect(f.unit('soldier-3').health.current, 100);
      final dug = events.whereType<CraterDug>().single;
      expect(dug.radiusM, gun.splashRadiusM);
      // A hit lands on the aimed point: its crater is dug there, on the
      // ground.
      final centre = centreOf(f.battle, aimed);
      expect((dug.at.x, dug.at.y), (centre.x, centre.y));
    });

    test('COMBAT-12 a position nobody sees nor reports cannot be targeted', () {
      f.battle.change(
        (state) => BattleState(
          units: state.units,
          sections: state.sections,
          teams: state.teams,
          relics: state.relics,
          weather: 'fog',
        ),
      );
      for (final id in ['commander-1', 'soldier-1', 'medic-1', 'engineer-1']) {
        place(id, const CellRef(0, 7));
      }
      place('scout-1', const CellRef(0, 6));

      expect(
        refusalOf(
          FireAtPosition(
            unitId: 'mortar-1',
            target: centreOf(f.battle, const CellRef(11, 7)),
          ),
        ),
        equals('position_not_seen'),
      );
      f.changeUnit(
        'engineer-1',
        (unit) =>
            unit.copyWith(weapon: WeaponState.ready(weaponType('explosive'))),
      );
      expect(
        refusalOf(
          FireAtPosition(
            unitId: 'engineer-1',
            target: centreOf(f.battle, const CellRef(11, 7)),
          ),
        ),
        equals('out_of_range'),
      );
    });

    test('COMBAT-14 decision 183 a first-person shot flies to the first hit '
        'volume on its path', () {
      // The helicopter stands between the jeep and the truck.
      final hit =
          eventsOf(
                FireAimed(
                  unitId: 'jeep-1',
                  aim: Direction.of(-1, 0, 0),
                  fireTime: f.battle.time,
                ),
              ).single
              as Attacked;
      expect(hit.hit, isTrue);
      expect(hit.impacts.single.targetId, equals('helicopter-1'));
      f.wait(const Duration(seconds: 1));

      final up =
          eventsOf(
                FireAimed(
                  unitId: 'jeep-1',
                  aim: Direction.of(0, 0, 1),
                  fireTime: f.battle.time,
                ),
              ).single
              as Attacked;
      expect(up.hit, isFalse);
      expect(up.impacts, isEmpty);

      expect(
        refusalOf(
          FireAimed(
            unitId: 'mortar-1',
            aim: Direction.of(1, 0, 0),
            fireTime: f.battle.time,
          ),
        ),
        equals('not_aimed'),
      );
    });

    test('COMBAT-14 a first-person shot hits an HQ and an obstacle', () {
      place('soldier-1', const CellRef(3, 1));
      final hq =
          eventsOf(
                FireAimed(
                  unitId: 'soldier-1',
                  aim: Direction.of(-3, -1, 0),
                  fireTime: f.battle.time,
                ),
              ).single
              as Attacked;
      expect(hq.impacts.single.targetId, equals(hqId('team-1')));
      expect(hq.impacts.single.friendly, isTrue);
      final own = f.unit(hqId('team-1'));
      expect(own.health.current, lessThan(own.health.max));

      // 22.4 m: in rifle range, past the 20 m a soldier sees of another.
      place('soldier-1', const CellRef(7, 2));
      place('soldier-2', const CellRef(9, 3));
      f.wait(const Duration(seconds: 2));
      final events = eventsOf(
        FireAimed(
          unitId: 'soldier-1',
          aim: Direction.of(1, 0, 0),
          fireTime: f.battle.time,
        ),
      );
      expect((events.first as Attacked).hit, isFalse);
      // MAP-10: the building that stopped the shot takes its hit.
      expect((events.last as ObjectDamaged).object, equals('building'));
    });

    group('on a map of 2 m cells', () {
      setUp(() => f = OrdersFixture(map: valleyOfCells(2)));

      group('decision 248 a first-person shot', () {
        /// The aim of a soldier on [from] who looks from its eyes, 5 cm under
        /// the top of its 1.8 m hit volume, at [heightM] above the ground of
        /// [to].
        Direction lookFromEyes(CellRef from, CellRef to, double heightM) {
          final eyes = centreOf(f.battle, from);
          final seen = centreOf(f.battle, to);
          return Direction.of(
            seen.x - eyes.x,
            seen.y - eyes.y,
            seen.z + heightM - (eyes.z + 1.75),
          );
        }

        Attacked fireFromEyes(CellRef to, double heightM) {
          f.wait(const Duration(seconds: 2));
          return eventsOf(
                FireAimed(
                  unitId: 'soldier-1',
                  aim: lookFromEyes(const CellRef(6, 0), to, heightM),
                  fireTime: f.battle.time,
                ),
              ).single
              as Attacked;
        }

        // Team 1's HQ stands on cell (0, 0): its walls stand 5 m around the
        // centre of that cell, soldier-2 6 m east of it.
        setUp(() {
          place('soldier-1', const CellRef(6, 0));
          place('soldier-2', const CellRef(3, 0));
        });

        test('hits the HQ only within its building as drawn: a shot at a '
            'unit outside its walls hits that unit', () {
          final hit = fireFromEyes(const CellRef(3, 0), 0.9);

          expect(hit.impacts.single.targetId, equals('soldier-2'));
        });

        test('leaves from the eyes: aimed from there at the shins of a '
            'close unit, it hits that unit', () {
          final hit = fireFromEyes(const CellRef(3, 0), 0.45);

          expect(hit.impacts.single.targetId, equals('soldier-2'));
        });
      });

      test('an object that blocks sight still stands 10 m tall: a shot '
          'rising over a building cell stops on it', () {
        place('soldier-1', const CellRef(7, 2));
        place('soldier-2', const CellRef(9, 2));
        f.wait(const Duration(seconds: 2));
        final events = eventsOf(
          FireAimed(
            unitId: 'soldier-1',
            aim: Direction.of(1, 0, 1.5),
            fireTime: f.battle.time,
          ),
        );

        expect((events.last as ObjectDamaged).object, equals('building'));
      });

      test('a unit still reaches 15 m around, not one cell', () {
        hurt('soldier-1', 50);
        place('soldier-1', const CellRef(8, 3));
        expect(
          eventsOf(const Heal(unitId: 'medic-1', targetId: 'soldier-1')),
          hasLength(1),
        );
        place('soldier-1', const CellRef(9, 3));
        expect(
          refusalOf(const Heal(unitId: 'medic-1', targetId: 'soldier-1')),
          equals('too_far'),
        );
      });
    });

    group('COMBAT-38 the final blow of a commander', () {
      /// The result of commander-1's final blow on soldier-2, a beaten
      /// soldier at 1 HP, in a battle of [seed], when its section has
      /// [room] for one more unit (UNIT-39), with [definitions], else the
      /// plan's. The commander aims from his eyes, the top of his hit volume
      /// (decisions 248 and 259), at the middle of the soldier's.
      ImpactResult finalBlow(
        int seed, {
        required bool room,
        GameData? definitions,
      }) {
        f = OrdersFixture(seed: seed, definitions: definitions)
          ..changeUnit(
            'soldier-2',
            (unit) => unit.copyWith(
              health: Health(current: 1, max: unit.health.max),
              morale: 0,
              pool: ApPool(
                max: 30,
                recoveryDelayS: 3600,
                value: 0,
                updatedAt: Duration.zero,
              ),
            ),
          );
        place('commander-1', const CellRef(7, 2));
        if (room) {
          // Level 60: room beside the section's 13 units.
          f.battle.change(
            (state) => state.withSection(
              const SectionState(
                id: 's-1',
                accountId: 'a-1',
                team: 'team-1',
                money: 0,
                xp: 1000000000,
              ),
            ),
          );
        }
        final from = centreOf(f.battle, const CellRef(7, 2));
        final to = centreOf(f.battle, const CellRef(6, 2));
        final units = planData.units.unitTypes;
        final rise =
            to.z +
            units['soldier']!.hitBox.height / 2 -
            from.z -
            units['commander']!.hitBox.height;
        final aim = Direction.of(to.x - from.x, to.y - from.y, rise);
        for (var shot = 0; shot < 10; shot++) {
          final attack =
              eventsOf(
                    FireAimed(
                      unitId: 'commander-1',
                      aim: aim,
                      fireTime: f.battle.time,
                    ),
                  ).first
                  as Attacked;
          if (attack.hit) return attack.impacts.single.result;
          f.wait(const Duration(seconds: 2));
        }
        throw StateError('no hit in 10 shots');
      }

      test('may kill its target', () {
        expect(finalBlow(5, room: true), ImpactResult.killed);
        expect(f.battle.state.units, isNot(contains('soldier-2')));
      });

      test('may take it prisoner', () {
        expect(finalBlow(11, room: true), ImpactResult.prisoner);
        expect(f.unit('soldier-2').location, isA<Prisoner>());
      });

      test('may turn it into a unit of its section', () {
        expect(finalBlow(1, room: true), ImpactResult.defected);
        expect(f.unit('soldier-2').sectionId, equals('s-1'));
      });

      test('UNIT-39 takes it prisoner instead when the section is full', () {
        expect(finalBlow(1, room: false), ImpactResult.prisoner);
      });

      test('UNIT-47 takes it prisoner instead when its buy level is above the '
          "section's level", () {
        // Level 60, the highest, with room: a soldier bought at level 61 is
        // above.
        expect(
          finalBlow(
            1,
            room: true,
            definitions: planDataWithBuyLevels({'soldier': 61}),
          ),
          ImpactResult.prisoner,
        );
        expect(f.unit('soldier-2').sectionId, equals('s-2'));
      });

      test('UNIT-05 ECO-18 decision 223 a prisoner or a defection earns the '
          'kill XP but not its money', () {
        final fresh = OrdersFixture();
        final attackerXp = fresh.unit('commander-1').xp.earned;
        final targetXp = fresh.unit('soldier-2').xp.earned;
        final rules = XpRules(planData.units.progression);
        double earn(XpEvent event) =>
            rules.earn(event, history: XpHistory(), at: Duration.zero).xp;
        final hitAndKill = rules
            .split(
              earn(
                    HitXp(
                      targetId: 'soldier-2',
                      attackerXp: attackerXp,
                      targetXp: targetXp,
                    ),
                  ) +
                  earn(
                    KillXp(
                      targetId: 'soldier-2',
                      attackerXp: attackerXp,
                      targetXp: targetXp,
                    ),
                  ),
            )
            .unit;

        for (final (seed, result) in [
          (11, ImpactResult.prisoner),
          (1, ImpactResult.defected),
        ]) {
          expect(finalBlow(seed, room: true), result);
          expect(
            f.unit('commander-1').xp.earned,
            closeTo(attackerXp + hitAndKill, 1e-9),
          );
          expect(
            f.battle.state.sections['s-1']!.money,
            equals(planData.economy.earnings.hit),
          );
        }
      });
    });

    test('COMBAT-11 a unit fires at an HQ and at a moving unit', () {
      // 20 m from the HQ's middle: in rifle range and in sight.
      final hqCell = f.unit(hqId('team-2')).cell!;
      place('commander-1', CellRef(hqCell.x - 2, hqCell.y));
      final hq = eventsOf(Fire(unitId: 'commander-1', targetId: hqId('team-2')))
          .single;
      expect(hq, isA<Attacked>());
      expect(
        refusalOf(Fire(unitId: 'commander-1', targetId: hqId('team-9'))),
        equals('unknown_target'),
      );

      f
        ..send(
          Move(
            unitId: 'soldier-2',
            to: centreOf(f.battle, const CellRef(6, 0)),
          ),
          section: 's-2',
          account: 'a-2',
        )
        ..wait(const Duration(seconds: 2));
      expect(f.unit('soldier-2').movingUntil, greaterThan(f.battle.time));
      place('commander-1', const CellRef(6, 1));
      expect(
        eventsOf(const Fire(unitId: 'commander-1', targetId: 'soldier-2')),
        hasLength(1),
      );
    });

    test('an unarmed unit fires at nothing', () {
      expect(
        refusalOf(
          FireAtPosition(
            unitId: 'radio-1',
            target: centreOf(f.battle, const CellRef(6, 2)),
          ),
        ),
        equals('no_weapon'),
      );
      expect(
        refusalOf(
          FireAimed(
            unitId: 'radio-1',
            aim: Direction.of(1, 0, 0),
            fireTime: f.battle.time,
          ),
        ),
        equals('no_weapon'),
      );
    });

    test('UNIT-28 a commander killed goes to storage, whole', () {
      hurt('commander-2', 1);
      f.changeUnit(
        'engineer-1',
        (unit) =>
            unit.copyWith(weapon: WeaponState.ready(weaponType('explosive'))),
      );
      place('commander-2', const CellRef(2, 3));

      eventsOf(
        FireAtPosition(
          unitId: 'engineer-1',
          target: centreOf(f.battle, const CellRef(2, 3)),
        ),
      );

      final commander = f.unit('commander-2');
      expect(commander.location, isA<Stored>());
      expect(commander.cell, isNull);
      expect(commander.health.current, equals(commander.health.max));
    });

    test('COMBAT-54 units in a transport take a share of its hits', () {
      place('medic-1', const CellRef(2, 2));
      f.send(const Embark(unitId: 'medic-1', transportId: 'truck-1'));
      place('soldier-1', const CellRef(0, 7));
      f.changeUnit(
        'jeep-1',
        (unit) => unit.copyWith(
          cell: const CellRef(1, 2),
          owner: const SectionOwner('s-2'),
        ),
      );

      Attacked? hit;
      for (var shot = 0; shot < 10 && hit == null; shot++) {
        final attack =
            f
                    .send(
                      FireAimed(
                        unitId: 'jeep-1',
                        aim: Direction.of(1, 0, 0),
                        fireTime: f.battle.time,
                      ),
                      section: 's-2',
                      account: 'a-2',
                    )
                    .events
                    .first
                as Attacked;
        if (attack.hit) hit = attack;
        f.wait(const Duration(seconds: 1));
      }

      expect(
        hit!.impacts.map((impact) => impact.targetId),
        equals(['truck-1', 'medic-1']),
      );
    });
  });

  group('weapons', () {
    test(
      'COMBAT-33 a reload gives a full magazine after its time, with no AP',
      () {
        f.changeUnit(
          'jeep-1',
          (unit) => unit.copyWith(
            weapon: WeaponState(
              weapon: weaponType('machine_gun'),
              rounds: 3,
              loaded: true,
              busyUntil: Duration.zero,
              nextShotAt: Duration.zero,
            ),
          ),
        );

        expect(
          eventsOf(const Reload(unitId: 'jeep-1')),
          equals([
            const TimeOnlyStarted(
              unitId: 'jeep-1',
              action: TimeOnly.reload,
              endsAt: Duration(seconds: 8),
            ),
          ]),
        );
        expect(f.unit('jeep-1').weapon.rounds, equals(100));
        expect(f.unit('jeep-1').pool.apAt(f.battle.time), equals(30));
      },
    );

    test('COMBAT-05 an unload takes its time', () {
      expect(
        eventsOf(const UnloadWeapon(unitId: 'mortar-1')),
        equals([
          const TimeOnlyStarted(
            unitId: 'mortar-1',
            action: TimeOnly.unloadWeapon,
            endsAt: Duration(seconds: 10),
          ),
        ]),
      );
      expect(f.unit('mortar-1').weapon.loaded, isFalse);
    });

    test(
      'COMBAT-28 a swap takes a stored weapon next to the storage place',
      () {
        f.battle.change(
          (state) => state.withSection(
            state.sections['s-1']!.withWeapons(
              const StoredWeapons(['machine_gun']),
            ),
          ),
        );
        expect(
          refusalOf(
            const SwapWeapon(unitId: 'soldier-1', weapon: 'machine_gun'),
          ),
          equals('not_at_storage'),
        );

        place('soldier-1', const CellRef(0, 1));
        expect(
          eventsOf(
            const SwapWeapon(unitId: 'soldier-1', weapon: 'machine_gun'),
          ),
          equals([
            const WeaponSwapped(
              unitId: 'soldier-1',
              weapon: 'machine_gun',
              readyAt: Duration(seconds: 5),
            ),
          ]),
        );
        expect(f.unit('soldier-1').weapon.weapon!.id, equals('machine_gun'));
        expect(f.unit('soldier-1').weapon.loaded, isFalse);
        expect(
          f.battle.state.sections['s-1']!.storedWeapons.weapons,
          equals(['rifle']),
        );
      },
    );

    test('COMBAT-30 a unit picks up a dropped weapon on the spot, for AP', () {
      f.battle.change(
        (state) => state.withDropped(
          DroppedWeaponState(
            id: 'w-x',
            dropped: DroppedWeapon(
              weapon: weaponType('machine_gun'),
              goneAt: const Duration(hours: 1),
            ),
            cell: const CellRef(1, 2),
          ),
        ),
      );
      expect(
        refusalOf(const PickUpWeapon(unitId: 'medic-1', droppedId: 'w-x')),
        equals('not_on_the_spot'),
      );

      final events = eventsOf(
        const PickUpWeapon(unitId: 'soldier-1', droppedId: 'w-x'),
      );
      expect(
        events.first,
        equals(const WeaponPickedUp(unitId: 'soldier-1', droppedId: 'w-x')),
      );
      expect((events.last as WeaponDropped).weapon, equals('rifle'));
      expect(f.unit('soldier-1').weapon.weapon!.id, equals('machine_gun'));
      expect(f.battle.state.dropped.keys, isNot(contains('w-x')));

      f.wait(const Duration(hours: 2));
      final own = f.battle.state.dropped.keys.single;
      expect(
        refusalOf(PickUpWeapon(unitId: 'soldier-1', droppedId: own)),
        equals('unknown_dropped'),
      );
    });
  });

  group('flight and transports', () {
    test('COMBAT-05 a take-off and a landing take their time', () {
      expect(
        eventsOf(const TakeOff(unitId: 'helicopter-1')).single,
        equals(
          const TimeOnlyStarted(
            unitId: 'helicopter-1',
            action: TimeOnly.takeOff,
            endsAt: Duration(seconds: 8),
          ),
        ),
      );
      final helicopter = f.unit('helicopter-1');
      expect(helicopter.flying, isFalse);
      // Decision 236: a move in place, from where it stands.
      expect(helicopter.movingFrom, equals(helicopter.cell));
      expect(helicopter.movingSince, equals(f.battle.time));
      f.wait(const Duration(seconds: 8));
      expect(f.unit('helicopter-1').flying, isTrue);
      expect(
        refusalOf(const TakeOff(unitId: 'helicopter-1')),
        'already_flying',
      );

      eventsOf(const Land(unitId: 'helicopter-1'));
      f.wait(const Duration(seconds: 8));
      expect(f.unit('helicopter-1').flying, isFalse);
      expect(refusalOf(const Land(unitId: 'helicopter-1')), 'not_flying');
      expect(refusalOf(const TakeOff(unitId: 'jeep-1')), 'cannot_fly');
    });

    test(
      'a flight that ends after its unit left the field changes nothing',
      () {
        eventsOf(const TakeOff(unitId: 'helicopter-1'));
        f.battle.change((state) => state.withoutUnit('helicopter-1'));

        f.wait(const Duration(seconds: 8));
        expect(f.battle.state.units, isNot(contains('helicopter-1')));
      },
    );

    test('UNIT-37 a transport carries friendly units by weight', () {
      for (final id in [
        'commander-1',
        'soldier-1',
        'medic-1',
        'engineer-1',
        'scout-1',
        'soldier-4',
        'soldier-5',
      ]) {
        f.changeUnit(
          id,
          (unit) => unit.copyWith(
            location: const Deployed(),
            cell: const CellRef(2, 2),
          ),
        );
      }
      for (final id in [
        'commander-1',
        'soldier-1',
        'medic-1',
        'engineer-1',
        'scout-1',
      ]) {
        expect(
          eventsOf(Embark(unitId: id, transportId: 'truck-1')),
          equals([Embarked(unitId: id, transportId: 'truck-1')]),
        );
      }
      expect(
        refusalOf(const Embark(unitId: 'soldier-5', transportId: 'truck-1')),
        equals('transport_full'),
      );
      // The mortar (weight 2) is no heavier than the truck takes a unit:
      // only the six already aboard stop it.
      place('mortar-1', const CellRef(2, 2));
      expect(
        refusalOf(const Embark(unitId: 'mortar-1', transportId: 'truck-1')),
        equals('transport_full'),
      );
      place('jeep-1', const CellRef(2, 2));
      expect(
        refusalOf(const Embark(unitId: 'jeep-1', transportId: 'truck-1')),
        equals('too_heavy'),
      );
      place('radio-1', const CellRef(2, 2));
      expect(
        refusalOf(const Embark(unitId: 'radio-1', transportId: 'truck-1')),
        equals('not_transportable'),
      );
      place('jeep-1', const CellRef(2, 2));
      expect(
        refusalOf(const Embark(unitId: 'soldier-5', transportId: 'jeep-1')),
        equals('not_a_transport'),
      );
      expect(
        refusalOf(const Embark(unitId: 'soldier-5', transportId: 'soldier-2')),
        equals('target_not_friendly'),
      );
      expect(
        refusalOf(const Embark(unitId: 'soldier-5', transportId: 'ghost')),
        equals('unknown_target'),
      );
      place('soldier-5', const CellRef(4, 4));
      expect(
        refusalOf(const Embark(unitId: 'soldier-5', transportId: 'truck-1')),
        equals('too_far'),
      );

      eventsOf(
        Move(unitId: 'truck-1', to: centreOf(f.battle, const CellRef(3, 1))),
      );
      expect(f.unit('medic-1').cell, equals(const CellRef(3, 1)));
      expect(
        eventsOf(const Disembark(unitId: 'medic-1')),
        equals([
          Disembarked(
            unitId: 'medic-1',
            at: centreOf(f.battle, const CellRef(3, 1)),
          ),
        ]),
      );
      expect(refusalOf(const Disembark(unitId: 'medic-1')), 'not_carried');
    });

    test('no unit gets in or out of a flying transport', () {
      place('medic-1', const CellRef(2, 2));
      f
        ..send(const Embark(unitId: 'medic-1', transportId: 'truck-1'))
        ..changeUnit('truck-1', (unit) => unit.copyWith(flying: true));
      place('soldier-1', const CellRef(2, 2));

      expect(
        refusalOf(const Embark(unitId: 'soldier-1', transportId: 'truck-1')),
        equals('transport_flying'),
      );
      expect(
        refusalOf(const Disembark(unitId: 'medic-1')),
        equals('transport_flying'),
      );
    });
  });

  group('role actions', () {
    test('COMBAT-07 a build is paid up front and done after its time', () {
      expect(
        eventsOf(
          const Build(
            unitId: 'engineer-1',
            structure: 'wall',
            cells: [Cell(3, 4)],
          ),
        ),
        equals([
          const BuildStarted(
            unitId: 'engineer-1',
            siteId: 'wall@(3, 4)',
            structure: 'wall',
            cells: [Cell(3, 4)],
            endsAt: Duration(minutes: 5),
          ),
        ]),
      );
      expect(f.unit('engineer-1').pool.apAt(f.battle.time), equals(20));

      f.wait(const Duration(minutes: 5));
      expect(
        hostEvents(),
        equals([
          const StructureBuilt(
            siteId: 'wall@(3, 4)',
            structure: 'wall',
            cells: [Cell(3, 4)],
          ),
        ]),
      );
      expect(f.battle.state.delta.built, contains('wall@(3, 4)'));
      expect(f.unit('engineer-1').work, isNull);
    });

    test('a build is refused off its role, off the map or out of reach', () {
      expect(
        refusalOf(
          const Build(
            unitId: 'soldier-1',
            structure: 'wall',
            cells: [Cell(1, 1)],
          ),
        ),
        equals('not_in_actions'),
      );
      expect(
        refusalOf(
          const Build(
            unitId: 'engineer-1',
            structure: 'building',
            cells: [Cell(3, 4)],
          ),
        ),
        equals('not_buildable'),
      );
      expect(
        refusalOf(
          const Build(
            unitId: 'engineer-1',
            structure: 'wall',
            cells: [Cell(9, 7)],
          ),
        ),
        equals('too_far'),
      );
      expect(
        refusalOf(
          const Build(unitId: 'engineer-1', structure: 'wall', cells: []),
        ),
        equals('off_map'),
      );
    });

    test('a ladder to a floating island names its island cell', () {
      place('engineer-1', const CellRef(7, 4));
      eventsOf(
        const Build(
          unitId: 'engineer-1',
          structure: 'ladder',
          cells: [
            Cell(7, 4),
            Cell(8, 5, island: 'sky'),
          ],
        ),
      );
      f.wait(const Duration(minutes: 2));

      expect(
        (hostEvents().single as StructureBuilt).cells.last,
        equals(const Cell(8, 5, island: 'sky')),
      );
    });

    test('COMBAT-07 a repair restores HP after its time', () {
      hurt('jeep-1', 100);
      place('jeep-1', const CellRef(2, 2));

      expect(
        eventsOf(const Repair(unitId: 'engineer-1', targetId: 'jeep-1')).single,
        isA<RepairStarted>(),
      );
      final endsAt = f.unit('engineer-1').work!.action.endsAt!;
      f.wait(endsAt - f.battle.time);

      final repaired = hostEvents().single as Repaired;
      expect(repaired.targetId, equals('jeep-1'));
      expect(repaired.hp, greaterThan(100));
      expect(f.unit('jeep-1').health.current, equals(repaired.hp));
    });

    test('a repair whose target left ends without it', () {
      place('jeep-1', const CellRef(2, 2));
      eventsOf(const Repair(unitId: 'engineer-1', targetId: 'jeep-1'));
      final endsAt = f.unit('engineer-1').work!.action.endsAt!;
      f.battle.change((state) => state.withoutUnit('jeep-1'));

      f.wait(endsAt - f.battle.time);
      expect(hostEvents(), isEmpty);
      expect(f.unit('engineer-1').work, isNull);
    });

    test('HQ-17 the HQ is not repaired and has no weapon', () {
      place('engineer-1', const CellRef(1, 0));
      expect(
        refusalOf(const Repair(unitId: 'engineer-1', targetId: 'hq-team-1')),
        equals('target_not_healable'),
      );
      expect(
        refusalOf(Fire(unitId: hqId('team-1'), targetId: 'soldier-2')),
        equals('no_weapon'),
      );
    });

    test('a repair is refused for an unknown HQ, an enemy, an unknown or far '
        'target', () {
      place('engineer-1', const CellRef(1, 0));
      expect(
        refusalOf(const Repair(unitId: 'engineer-1', targetId: 'hq-team-9')),
        equals('unknown_target'),
      );
      place('soldier-2', const CellRef(1, 1));
      expect(
        refusalOf(const Repair(unitId: 'engineer-1', targetId: 'soldier-2')),
        equals('target_not_friendly'),
      );
      expect(
        refusalOf(const Repair(unitId: 'engineer-1', targetId: 'jeep-1')),
        equals('too_far'),
      );
    });

    test('UNIT-35 a heal is instant and refused off its role or reach', () {
      hurt('soldier-1', 50);
      expect(
        eventsOf(const Heal(unitId: 'medic-1', targetId: 'soldier-1')),
        equals([
          const UnitHealed(unitId: 'medic-1', targetId: 'soldier-1', hp: 70),
        ]),
      );
      expect(
        refusalOf(const Heal(unitId: 'soldier-1', targetId: 'medic-1')),
        equals('not_in_actions'),
      );
      expect(
        refusalOf(const Heal(unitId: 'medic-1', targetId: 'jeep-1')),
        equals('too_far'),
      );
      expect(
        refusalOf(const Heal(unitId: 'medic-1', targetId: 'ghost')),
        equals('unknown_target'),
      );
      place('medic-1', const CellRef(1, 0));
      expect(
        refusalOf(const Heal(unitId: 'medic-1', targetId: 'hq-team-1')),
        equals('target_not_healable'),
      );
    });

    test(
      'UNIT-34 a scout observes for its time and does not move meanwhile',
      () {
        expect(
          eventsOf(const Observe(unitId: 'scout-1')),
          equals([
            const ObservationStarted(
              unitId: 'scout-1',
              endsAt: Duration(minutes: 30),
            ),
          ]),
        );
        // UNIT-06 decision 269: an observation is a special action.
        final xp = XpRules(planData.units.progression).split(
          planData.units.progression.xpSources.action(UnitAction.observe),
        );
        expect(f.unit('scout-1').xp.earned, closeTo(xp.unit, 1e-9));
        final to = centreOf(f.battle, const CellRef(3, 2));
        expect(refusalOf(Move(unitId: 'scout-1', to: to)), equals('observing'));
        expect(refusalOf(const Observe(unitId: 'soldier-1')), 'not_in_actions');

        f.wait(const Duration(minutes: 30));
        expect(refusalOf(Move(unitId: 'scout-1', to: to)), isNull);
      },
    );

    test('UNIT-34 COMBAT-06 a scout without AP is refused, and observes once '
        'they come back', () {
      f.drain('scout-1');

      expect(refusalOf(const Observe(unitId: 'scout-1')), 'not_enough_ap');
      f.wait(const Duration(days: 2));
      expect(
        eventsOf(const Observe(unitId: 'scout-1')).single,
        isA<ObservationStarted>(),
      );
    });
  });

  group('relics', () {
    test('RELIC-27 a relic is no target, and a charge leaves it whole', () {
      expect(
        refusalOf(const Fire(unitId: 'commander-1', targetId: 'relic-1')),
        equals('unknown_target'),
      );
      f.changeUnit(
        'engineer-1',
        (unit) => unit.copyWith(
          cell: const CellRef(0, 3),
          weapon: WeaponState.ready(weaponType('explosive')),
        ),
      );
      final before = f.battle.state.relics['relic-1']!;

      eventsOf(
        FireAtPosition(
          unitId: 'engineer-1',
          target: centreOf(f.battle, const CellRef(0, 3)),
        ),
      );
      final after = f.battle.state.relics['relic-1']!;
      expect((after.cell, after.owner), equals((before.cell, before.owner)));
    });

    test('RELIC-05 a capture contribution fills the team pot', () {
      for (var i = 1; i <= 10; i++) {
        final added =
            eventsOf(const Capture(unitId: 'commander-1', relicId: 'relic-1'))
                    .first
                as AddedToCapture;
        expect(added.potAp, equals(5.0 * i));
        f.wait(const Duration(hours: 3));
      }
      // Captured by the contribution that filled it (decision 251).
      final relic = f.battle.state.relics['relic-1']!;
      expect((relic.owner, relic.capturePot), equals(('team-1', null)));
    });

    test('RELIC-06 a capture is refused with an enemy in the radius, outside '
        'it, for an owned or unknown relic', () {
      place('soldier-2', const CellRef(0, 4));
      expect(
        refusalOf(const Capture(unitId: 'commander-1', relicId: 'relic-1')),
        equals('enemy_in_radius'),
      );
      expect(
        refusalOf(const Capture(unitId: 'jeep-1', relicId: 'relic-3')),
        equals('outside_radius'),
      );
      expect(
        refusalOf(const Capture(unitId: 'commander-1', relicId: 'relic-9')),
        equals('unknown_relic'),
      );
      f.battle.change(
        (state) => state.withRelic(
          const RelicState(id: 'relic-1', cell: CellRef(0, 3), owner: 'team-1'),
        ),
      );
      expect(
        refusalOf(const Capture(unitId: 'commander-1', relicId: 'relic-1')),
        equals('already_owned'),
      );
    });

    test("RELIC-08 another team's contribution starts its own pot", () {
      eventsOf(const Capture(unitId: 'commander-1', relicId: 'relic-1'));
      for (final id in [
        'commander-1',
        'soldier-1',
        'medic-1',
        'engineer-1',
        'scout-1',
        'truck-1',
      ]) {
        place(id, const CellRef(7, 7));
      }
      // The HQ is a unit of team 1 inside the radius too (decision 265).
      place(hqId('team-1'), const CellRef(7, 6));
      place('soldier-2', const CellRef(0, 4));
      f.send(
        const Capture(unitId: 'soldier-2', relicId: 'relic-1'),
        section: 's-2',
        account: 'a-2',
      );
      expect(
        f.battle.state.relics['relic-1']!.capturePot!.contributions,
        equals({'soldier-2': 5}),
      );
      expect(
        f.battle.state.relics['relic-1']!.capturePot!.team,
        equals('team-2'),
      );
    });

    test(
      'decision 219 the first push while the pot is empty sets the path',
      () {
        f.battle.change(
          (state) => state.withRelic(
            const RelicState(
              id: 'relic-1',
              cell: CellRef(0, 3),
              owner: 'team-1',
            ),
          ),
        );

        final added =
            eventsOf(
                  const Push(
                    unitId: 'commander-1',
                    relicId: 'relic-1',
                    path: [Cell(0, 3), Cell(0, 4)],
                  ),
                ).single
                as AddedToPush;
        expect(added.potAp, equals(5));
        eventsOf(
          const Push(
            unitId: 'soldier-1',
            relicId: 'relic-1',
            path: [Cell(0, 3), Cell(1, 3)],
          ),
        );

        final relic = f.battle.state.relics['relic-1']!;
        expect(relic.pushPot!.ap, equals(10));
        expect(relic.pushPath, equals(const [CellRef(0, 3), CellRef(0, 4)]));
        // UNIT-06 decision 269: each push is a special action.
        final xp = XpRules(
          planData.units.progression,
        ).split(planData.units.progression.xpSources.action(UnitAction.push));
        expect(f.unit('soldier-1').xp.earned, closeTo(xp.unit, 1e-9));
      },
    );

    test('a push is refused for a relic of another team, far away, unknown, '
        'or with a path off the map', () {
      expect(
        refusalOf(const Push(unitId: 'commander-1', relicId: 'relic-1')),
        equals('not_owner'),
      );
      expect(
        refusalOf(const Push(unitId: 'jeep-1', relicId: 'relic-3')),
        equals('outside_radius'),
      );
      expect(
        refusalOf(const Push(unitId: 'jeep-1', relicId: 'relic-9')),
        equals('unknown_relic'),
      );
      expect(
        refusalOf(
          const Push(
            unitId: 'commander-1',
            relicId: 'relic-1',
            path: [Cell(-1, 3)],
          ),
        ),
        equals('off_map'),
      );
    });
  });

  group('a replay', () {
    test('of a battle with each M4 order reaches the live state', () {
      void prepare(Battle battle) => battle.change(
        (state) => state
            .withUnit(
              state.units['soldier-1']!.copyWith(
                health: const Health(current: 40, max: 100),
              ),
            )
            .withUnit(
              state.units['jeep-1']!.copyWith(
                cell: const CellRef(2, 2),
                health: Health(
                  current: 90,
                  max: state.units['jeep-1']!.health.max,
                ),
              ),
            )
            .withRelic(
              const RelicState(
                id: 'relic-2',
                cell: CellRef(3, 0),
                owner: 'team-1',
              ),
            )
            .withSection(
              state.sections['s-1']!.withWeapons(
                const StoredWeapons(['machine_gun']),
              ),
            ),
      );
      prepare(f.battle);
      final to = centreOf(f.battle, const CellRef(1, 1));
      f
        ..send(Move(unitId: 'soldier-1', to: to))
        ..send(const Fire(unitId: 'commander-1', targetId: 'soldier-2'))
        ..send(
          FireAtPosition(
            unitId: 'mortar-1',
            target: centreOf(f.battle, const CellRef(6, 2)),
          ),
        )
        ..send(
          FireAimed(
            unitId: 'jeep-1',
            aim: Direction.of(1, 0, 0),
            fireTime: f.battle.time,
          ),
        )
        ..send(const Reload(unitId: 'jeep-1'))
        ..send(const UnloadWeapon(unitId: 'mortar-1'))
        ..send(const TakeOff(unitId: 'helicopter-1'))
        ..send(const Embark(unitId: 'medic-1', transportId: 'truck-1'))
        ..send(
          const Build(
            unitId: 'engineer-1',
            structure: 'wall',
            cells: [Cell(3, 4)],
          ),
        )
        ..send(const Observe(unitId: 'scout-1'))
        ..send(const Capture(unitId: 'commander-1', relicId: 'relic-1'))
        ..send(const Push(unitId: 'radio-1', relicId: 'relic-2'))
        ..send(
          const Push(
            unitId: 'scout-1',
            relicId: 'relic-2',
            path: [Cell(3, 0), Cell(4, 0)],
          ),
        )
        ..send(
          Move(
            unitId: hqId('team-1'),
            to: centreOf(f.battle, const CellRef(1, 0)),
          ),
        )
        ..wait(const Duration(seconds: 30))
        ..send(const Disembark(unitId: 'medic-1'))
        ..send(const Heal(unitId: 'medic-1', targetId: 'soldier-1'))
        ..send(const Land(unitId: 'helicopter-1'))
        ..send(
          Move(
            unitId: 'engineer-1',
            to: centreOf(f.battle, const CellRef(2, 2)),
          ),
        )
        ..send(const Repair(unitId: 'engineer-1', targetId: 'jeep-1'))
        ..wait(const Duration(minutes: 1))
        ..send(const Resume(unitId: 'scout-1', workId: 'wall@(3, 4)'))
        ..send(const PickUpWeapon(unitId: 'soldier-1', droppedId: 'nothing'))
        ..send(
          Move(
            unitId: 'soldier-1',
            to: centreOf(f.battle, const CellRef(0, 1)),
          ),
        )
        ..wait(const Duration(minutes: 1))
        ..send(const SwapWeapon(unitId: 'soldier-1', weapon: 'machine_gun'))
        ..send(const Fire(unitId: 'commander-1', targetId: 'soldier-2'))
        ..wait(const Duration(hours: 3));

      expect(f.entries.where((entry) => entry.command == null), isNotEmpty);
      expectReplay(f, prepare: prepare);
    });
  });
}
