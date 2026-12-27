import 'dart:convert';

import 'package:battle_host/battle_host.dart';
import 'package:battle_pathfinding/battle_pathfinding.dart' show CellRef;
import 'package:battle_protocol/battle_protocol.dart';
import 'package:battle_rules/battle_rules.dart';
import 'package:battle_stats/battle_stats.dart' show Learned;
import 'package:test/test.dart';

import '../../helpers/plain.dart';
import '../../helpers/scripted_battle.dart';
import '../../helpers/view_holder.dart';

/// Every string a message holds, from its JSON encoding.
Set<String> _strings(Object? json) => switch (json) {
  final String text => {text},
  final List<Object?> list => {for (final item in list) ..._strings(item)},
  final Map<String, Object?> map => {
    for (final value in map.values) ..._strings(value),
  },
  _ => const {},
};

/// Checks, at every message, that it names no unit outside what the
/// section sees before and after it, its own units, and what every
/// section knows (MAP-29, MAP-49), and shows no relic it does not see
/// (RELIC-30).
final class _Checker implements SectionSubscriber {
  new(this.battle, this.sectionId);

  final Battle battle;
  final String sectionId;
  final everyUnit = <String>{};
  final problems = <String>[];
  int updates = 0;
  int unseenHits = 0;
  Set<String> _units = {};

  @override
  void send(HostMessage message) {
    final state = battle.state;
    final sight = battle.orders.fog.of(sectionId);
    everyUnit.addAll(state.units.keys);
    final allowed = {
      ..._units,
      ...sight.units,
      for (final unit in state.units.values)
        if (state.holds(sectionId, unit)) unit.id,
    };
    final named = _strings(
      jsonDecode(const JsonProtocolCodec().encodeHostMessage(message)),
    );
    for (final id in named.intersection(everyUnit).difference(allowed)) {
      problems.add('$sectionId at ${battle.time}: $id in $message');
    }
    if (message is TickUpdate) {
      updates++;
      unseenHits += message.unseenHits.length;
    }
    final relics = switch (message) {
      SectionView(:final relics) || TickUpdate(:final relics) => relics,
      _ => const <RelicView>[],
    };
    for (final relic in relics) {
      if (!sight.relics.contains(relic.relicId)) {
        problems.add('$sectionId at ${battle.time}: ${relic.relicId} unseen');
      }
    }
    _units = {...sight.units};
  }
}

void main() {
  group(UpdateStream, () {
    for (final weather in ['clear', 'fog']) {
      group('on the scripted battle in $weather weather', () {
        late ScriptedHost s;

        setUp(() async {
          s = ScriptedHost.alone();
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
        });

        test('MAP-08 a subscriber that joins halfway, or again, holds the '
            'same view at the end as one present from the start', () {
          final early = {
            for (final id in ['s-1', 's-2']) id: ViewHolder(),
          };
          final late = {
            for (final id in ['s-1', 's-2']) id: ViewHolder(),
          };
          final again = {
            for (final id in ['s-1', 's-2']) id: ViewHolder(),
          };
          for (final MapEntry(:key, :value) in early.entries) {
            s.host.subscribe('b-1', key, value);
          }
          for (final MapEntry(:key, :value) in again.entries) {
            s.host.subscribe('b-1', key, value);
          }
          for (final (index, step) in script.indexed) {
            if (index == 10) {
              for (final holder in again.values) {
                s.host.unsubscribe('b-1', holder);
              }
            }
            if (index == script.length ~/ 2) {
              for (final MapEntry(:key, :value) in late.entries) {
                s.host.subscribe('b-1', key, value);
              }
            }
            if (index == 30) {
              for (final MapEntry(:key, :value) in again.entries) {
                s.host.subscribe('b-1', key, value);
              }
            }
            step(s);
          }

          for (final id in ['s-1', 's-2']) {
            expect(early[id]!.received.length, greaterThan(10));
            expect(late[id]!.held, equals(early[id]!.held), reason: id);
            expect(again[id]!.held, equals(early[id]!.held), reason: id);
          }
        });

        test('MAP-29 MAP-49 COMBAT-57 decisions 21 and 232 no update names a '
            'unit outside the section visible set at that time, but its '
            'own units', () {
          final checkers = [
            for (final id in ['s-1', 's-2']) _Checker(s.battle, id),
          ];
          for (final checker in checkers) {
            s.host.subscribe('b-1', checker.sectionId, checker);
          }
          for (final step in script) {
            step(s);
          }

          for (final checker in checkers) {
            expect(checker.problems, isEmpty);
            expect(checker.updates, greaterThan(5));
          }
        });
      });
    }

    group('what the client lights the ground with (M7 Issue 9)', () {
      late FogFixture f;
      late UpdateStream stream;
      late ViewHolder holder;

      UnitPrivate privateOf(String id) => holder.units[id]!.private!;

      setUp(() {
        f = FogFixture()
          ..place('scout-1', const CellRef(10, 10))
          ..place('soldier-2', const CellRef(14, 10));
        stream = UpdateStream(f.battle);
        holder = ViewHolder();
        stream.subscribe('s-1', holder);
      });

      test('MAP-27 an own unit comes with how far it sees, the '
          'vision range of its type, and a unit seen with nothing of it '
          '(decision 237)', () {
        final range = f.battle.definitions.units.unitTypes['scout']!;

        expect(privateOf('scout-1').sightRangeM, range.stats.visionRange);
        expect(holder.units['soldier-2']!.private, isNull);
      });

      test('MAP-27 UNIT-34 the observe bonus is in the range while the scout '
          'observes, and out of it afterwards', () {
        final role = f.battle.definitions.units.unitTypes['scout']!;
        final base = role.stats.visionRange;
        final observe = role.role.observe!;

        f.send(const Observe(unitId: 'scout-1'));
        stream.flush();
        expect(privateOf('scout-1').sightRangeM, base + observe.visionBonusM);

        f.wait(Duration(seconds: observe.durationS.ceil() + 1));
        stream.flush();
        expect(privateOf('scout-1').sightRangeM, base);
      });

      test('MAP-31 the weather comes with the whole view, and a change '
          'reaches the section once', () {
        expect(holder.weather, f.battle.state.weather);

        f.weather('fog');
        stream
          ..flush()
          ..flush();

        expect(holder.weather, 'fog');
        expect(
          holder.received.whereType<TickUpdate>().where(
            (update) => update.weather != null,
          ),
          hasLength(1),
        );
      });
    });

    group('what a player could not see before (next-devs item 4)', () {
      late FogFixture f;

      setUp(() => f = FogFixture());

      test(
        'Q-CBT-41 a shot waiting for its weapon stays in waiting and runs',
        () {
          final holder = ViewHolder();
          f
            ..place('soldier-1', const CellRef(10, 10))
            ..place('soldier-2', const CellRef(12, 10))
            ..host.subscribe('f-1', 's-1', holder);
          const fire = Fire(unitId: 'soldier-1', targetId: 'soldier-2');

          expect(f.send(fire).refusal, isNull);
          final delayed = f.send(fire).events.single as OrderDelayed;
          f.wait(Duration.zero);
          final waiting = holder.units['soldier-1']!.private!.waiting.single;

          expect(
            waiting,
            WaitingOrder(seq: delayed.seq, order: fire, until: delayed.until),
          );
          expect(
            delayed.until,
            f.battle.state.units['soldier-1']!.weapon.nextShotAt,
          );
          expect(delayed.until, greaterThan(f.battle.time));

          f.wait(waiting.until - f.battle.time);

          expect(holder.units['soldier-1']!.private!.waiting, isEmpty);
          expect(f.battle.waitingOf('soldier-1'), isEmpty);
          expect(
            f.wal.read('f-1').entries.last.events.whereType<Attacked>(),
            hasLength(1),
          );
        },
      );

      test('RELIC-30 a relic comes, whole, into the view of a section whose '
          'unit sees it, and goes out by ID when none does', () {
        final holder = ViewHolder();
        f.host.subscribe('f-1', 's-2', holder);
        expect(holder.received.whereType<SectionView>().single.relics, isEmpty);

        f
          ..place('soldier-2', const CellRef(40, 2))
          ..wait(const Duration(seconds: 1));
        final came = holder.received.whereType<TickUpdate>().last;
        expect(came.relics.map((r) => r.relicId), contains('relic-1'));
        expect(holder.relics['relic-1']!.position, isNotNull);

        f
          ..place('soldier-2', const CellRef(40, 15))
          ..wait(const Duration(seconds: 1));
        final gone = holder.received.whereType<TickUpdate>().last;
        expect(gone.relicsGone, contains('relic-1'));
        expect(gone.relics, isEmpty);
        expect(holder.relics, isEmpty);
      });

      test('RELIC-05 Q-REL-17 the capture pot shows to the capturing team '
          'only, while it fills', () {
        final capturing = ViewHolder();
        final other = ViewHolder();
        f.host
          ..subscribe('f-1', 's-2', capturing)
          ..subscribe('f-1', 's-1', other);
        const units = ['commander-2', 'soldier-2', 'soldier-4'];
        for (final id in units) {
          f.place(id, const CellRef(40, 1));
        }
        final settings = f.battle.settings.capture;

        f
          ..send(
            const Capture(unitId: 'soldier-2', relicId: 'relic-1'),
            section: 's-2',
          )
          ..wait(Duration.zero);

        expect(
          capturing.relics['relic-1']!.capture,
          CaptureView(ap: settings.contributionAp, potAp: settings.potAp),
        );
        // RELIC-30: s-1 does not see the relic at all.
        expect(other.relics, isNot(contains('relic-1')));

        for (var i = 1; i < settings.potAp / settings.contributionAp; i++) {
          f.send(
            Capture(unitId: units[i % 3], relicId: 'relic-1'),
            section: 's-2',
          );
        }
        f.wait(Duration.zero);

        // Decision 251: the contribution that filled the pot captured the
        // relic; a full pot never shows.
        expect(capturing.relics['relic-1']!.owner, 'team-2');
        expect(capturing.relics['relic-1']!.capture, isNull);
        expect(other.relics, isNot(contains('relic-1')));
      });
    });

    group('relic alerts', () {
      late FogFixture f;

      setUp(() {
        f = FogFixture();
        f.battle.change((state) {
          final victory = state.victory!;
          return state
              .withRelic(state.relics['relic-1']!.copyWith(owner: 'team-1'))
              .withVictory(
                VictoryState(
                  relicOwners: {...victory.relicOwners, 'relic-1': 'team-1'},
                  teams: victory.teams,
                ),
              );
        });
        for (final id in ['commander-2', 'soldier-2', 'soldier-4']) {
          f.place(id, const CellRef(40, 1));
        }
      });

      void capture() {
        for (var i = 0; i < 10; i++) {
          final id = ['commander-2', 'soldier-2', 'soldier-4'][i % 3];
          f.send(
            Capture(unitId: id, relicId: 'relic-1'),
            section: 's-2',
          );
        }
        f.wait(const Duration(minutes: 31));
      }

      List<RelicAlert> alerts(ViewHolder holder) =>
          holder.received.whereType<RelicAlert>().toList();

      test('RELIC-10 decision 233 a relic captured alerts the previous owner '
          'team and nobody else; a player who connects afterwards receives '
          'the alert once', () {
        final one = ViewHolder();
        final two = ViewHolder();
        f.host
          ..subscribe('f-1', 's-1', one)
          ..subscribe('f-1', 's-2', two);

        capture();

        final alert = alerts(one).single;
        expect(alert.relicId, 'relic-1');
        expect(alert.team, 'team-2');
        expect(alerts(two), isEmpty);
        expect(f.battle.alerts.pending.keys, equals(['a-3']));

        final three = ViewHolder();
        f.host.subscribe('f-1', 's-3', three);
        expect(three.received.first, isA<SectionView>());
        expect(alerts(three), equals([alert]));

        final threeAgain = ViewHolder();
        f.host.subscribe('f-1', 's-3', threeAgain);
        expect(alerts(threeAgain), isEmpty);
      });

      test('ECO-04 M7.7 a subscriber gets the roster right after its whole '
          'view, again each time it subscribes, and before the alerts', () {
        capture();
        final holder = ViewHolder();

        f.host.subscribe('f-1', 's-3', holder);

        expect(holder.received[0], isA<SectionView>());
        expect(holder.received[1], isA<Roster>());
        expect(holder.received[2], isA<ManagerNotice>());
        expect(holder.received[3], isA<RelicAlert>());
        expect(holder.roster, SectionViews(f.battle).roster());

        final again = ViewHolder();
        f.host
          ..unsubscribe('f-1', holder)
          ..subscribe('f-1', 's-3', again);
        expect(again.received[1], equals(holder.roster));
      });

      test(
        'HQ-05 a subscriber is told who manages the HQ of its team right after '
        'the roster: nobody before a player of the team logged in',
        () {
          final none = ViewHolder();
          f.host.subscribe('f-1', 's-1', none);
          expect(none.received[2], const ManagerNotice());

          f.battle.change(
            (state) =>
                state.withTeam(state.teams['team-1']!.withManager('a-3')),
          );
          final managed = ViewHolder();
          final other = ViewHolder();
          f.host
            ..subscribe('f-1', 's-3', managed)
            ..subscribe('f-1', 's-2', other);

          expect(managed.manager, 'a-3');
          expect(other.manager, isNull);
        },
      );

      test('decision 233 the alerts not received yet survive a restart, from '
          'the snapshot or from the log after it', () async {
        f.host.snapshot('f-1');
        capture();
        await f.host.settle();

        final replayed = f.hostOn(f.wal, f.logs, f.snapshots);
        await replayed.recover('f-1');
        expect(
          replayed['f-1']!.alerts.pending.keys,
          unorderedEquals(['a-1', 'a-3']),
        );

        f.host.snapshot('f-1');
        await f.host.settle();
        final restored = f.hostOn(f.wal, f.logs, f.snapshots);
        final battle = await restored.recover('f-1');
        expect(battle.alerts.pending, equals(f.battle.alerts.pending));

        final three = ViewHolder();
        restored.subscribe('f-1', 's-3', three);
        expect(alerts(three).single.relicId, 'relic-1');
      });

      test('HQ-07 a connection, its EnterBattle entry, clears the alerts of '
          'its player', () {
        capture();
        f.host.submit(
          'f-1',
          Command(
            sender: const Sender(accountId: 'a-3', sectionId: 's-3'),
            sentAt: f.battle.time,
            order: const EnterBattle(),
          ),
          origin: Origin.server,
        );

        expect(f.battle.alerts.pending.keys, equals(['a-1']));
      });
    });

    group('per event type', () {
      late FogFixture f;
      late UpdateStream stream;
      late Map<String, ViewHolder> holders;

      setUp(() {
        f = FogFixture()
          // soldier-1 and soldier-2 see each other at 20 m, through their
          // camouflage; soldier-3 sees team-2's HQ, 30 m away.
          ..place('soldier-1', const CellRef(20, 15))
          ..place('soldier-2', const CellRef(22, 15))
          ..place('soldier-3', const CellRef(76, 19))
          ..place('soldier-4', const CellRef(78, 2));
        stream = UpdateStream(f.battle);
        holders = {
          for (final id in ['s-1', 's-2', 's-3']) id: ViewHolder(),
        };
        for (final MapEntry(:key, :value) in holders.entries) {
          stream.subscribe(key, value);
        }
      });

      /// The events of the next update of each section, by section.
      Map<String, List<BattleEvent>> heard(
        List<BattleEvent> events, {
        Command? command,
      }) {
        for (final holder in holders.values) {
          holder.received.clear();
        }
        stream
          ..hear(LogEntry(at: f.battle.time, command: command, events: events))
          ..flush();
        return {
          for (final MapEntry(:key, :value) in holders.entries)
            key: [
              for (final update in value.received.whereType<TickUpdate>())
                ...update.events,
            ],
        };
      }

      Set<String> sectionsOf(BattleEvent event, {Command? command}) => {
        for (final MapEntry(:key, :value) in heard([
          event,
        ], command: command).entries)
          if (value.contains(event)) key,
      };

      test('MAP-49 the countdown, eliminations and the world go to every '
          'section', () {
        for (final event in [
          const VictoryHoldStarted(team: 'team-1', winsAt: Duration(days: 1)),
          const VictoryHoldReset(team: 'team-1'),
          const Eliminated(team: 'team-2', loss: HqLoss.destroyed),
          const BattleStarted(battleId: 'f-1', mapId: 'plain', seed: 3),
          BattleStartTime(startedAt: DateTime.utc(2026, 11, 30)),
          const BattleEnded(
            winner: 'team-1',
            kind: WinKind.relics,
            eliminated: [],
          ),
          const StructureBuilt(siteId: 'w', structure: 'wall', cells: <Cell>[]),
          const ObjectDamaged(object: 'tree', cells: [], hp: 5),
          const ObjectDestroyed(object: 'tree', cells: []),
          CraterDug(at: Position.metres(1, 2, 0), radiusM: 8, depthM: 1),
        ]) {
          expect(sectionsOf(event), {'s-1', 's-2', 's-3'}, reason: '$event');
        }
      });

      test('RELIC-30 Q-REL-22 a relic event goes to the sections that see the '
          'relic, and its captures and losses to the teams they concern', () {
        // No section sees a relic yet.
        expect(
          sectionsOf(const RelicCaptured(relicId: 'relic-1', team: 'team-2')),
          {'s-2'},
        );
        expect(
          sectionsOf(
            const RelicCaptured(
              relicId: 'relic-1',
              team: 'team-2',
              previousOwner: 'team-1',
            ),
          ),
          {'s-1', 's-2', 's-3'},
        );
        expect(
          sectionsOf(const CaptureLost(relicId: 'relic-1', team: 'team-2')),
          {'s-2'},
        );
        expect(
          sectionsOf(
            const RelicLost(relicId: 'relic-2', previousOwner: 'team-1'),
          ),
          {'s-1', 's-3'},
        );
        expect(sectionsOf(const RelicLost(relicId: 'relic-2')), isEmpty);
        expect(
          sectionsOf(
            const MoveStarted(moverId: 'relic-1', arrivesAt: Duration.zero),
          ),
          isEmpty,
        );

        // s-3's soldier comes 10 m from relic-1; s-1 still sees no relic.
        f.place('soldier-3', const CellRef(40, 1));
        expect(
          sectionsOf(const RelicCaptured(relicId: 'relic-1', team: 'team-2')),
          {'s-2', 's-3'},
        );
        expect(
          sectionsOf(const CaptureLost(relicId: 'relic-1', team: 'team-2')),
          {'s-2', 's-3'},
        );
        expect(sectionsOf(const RelicLost(relicId: 'relic-1')), {'s-3'});
        expect(
          sectionsOf(
            const MoveStarted(moverId: 'relic-1', arrivesAt: Duration.zero),
          ),
          {'s-3'},
        );
        expect(
          sectionsOf(
            const Crushed(byId: 'relic-1', unitId: 'soldier-3', unitType: 'x'),
          ),
          {'s-3'},
        );
      });

      test('a unit action, a purchase, storage and orders go to its own '
          'section only', () {
        for (final event in [
          const WeaponSwapped(
            unitId: 'soldier-1',
            weapon: 'rifle',
            readyAt: Duration(days: 1),
          ),
          const TimeOnlyStarted(
            unitId: 'soldier-1',
            action: TimeOnly.reload,
            endsAt: Duration(days: 1),
          ),
          const Embarked(unitId: 'soldier-1', transportId: 'truck-1'),
          Disembarked(unitId: 'soldier-1', at: Position.metres(0, 0, 0)),
          const BuildStarted(
            unitId: 'soldier-1',
            siteId: 'w',
            structure: 'wall',
            cells: [],
            endsAt: Duration(days: 1),
          ),
          const RepairStarted(
            unitId: 'soldier-1',
            targetId: 'truck-1',
            endsAt: Duration(days: 1),
          ),
          const WorkResumed(
            unitId: 'soldier-1',
            workId: 'w',
            endsAt: Duration(days: 1),
          ),
          const WorkInterrupted(unitId: 'soldier-1', workId: 'w'),
          const ObservationStarted(
            unitId: 'soldier-1',
            endsAt: Duration(days: 1),
          ),
          const AddedToCapture(
            unitId: 'soldier-1',
            relicId: 'relic-1',
            potAp: 5,
          ),
          const AddedToPush(unitId: 'soldier-1', relicId: 'relic-1', potAp: 5),
          const UnitStored(unitId: 'soldier-1'),
          const RecallBegan(unitId: 'soldier-1', storedAt: Duration(days: 1)),
          UnitDeployed(unitId: 'soldier-1', at: Position.metres(0, 0, 0)),
          const NodePurchased(unitId: 'soldier-1', stat: 'hp', step: 1),
          const SectionLocked(sectionId: 's-1', until: Duration(days: 1)),
          const UnitPurchased(
            sectionId: 's-1',
            unitId: 'unit-9',
            unitType: 'soldier',
            price: 100,
          ),
          const WeaponPurchased(sectionId: 's-1', weapon: 'rifle', price: 10),
          const SectionJoined(
            sectionId: 's-1',
            accountId: 'a-1',
            team: 'team-1',
            units: [],
          ),
        ]) {
          expect(sectionsOf(event), {'s-1'}, reason: '$event');
        }
        // A unit gone since the last update: its own events still go to its
        // section; those of the HQ to every section of its team.
        f.battle.change((state) => state.withoutUnit('soldier-1'));
        expect(sectionsOf(const UnitStored(unitId: 'soldier-1')), {'s-1'});
        f.battle.change((state) => state.withoutUnit('hq-team-1'));
        expect(
          sectionsOf(
            const WeaponSwapped(
              unitId: 'hq-team-1',
              weapon: 'x',
              readyAt: Duration.zero,
            ),
          ),
          {'s-1', 's-3'},
        );
        expect(sectionsOf(const UnitStored(unitId: 'nobody')), isEmpty);
        final command = const Command(
          sender: Sender(accountId: 'a-2', sectionId: 's-2'),
          sentAt: Duration.zero,
          order: Observe(unitId: 'soldier-2'),
        ).stamped(origin: Origin.player, seq: 77);
        expect(
          sectionsOf(
            const OrderRefused(seq: 77, reason: 'x'),
            command: command,
          ),
          {'s-2'},
        );
        expect(
          sectionsOf(const OrderDelayed(seq: 77, until: Duration(days: 1))),
          {'s-2'},
        );
      });

      test('transfers, offers and the HQ manager go to the sections they '
          'concern', () {
        expect(
          sectionsOf(
            const MoneyTransferred(
              fromSectionId: 's-1',
              toSectionId: 's-3',
              received: 5,
              fee: 0,
            ),
          ),
          {'s-1', 's-3'},
        );
        expect(
          sectionsOf(
            const OfferPosted(
              offerId: 9,
              captorSectionId: 's-2',
              ownerSectionId: 's-1',
              released: [],
              wanted: [],
              price: 5,
            ),
          ),
          {'s-1', 's-2'},
        );
        f.battle.change(
          (state) => state.withOffer(
            9,
            const RansomOffer(
              captorSectionId: 's-2',
              ownerSectionId: 's-1',
              released: [],
              price: 5,
            ),
          ),
        );
        expect(sectionsOf(const OfferAccepted(offerId: 9)), {'s-1', 's-2'});
        expect(sectionsOf(const OfferRefused(offerId: 8)), isEmpty);
        expect(
          sectionsOf(const ManagerChanged(team: 'team-1', accountId: 'a-3')),
          {'s-1', 's-3'},
        );
      });

      test('MAP-29 a move, a crush, a heal or a repair goes to the sections '
          'that know every unit it names', () {
        // s-1 and s-2 see each other; s-3 sees neither.
        for (final event in [
          const MoveStarted(moverId: 'soldier-2', arrivesAt: Duration.zero),
          MoveStopped(moverId: 'soldier-1', at: Position.metres(0, 0, 0)),
          const UnitHealed(unitId: 'soldier-1', targetId: 'soldier-2', hp: 9),
          const Repaired(targetId: 'soldier-2', hp: 9),
          const WeaponPickedUp(unitId: 'soldier-2', droppedId: 'w-1'),
        ]) {
          expect(sectionsOf(event), {'s-1', 's-2'}, reason: '$event');
        }
        expect(
          sectionsOf(
            const MoveStarted(moverId: 'hq-team-1', arrivesAt: Duration.zero),
          ),
          {'s-1', 's-3'},
        );
        // HQ-50: the HQ's heal goes to those who know the HQ and the unit.
        expect(
          sectionsOf(
            const UnitHealed(unitId: 'hq-team-1', targetId: 'soldier-1', hp: 9),
          ),
          {'s-1'},
        );
      });

      test('decision 236 a unit that moves comes to the sections that see it '
          'with the time it arrives, and where and when it set off', () {
        final since = f.battle.time;
        final arrives = since + const Duration(seconds: 30);
        final from = f.battle.state.units['soldier-2']!.cell!;
        f.battle.change(
          (state) => state.withUnit(
            state.units['soldier-2']!.copyWith(
              cell: const CellRef(21, 15),
              movingUntil: arrives,
              movingFrom: from,
              movingSince: since,
            ),
          ),
        );

        heard(const []);

        final seen = holders['s-1']!.received.whereType<TickUpdate>().single;
        expect(seen.moved.single.unitId, 'soldier-2');
        expect(seen.moved.single.movingUntil, arrives);
        expect(seen.moved.single.movingFrom, f.views.positionOf(from));
        expect(seen.moved.single.movingSince, since);
        final own = holders['s-2']!.received.whereType<TickUpdate>().single;
        expect(own.ownUnits.single.movingUntil, arrives);
        expect(own.ownUnits.single.movingFrom, f.views.positionOf(from));
        expect(own.ownUnits.single.movingSince, since);
        expect(own.ownUnits.single.private, isNotNull);
      });

      test('decision 265 a moving HQ comes as a unit with the time it '
          'arrives: with its own state to its team, without to the enemy that '
          'sees it', () {
        final hq = hqId('team-2');
        final from = f.battle.state.units[hq]!.cell!;
        final arrives = f.battle.time + const Duration(hours: 2);
        f.battle.change(
          (state) => state.withUnit(
            state.units[hq]!.copyWith(
              cell: CellRef(from.x - 1, from.y),
              movingUntil: arrives,
            ),
          ),
        );

        heard(const []);

        final own = holders['s-2']!.received.whereType<TickUpdate>().single;
        expect(own.moved.single.unitId, hq);
        expect(own.moved.single.movingUntil, arrives);
        expect(own.ownUnits.single.unitId, hq);
        expect(own.ownUnits.single.private, isNotNull);
        final enemy = holders['s-3']!.received.whereType<TickUpdate>().single;
        expect(enemy.moved.single.unitId, hq);
        expect(enemy.moved.single.movingUntil, arrives);
        expect(enemy.ownUnits, isEmpty);
        expect(holders['s-1']!.received.whereType<TickUpdate>(), isEmpty);
      });

      test('a dropped weapon goes to the sections that see where it fell', () {
        final at = f.views.positionOf(const CellRef(22, 15));
        expect(
          sectionsOf(
            WeaponDropped(
              droppedId: 'w-1',
              weapon: 'rifle',
              at: at,
              goneAt: Duration.zero,
            ),
          ),
          {'s-1', 's-2'},
        );
      });

      test('COMBAT-57 decision 234 a shot by an unseen shooter shows only the '
          'hits on units the section knows', () {
        const shot = Attacked(
          attackerId: 'soldier-4',
          sectionId: 's-2',
          weapon: 'rifle',
          hit: true,
          impacts: [
            Impact(
              targetId: 'soldier-3',
              targetType: 'soldier',
              damage: 12,
              friendly: false,
              result: ImpactResult.damaged,
            ),
          ],
        );
        heard([shot]);

        final three = holders['s-3']!.received.whereType<TickUpdate>().single;
        expect(three.events, isEmpty);
        expect(
          three.unseenHits,
          equals([
            const UnseenHit(
              targetId: 'soldier-3',
              damage: 12,
              result: ImpactResult.damaged,
            ),
          ]),
        );
        expect(holders['s-1']!.received.whereType<TickUpdate>(), isEmpty);
      });

      test('stack decision 3 COMBAT-58 decision 237 a unit shots of one update '
          'are grouped into one burst, a shot alone stays an event; a shot '
          'whose outcome the section does not see shows as fired, with no '
          'clue of the unseen', () {
        Attacked shot(String target, double damage) => Attacked(
          attackerId: 'soldier-2',
          sectionId: 's-2',
          weapon: 'machine_gun',
          hit: true,
          impacts: [
            Impact(
              targetId: target,
              targetType: 'soldier',
              damage: damage,
              friendly: false,
              result: ImpactResult.damaged,
            ),
          ],
        );
        heard([
          shot('soldier-1', 3),
          shot('soldier-1', 4),
          shot('soldier-3', 1),
        ]);
        final burst = holders['s-1']!.received
            .whereType<TickUpdate>()
            .single
            .bursts
            .single;
        expect(burst.shots, 2);
        expect(burst.hits, 2);
        expect(burst.impacts.single.damage, 7);
        final unknown = holders['s-1']!.received
            .whereType<TickUpdate>()
            .single
            .fired
            .single;
        expect(unknown.shots, 1);
        expect(unknown.impacts, isEmpty);

        heard([shot('soldier-1', 5)]);
        final alone = holders['s-1']!.received
            .whereType<TickUpdate>()
            .single
            .events
            .single;
        expect(alone, equals(shot('soldier-1', 5)));

        heard(const [
          Attacked(
            attackerId: 'soldier-2',
            sectionId: 's-2',
            weapon: 'rifle',
            hit: false,
            impacts: [],
          ),
        ]);
        final missed = holders['s-1']!.received.whereType<TickUpdate>().single;
        expect(missed.events, isEmpty);
        expect(missed.fired.single.shots, 1);
      });

      test('decisions 234 and 237 M7.18 records what every section learned '
          'of each event, by the visibility of its updates', () {
        Attacked shot(String attacker, String target, {bool hit = true}) =>
            Attacked(
              attackerId: attacker,
              sectionId: 's-2',
              weapon: 'rifle',
              hit: hit,
              impacts: [
                Impact(
                  targetId: target,
                  targetType: 'soldier',
                  damage: 12,
                  friendly: false,
                  result: ImpactResult.damaged,
                ),
              ],
            );
        stream
          ..hear(
            LogEntry(
              at: f.battle.time,
              events: [
                // s-1 and s-2 see both; s-3 sees neither.
                shot('soldier-2', 'soldier-1'),
                // s-3 sees its unit hit, not the shooter.
                shot('soldier-4', 'soldier-3'),
                // s-1 sees the shooter, not its target.
                shot('soldier-2', 'soldier-3', hit: false),
                // RELIC-30: s-2 is told of its relic lost; no one sees it.
                const RelicLost(relicId: 'relic-2', previousOwner: 'team-2'),
              ],
            ),
            position: 7,
          )
          ..hear(
            LogEntry(
              at: f.battle.time,
              events: const [RelicLost(relicId: 'relic-1')],
            ),
          )
          ..flush();
        final learned = f.battle.learned;

        expect(learned.of('s-1', 7, 0), Learned.whole);
        expect(learned.of('s-3', 7, 0), isNull);
        expect(
          learned.of('s-3', 7, 1),
          const Learned(shooter: false, impacts: [0]),
        );
        expect(learned.of('s-1', 7, 1), isNull);
        expect(learned.of('s-1', 7, 2), const Learned(impacts: []));
        expect(learned.of('s-2', 7, 3), Learned.whole);
        expect(learned.of('s-1', 7, 3), isNull);
        expect(learned.of('s-3', 7, 3), isNull);
        // 0: the start entry; the entry heard with no position is not
        // recorded.
        expect(learned.positions, [0, 7]);
      });

      test('HQ-29 a unit stored leaves the other sections views, and stays '
          'in its own section view with its place', () {
        f.battle.change(
          (state) => state.withUnit(
            state.units['soldier-1']!.copyWith(
              location: const Stored(),
              clearCell: true,
            ),
          ),
        );
        heard(const []);

        final two = holders['s-2']!.received.whereType<TickUpdate>().single;
        expect(two.gone, equals(['soldier-1']));
        final one = holders['s-1']!.received.whereType<TickUpdate>().single;
        expect(one.ownUnits.single.private!.place, UnitPlace.stored);
        expect(holders['s-1']!.units['soldier-1']!.position, isNull);
      });

      test('an update holds nothing that did not change', () {
        heard(const []);
        for (final holder in holders.values) {
          expect(holder.received, isEmpty);
        }
      });

      test('throws an $ArgumentError for a section not in the battle', () {
        expect(
          () => stream.subscribe('s-9', ViewHolder()),
          throwsArgumentError,
        );
        expect(
          () => f.host.subscribe('nope', 's-1', ViewHolder()),
          throwsArgumentError,
        );
      });
    });
  });
}

extension on FogFixture {
  SectionViews get views => SectionViews(battle);
}
