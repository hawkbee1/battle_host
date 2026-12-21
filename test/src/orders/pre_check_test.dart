import 'package:battle_client/battle_client.dart';
import 'package:battle_host/battle_host.dart';
import 'package:battle_pathfinding/battle_pathfinding.dart';
import 'package:battle_protocol/battle_protocol.dart';
import 'package:battle_rules/battle_rules.dart';
import 'package:test/test.dart';

import '../../helpers/fixtures.dart';
import '../../helpers/orders.dart';

/// `battle_client`'s order pre-check on the plan's own data, as the app
/// builds it.
final _check = OrderPreCheck(
  combat: planData.combat,
  units: planData.units,
  storage: planData.battle.storage,
  capture: planData.battle.capture,
);

/// A battle of the valley where `soldier-1` holds [ap] AP now.
OrdersFixture _holding(double ap) {
  final f = OrdersFixture();
  f.changeUnit(
    'soldier-1',
    (unit) => unit.copyWith(
      pool: ApPool(
        max: unit.pool.max,
        recoveryDelayS: unit.pool.recoveryDelayS,
        value: ap,
        updatedAt: f.battle.time,
      ),
    ),
  );
  return f;
}

/// The pre-check's verdict and the host's answer agree: refused with the
/// same code, or both accepted.
void _agree(PreChecked check, HandledOrder answer) {
  switch (check) {
    case PreCheckRefused(:final reason):
      expect(answer.refusal?.code, reason.code);
    case PreCheckPassed():
      expect(answer.refusal, isNull);
  }
}

void main() {
  group('the order pre-check against the host (stack decision 8)', () {
    final shotAp = planData.combat.weaponTypes['rifle']!.apPerShot;
    final contributionAp = planData.battle.capture.contributionAp;

    for (final (name, ap, refused) in [
      ("COMBAT-06 refuses a shot beyond the unit's AP", shotAp - 0.5, true),
      ('COMBAT-06 accepts the shot once the AP have recovered', shotAp, false),
    ]) {
      test(name, () {
        // Within the rifle's 30 m and the soldier's sight (decisions 266,
        // 267).
        final f = _holding(ap)
          ..changeUnit(
            'soldier-2',
            (unit) => unit.copyWith(cell: const CellRef(1, 1)),
          );
        final views = SectionViews(f.battle);
        final check = _check.fire(
          shooter: views.unit(f.unit('soldier-1'), 's-1'),
          target: views.unit(f.unit('soldier-2'), 's-1'),
          time: f.battle.time,
        );

        expect(check is PreCheckRefused, refused);
        _agree(
          check,
          f.send(const Fire(unitId: 'soldier-1', targetId: 'soldier-2')),
        );
      });
    }

    test('decision 247 refuses a fire order at a friend', () {
      final f = _holding(shotAp);
      final views = SectionViews(f.battle);
      final check = _check.fire(
        shooter: views.unit(f.unit('soldier-1'), 's-1'),
        target: views.unit(f.unit('commander-1'), 's-1'),
        time: f.battle.time,
      );

      expect(check, const PreCheckRefused(PreCheckRefusal.targetIsFriendly));
      _agree(
        check,
        f.send(const Fire(unitId: 'soldier-1', targetId: 'commander-1')),
      );
    });

    for (final (name, ap, refused) in [
      (
        "COMBAT-06 refuses a capture contribution beyond the unit's AP",
        contributionAp - 0.5,
        true,
      ),
      (
        'RELIC-05 accepts a contribution the unit pays for',
        contributionAp,
        false,
      ),
    ]) {
      test(name, () {
        final f = _holding(ap);
        final views = SectionViews(f.battle);
        final check = _check.contributeToCapture(
          unit: views.unit(f.unit('soldier-1'), 's-1'),
          relic: views.relic(f.battle.state.relics['relic-1']!, 's-1'),
          time: f.battle.time,
        );

        expect(check is PreCheckRefused, refused);
        _agree(
          check,
          f.send(const Capture(unitId: 'soldier-1', relicId: 'relic-1')),
        );
      });
    }

    group('UNIT-39 decision 252 a deployment needs room under the cap', () {
      /// `s-1` at level 1 (cap 5) with [field] units on the field, the
      /// commander among them, and the rest stored.
      OrdersFixture withField(int field) {
        final f = OrdersFixture();
        final own = [
          for (final unit in f.battle.state.units.values)
            if (unit.sectionId == 's-1' && unit.type.life.countsInSectionCap)
              unit.id,
        ]..remove('commander-1');
        for (final (i, id) in own.indexed) {
          f.changeUnit(
            id,
            (unit) => i < field - 1
                ? unit.copyWith(location: const Deployed(), cell: CellRef(i, 4))
                : unit.copyWith(location: const Stored(), clearCell: true),
          );
        }
        return f;
      }

      void deployAgrees(OrdersFixture f, String unitId) {
        final views = SectionViews(f.battle);
        final owned = [
          for (final unit in f.battle.state.units.values)
            if (unit.sectionId == 's-1') views.unit(unit, 's-1'),
        ];
        final check = _check.deploy(
          unit: views.unit(f.unit(unitId), 's-1'),
          portal: views.positionOf(const CellRef(0, 0)),
          seen: [
            for (final unit in f.battle.state.units.values)
              if (unit.sectionId == 's-2') views.unit(unit, 's-1'),
          ],
          time: f.battle.time,
          section: views.section('s-1'),
          owned: owned,
        );
        _agree(check, f.send(Deploy(unitId: unitId)));
      }

      for (final (field, refused) in [(4, false), (5, true), (6, true)]) {
        test('UNIT-39 with $field units on the field', () {
          final f = withField(field);
          final views = SectionViews(f.battle);
          expect(
            _check.deploy(
              unit: views.unit(f.unit('soldier-4'), 's-1'),
              portal: null,
              seen: const [],
              time: f.battle.time,
              section: views.section('s-1'),
              owned: [
                for (final unit in f.battle.state.units.values)
                  if (unit.sectionId == 's-1') views.unit(unit, 's-1'),
              ],
            ),
            refused
                ? const PreCheckRefused(PreCheckRefusal.noRoom)
                : const PreCheckPassed(),
          );
          deployAgrees(f, 'soldier-4');
        });
      }

      test('UNIT-39 the commander alone deploys', () {
        final f = withField(1)
          ..changeUnit(
            'commander-1',
            (unit) => unit.copyWith(location: const Stored(), clearCell: true),
          );
        deployAgrees(f, 'commander-1');
        expect(f.unit('commander-1').location, isA<Deployed>());
      });
    });
  });
}
