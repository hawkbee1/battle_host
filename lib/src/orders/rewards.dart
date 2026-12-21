import 'package:battle_host/src/core/battle.dart';
import 'package:battle_host/src/core/battle_state.dart';
import 'package:battle_host/src/orders/world.dart';
import 'package:battle_protocol/battle_protocol.dart';
import 'package:battle_rules/battle_rules.dart';

/// Hears the events of a battle with its state before them, and makes
/// what follows from them (Observer, stack decision 7).
abstract interface class BattleListener {
  /// What follows from [events], which changed the state from [before]:
  /// the state changes it makes, and the events they give.
  List<BattleEvent> hear(List<BattleEvent> events, BattleState before);
}

/// {@template rewards}
/// The XP and money earned on the events that give them (UNIT-05 to
/// UNIT-10, UNIT-14, ECO-02, ECO-03, ECO-18; decisions 201, 202): hits and
/// kills, constructions, repairs, heals, HQ hits and destruction. A section
/// that loses its last unit besides its commander gets its money floor
/// (ECO-13).
///
/// A target taken prisoner or turned earns the kill's XP, not its money
/// (decision 223). An HQ hit and its destruction earn XP and money
/// (decision 224).
/// {@endtemplate}
final class Rewards implements BattleListener {
  /// {@macro rewards}
  new({required this.battle, required this.world})
    : _xp = XpRules(battle.definitions.units.progression),
      _money = MoneyRules(battle.definitions.economy);

  /// The battle.
  final Battle battle;

  /// Its world geometry.
  final World world;

  final XpRules _xp;
  final MoneyRules _money;

  BattleState get _state => battle.state;

  @override
  List<BattleEvent> hear(List<BattleEvent> events, BattleState before) {
    for (final event in events) {
      switch (event) {
        case Attacked():
          _attacked(event, before);
        case StructureBuilt(:final siteId, :final cells):
          final builder = before.units.values.firstWhere(
            (unit) => unit.work?.workId == siteId,
          );
          final at = world.pointOf(world.cellOf(cells.first)!);
          _award(
            builder.id,
            ActionXp(UnitAction.build, FromBuild(xM: at.x, yM: at.y)),
          );
          _pay(builder, const ConstructionEarning());
        case Repaired(:final targetId):
          final repairer = before.units.values.firstWhere(
            (unit) =>
                unit.work?.workId == targetId && unit.work!.structure == null,
          );
          _award(
            repairer.id,
            ActionXp(UnitAction.repair, FromTarget(targetId)),
          );
        case UnitHealed(:final unitId, :final targetId):
          final healer = _state.units[unitId]!;
          _award(unitId, ActionXp(UnitAction.heal, FromTarget(targetId)));
          _pay(healer, HealEarning(healer.type));
        // UNIT-06, decision 269: an observation and a push are special
        // actions too.
        case ObservationStarted(:final unitId):
          _award(unitId, ActionXp(UnitAction.observe, FromTarget(unitId)));
        case AddedToPush(:final unitId, :final relicId):
          _award(unitId, ActionXp(UnitAction.push, FromTarget(relicId)));
        case RelicCaptured(:final relicId, :final team):
          // UNIT-07, decision 179: shared by the AP each unit put in.
          final pot = _filledPot(relicId, team, events, before);
          for (final MapEntry(key: unitId, value: xp)
              in _xp.captureShares(pot).entries) {
            _gain(unitId, xp);
          }
        case BattleEnded(:final winner):
          // UNIT-11: every unit of the winning team.
          for (final unit in _state.units.values.toList()) {
            if (_state.teamOf(unit) == winner) {
              _gain(unit.id, _xp.victoryXp);
            }
          }
        case _:
          break;
      }
    }
    _safetyNet(before);
    return const [];
  }

  /// The capture pot of [relicId] as [team]'s contribution filled it:
  /// the pot held before [events], and what they added (decision 251: the
  /// relic is captured in the same tick, so the state no longer holds it).
  CapturePot _filledPot(
    String relicId,
    String team,
    List<BattleEvent> events,
    BattleState before,
  ) {
    final held = before.relics[relicId]!.capturePot;
    var pot = held != null && held.team == team ? held : CapturePot(team: team);
    for (final event in events) {
      if (event case AddedToCapture(relicId: final id, :final unitId)
          when id == relicId) {
        pot = pot.plus(unitId, battle.settings.capture.contributionAp);
      }
    }
    return pot;
  }

  void _attacked(Attacked attack, BattleState before) {
    final attacker = before.units[attack.attackerId]!;
    final attackerXp = attacker.xp.earned;
    for (final impact in attack.impacts) {
      final out = impact.result != ImpactResult.damaged;
      // Decision 201: the shot that kills, or destroys an HQ, earns its kill
      // unshrunk by its own hit.
      final history = _state.units[attack.attackerId]?.xpHistory ?? XpHistory();
      final target = before.units[impact.targetId]!;
      // Decision 224: a hit on a team's one unit, its HQ, and its
      // destruction.
      if (target.type.life.onePerTeam) {
        _award(
          attack.attackerId,
          HqHitXp(hqId: impact.targetId, friendly: impact.friendly),
        );
        _pay(attacker, HqHitEarning(own: impact.friendly));
        if (!out) continue;
        _award(
          attack.attackerId,
          HqDestroyedXp(hqId: impact.targetId, friendly: impact.friendly),
          history: history,
        );
        _pay(attacker, HqDestroyedEarning(own: impact.friendly));
        continue;
      }
      final targetXp = target.xp.earned;
      _award(
        attack.attackerId,
        HitXp(
          targetId: impact.targetId,
          attackerXp: attackerXp,
          targetXp: targetXp,
          friendly: impact.friendly,
        ),
      );
      _pay(attacker, HitEarning(ally: impact.friendly));
      if (!out) continue;
      _award(
        attack.attackerId,
        KillXp(
          targetId: impact.targetId,
          attackerXp: attackerXp,
          targetXp: targetXp,
          friendly: impact.friendly,
        ),
        history: history,
      );
      if (impact.result == ImpactResult.killed) {
        _pay(attacker, KillEarning(ally: impact.friendly));
      }
    }
  }

  /// Gives [unitId] the XP of [event], less its section's share (UNIT-14),
  /// priced against its awards [history] (its own by default) and added to
  /// its own. A unit that died of its own shot earns nothing, nor does a
  /// unit its team owns, the HQ (Q-HQ-17).
  void _award(String unitId, XpEvent event, {XpHistory? history}) {
    final unit = _state.units[unitId];
    final section = _state.sections[unit?.sectionId];
    if (unit == null || section == null) return;
    final award = _xp.earn(
      event,
      history: unit.xpHistory ?? XpHistory(),
      at: battle.time,
    );
    final priced = history == null
        ? award
        : _xp.earn(event, history: history, at: battle.time);
    final split = _xp.split(priced.xp);
    battle.change(
      (state) => state
          .withUnit(
            unit.copyWith(
              xp: unit.xp.gained(split.unit),
              xpHistory: award.history,
            ),
          )
          .withSection(section.withWallet(xp: section.xp + split.section)),
    );
  }

  /// Gives [unitId] [xp] that no repeat shrinks, less its section's share;
  /// nothing to a unit its team owns (Q-HQ-17).
  void _gain(String unitId, double xp) {
    final unit = _state.units[unitId];
    final section = _state.sections[unit?.sectionId];
    if (unit == null || section == null) return;
    final split = _xp.split(xp);
    battle.change(
      (state) => state
          .withUnit(unit.copyWith(xp: unit.xp.gained(split.unit)))
          .withSection(section.withWallet(xp: section.xp + split.section)),
    );
  }

  /// Pays [earning] to the section of [unit]; a unit its team owns earns
  /// none (Q-HQ-17).
  void _pay(UnitState unit, Earning earning) {
    final amount = _money.earned(earning);
    final section = _state.sections[unit.sectionId];
    if (amount == 0 || section == null) return;
    battle.change(
      (state) =>
          state.withSection(section.withWallet(money: section.money + amount)),
    );
  }

  /// ECO-13: a section that lost a unit and owns none left besides its
  /// commander gets `max(money, minStartingMoney)`. One pass over the
  /// units finds the sections that lost one (P-02, M5 Issue 19).
  void _safetyNet(BattleState before) {
    if (identical(before.units, _state.units)) return;
    final losers = <String>{};
    for (final unit in before.units.values) {
      if (unit.sectionId case final section?
          when _state.units[unit.id]?.sectionId != section) {
        losers.add(section);
      }
    }
    if (losers.isEmpty) return;
    for (final section in _state.sections.values) {
      if (!losers.contains(section.id)) continue;
      final left = _state.units.values
          .where(
            (unit) =>
                unit.sectionId == section.id && !unit.type.life.leadsSection,
          )
          .length;
      battle.change(
        (state) => state.withSection(
          section.withWallet(
            money: _money.afterUnitLost(
              section.money,
              unitsLeft: left,
              warMinStartingMoney: battle.minStartingMoney,
            ),
          ),
        ),
      );
    }
  }
}

/// {@template storage_locks}
/// The 24-hour lock of a section whose last unit left the field, however
/// it left: stored, recalled, killed, taken prisoner or turned (HQ-35,
/// SOC-09, decisions 120, 204). The storage forced by its commander's
/// death starts none (decision 125).
/// {@endtemplate}
final class StorageLocks implements BattleListener {
  /// {@macro storage_locks}
  new(this.battle)
    : _storage = StorageRules(
        battle: battle.settings,
        morale: battle.definitions.combat.morale,
      );

  /// The battle.
  final Battle battle;

  final StorageRules _storage;

  @override
  List<BattleEvent> hear(List<BattleEvent> events, BattleState before) {
    final state = battle.state;
    final fielded = {
      for (final unit in before.units.values)
        if (unit.onField && unit.type.life.storable) ?unit.sectionId,
    };
    if (fielded.isEmpty) return const [];
    final units = <String, List<(UnitType, UnitLocation)>>{};
    for (final unit in state.units.values) {
      if (unit.sectionId case final section? when fielded.contains(section)) {
        (units[section] ??= []).add((unit.type, unit.location));
      }
    }
    final locked = <BattleEvent>[];
    for (final section in state.sections.values) {
      if (!fielded.contains(section.id) ||
          state.teams[section.team]!.eliminated) {
        continue;
      }
      final until = _storage.lockAfter(
        at: battle.time,
        units: units[section.id] ?? const [],
        byCommanderDeath: _commanderDied(events, before, section.id),
      );
      if (until == null) continue;
      battle
        ..change((state) => state.withSection(section.lockedTo(until)))
        ..schedule(until, SectionUnlocks(section.id));
      locked.add(SectionLocked(sectionId: section.id, until: until));
    }
    return locked;
  }

  /// Whether [events] killed the commander of [sectionId], by a shot or a
  /// crush (UNIT-28).
  static bool _commanderDied(
    List<BattleEvent> events,
    BattleState before,
    String sectionId,
  ) {
    bool commander(String unitId) {
      final unit = before.units[unitId];
      return unit != null &&
          unit.sectionId == sectionId &&
          unit.type.life.leadsSection;
    }

    return events.any(
      (event) => switch (event) {
        Attacked(:final impacts) => impacts.any(
          (impact) =>
              impact.result == ImpactResult.killed &&
              commander(impact.targetId),
        ),
        Crushed(:final unitId) => commander(unitId),
        _ => false,
      },
    );
  }
}
