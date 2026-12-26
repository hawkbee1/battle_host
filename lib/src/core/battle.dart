import 'package:battle_host/src/core/battle_setup.dart';
import 'package:battle_host/src/core/battle_state.dart';
import 'package:battle_host/src/core/battle_world.dart';
import 'package:battle_host/src/core/shared_map.dart';
import 'package:battle_host/src/core/timer_queue.dart';
import 'package:battle_host/src/orders/command_handler.dart';
import 'package:battle_host/src/stream/pending_alerts.dart';
import 'package:battle_map/battle_map.dart'
    show StartArea, StartGround, startAreas;
import 'package:battle_pathfinding/battle_pathfinding.dart'
    show CellRef, groundSurface;
import 'package:battle_protocol/battle_protocol.dart';
import 'package:battle_rules/battle_rules.dart';
import 'package:battle_stats/battle_stats.dart' show SectionsLearned;

/// Mixed into a battle's seed for the random its HQ places are drawn with
/// (decision 271): the draw is seeded like every roll of the battle (stack
/// decision 7) but leaves the battle's own random where it starts, so the
/// draws an HQ takes do not shift its later rolls.
const _hqDrawSalt = 0x48510000;

/// Something a battle must do at a set time.
sealed class BattleTimer {
  const new();
}

/// {@template section_unlocks}
/// The full storage lock of [sectionId] ends (HQ-35): it may deploy again.
/// {@endtemplate}
final class SectionUnlocks extends BattleTimer {
  /// {@macro section_unlocks}
  const new(this.sectionId);

  /// The section.
  final String sectionId;
}

/// {@template run_order}
/// The wait of [command] for its weapon ends: it is checked again on the
/// state of that time, then carried out or refused (Q-CBT-41, deferred
/// from M4.11).
/// {@endtemplate}
final class RunOrder extends BattleTimer {
  /// {@macro run_order}
  const new(this.command);

  /// The waiting command.
  final Command command;
}

/// {@template work_ends}
/// The build or repair of [unitId] ends (COMBAT-07).
/// {@endtemplate}
final class WorkEnds extends BattleTimer {
  /// {@macro work_ends}
  const new(this.unitId);

  /// The unit.
  final String unitId;
}

/// {@template recall_ends}
/// The recall of [unitId] ends: it is stored, unless it left the field
/// since (HQ-32).
/// {@endtemplate}
final class RecallEnds extends BattleTimer {
  /// {@macro recall_ends}
  const new(this.unitId);

  /// The unit.
  final String unitId;
}

/// {@template relic_arrives}
/// The push of [relicId] reaches where it stops (RELIC-24).
/// {@endtemplate}
final class RelicArrives extends BattleTimer {
  /// {@macro relic_arrives}
  const new(this.relicId);

  /// The relic.
  final String relicId;
}

/// {@template hold_ends}
/// A team's relic hold reaches its end: it wins unless it was reset
/// (RELIC-14).
/// {@endtemplate}
final class HoldEnds extends BattleTimer {
  /// {@macro hold_ends}
  const new();
}

/// {@template flight_ends}
/// The landing or take-off of [unitId] ends: it [flying] or not.
/// {@endtemplate}
final class FlightEnds extends BattleTimer {
  /// {@macro flight_ends}
  const new(this.unitId, {required this.flying});

  /// The unit.
  final String unitId;

  /// Whether it flies once done.
  final bool flying;
}

/// {@template server_check}
/// The fire check of [unitId], a unit of a server-managed section, is due
/// (AI-07).
/// {@endtemplate}
final class ServerCheck extends BattleTimer {
  /// {@macro server_check}
  const new(this.unitId);

  /// The unit.
  final String unitId;
}

/// {@template battle_memento}
/// What a snapshot keeps of a battle (Memento, stack decision 7): enough to
/// restore it on its map with the shared definitions. Only `Battle` makes
/// one and reads one back; the host stores it encoded.
/// {@endtemplate}
final class BattleMemento {
  /// {@macro battle_memento}
  const new({
    required this.battleId,
    required this.mapId,
    required this.settings,
    required this.seed,
    required this.randomState,
    required this.minStartingMoney,
    required this.state,
    required this.time,
    required this.nextSeq,
    required this.timers,
    required this.timersFired,
    this.alerts = const {},
    this.learned,
  });

  /// The battle.
  final String battleId;

  /// Its map.
  final String mapId;

  /// Its own settings (decision 172).
  final BattleSettings settings;

  /// The seed of its random.
  final int seed;

  /// The state of its random.
  final List<int> randomState;

  /// The money floor of its war's sections.
  final int minStartingMoney;

  /// Its state.
  final BattleState state;

  /// Its battle time.
  final Duration time;

  /// The sequence number of its next accepted command.
  final int nextSeq;

  /// Its timers, in the order they fire.
  final List<(Duration, BattleTimer)> timers;

  /// The timers it fired.
  final int timersFired;

  /// The relic alerts its players have not received yet, by account
  /// (decision 233).
  final Map<String, List<RelicAlert>> alerts;

  /// What each section learned of each event of its log so far (M7.18);
  /// null for none.
  final SectionsLearned? learned;
}

/// {@template battle}
/// One battle in memory (decision 3) on a [map] it shares with the other
/// battles of the process, with its own [settings] (decision 172) and its
/// seeded [random].
///
/// Lazy state with a slow tick (stack decision 1): a unit's AP are read at
/// any time from its last update ([apOf], COMBAT-02), so [advanceTo] does
/// no work for idle units and jumps over time where no timer is due. The
/// 1 Hz work of combat and vision joins it with the orders (M5.11).
/// {@endtemplate}
final class Battle {
  /// {@macro battle}
  ///
  /// Starts the battle of [setup] on [map]: each team's HQ, the unit type
  /// with one per team, deployed at a place drawn in its team's starting
  /// area (HQ-01, decisions 265, 271), the relics at their starting points
  /// (RELIC-02),
  /// every unit in storage with full AP and HP and base morale (UNIT-31,
  /// decision 212), playing its evolved type (UNIT-18).
  ///
  /// Throws a [GameDataException] for settings the definitions refuse and
  /// an [ArgumentError] for a team count the map has no starting points
  /// for, an unknown unit type or a repeated ID.
  factory start({
    required BattleSetup setup,
    required SharedMap map,
    required GameData definitions,
  }) {
    final settings = definitions.checkSettings(setup.settings);
    final starts =
        map.host.hqStarts[setup.teams.length] ??
        (throw ArgumentError.value(
          setup.teams.length,
          'teams',
          'the map ${map.id} has no starting points for that many teams',
        ));
    final places = _hqPlaces(
      areas: startAreas(
        width: map.host.navigation.width,
        depth: map.host.navigation.depth,
        starts: starts,
        settings: settings.hqStart,
      ),
      starts: starts,
      ground: map.startGround(definitions),
      relics: map.host.relicStarts,
      tries: settings.hqStart.tries,
      random: XorshiftRandom(setup.seed ^ _hqDrawSalt),
    );
    final war = WarRules(battle: settings, morale: definitions.combat.morale);
    final evolution = Evolution(definitions.units.trees);
    final units = <String, UnitState>{};
    final sections = <String, SectionState>{};
    final teams = <String, TeamState>{};
    final hq = definitions.units.unitTypes.values.singleWhere(
      (type) => type.life.onePerTeam,
    );
    for (final (index, team) in setup.teams.indexed) {
      _unique(teams, team.id, 'team');
      teams[team.id] = TeamState(id: team.id);
      final start = war.atBattleStart(hq);
      units[hqId(team.id)] = UnitState(
        id: hqId(team.id),
        owner: TeamOwner(team.id),
        type: hq,
        tree: SkillTree(),
        xp: const UnitXp(),
        location: const Deployed(),
        pool: start.pool,
        health: start.health,
        morale: start.morale,
        weapon: WeaponState.forNewUnit(hq, definitions.combat),
        cell: places[index],
      );
      for (final section in team.sections) {
        _unique(sections, section.id, 'section');
        sections[section.id] = _sectionState(section, team.id, definitions);
        for (final unit in section.units) {
          _unique(units, unit.id, 'unit');
          units[unit.id] = _unitState(
            unit,
            section.id,
            definitions: definitions,
            war: war,
            evolution: evolution,
          );
        }
      }
    }
    final battle = Battle._(
      id: setup.battleId,
      map: map,
      definitions: definitions,
      settings: settings,
      random: XorshiftRandom(setup.seed),
      minStartingMoney:
          setup.minStartingMoney ?? definitions.economy.minStartingMoney,
      state: BattleState(
        victory: VictoryRules(settings.victory).start(
          relics: [
            for (var i = 1; i <= map.host.relicStarts.length; i++) 'relic-$i',
          ],
          teams: teams.keys,
        ),
        weather: settings.weather.states.first,
        units: Map.unmodifiable(units),
        sections: Map.unmodifiable(sections),
        teams: Map.unmodifiable(teams),
        relics: Map.unmodifiable({
          for (final (index, cell) in map.host.relicStarts.indexed)
            'relic-${index + 1}': RelicState(
              id: 'relic-${index + 1}',
              cell: cell,
            ),
        }),
      ),
    );
    // AI-07: each unit of a server-managed section has its fire check.
    final check = ServerFireCheck(settings.serverManaged)
        .nextAfter(Duration.zero);
    for (final unit in units.values) {
      if (sections[unit.sectionId]?.serverManaged ?? false) {
        battle.schedule(check, ServerCheck(unit.id));
      }
    }
    return battle;
  }

  /// The battle [memento] holds, on [map], the map it names, with the
  /// shared [definitions]: its world rebuilt from its delta layer, its
  /// timers, its random and its sequence numbers where they were (Memento,
  /// stack decisions 2 and 7). It goes on as the battle that was saved
  /// would have.
  ///
  /// Throws an [ArgumentError] for a map that is not the one it names, and
  /// a [GameDataException] for settings the definitions refuse.
  factory restore(
    BattleMemento memento, {
    required SharedMap map,
    required GameData definitions,
  }) {
    if (map.id != memento.mapId) {
      throw ArgumentError.value(map.id, 'map', 'is not ${memento.mapId}');
    }
    final battle =
        Battle._(
            id: memento.battleId,
            map: map,
            definitions: definitions,
            settings: definitions.checkSettings(memento.settings),
            random: XorshiftRandom.resume(
              seed: memento.seed,
              state: memento.randomState,
            ),
            minStartingMoney: memento.minStartingMoney,
            state: memento.state,
            alerts: PendingAlerts(memento.alerts),
            learned: memento.learned,
          )
          .._time = memento.time
          .._nextSeq = memento.nextSeq
          .._fired = memento.timersFired
          .._world = BattleWorld.load(map, memento.state.delta);
    for (final (at, timer) in memento.timers) {
      battle._schedule(at, timer);
    }
    return battle;
  }

  new _({
    required this.id,
    required this.map,
    required this.definitions,
    required this.settings,
    required this.random,
    required this.minStartingMoney,
    required this._state,
    PendingAlerts? alerts,
    SectionsLearned? learned,
  }) : alerts = alerts ?? PendingAlerts(),
       learned = learned ?? SectionsLearned();

  /// Each team's HQ place, drawn in its area with [random] until it is one
  /// an HQ may start at on [ground] (Q-HQ-23): its starting point in
  /// [starts] after [tries] draws that are not. Relics on an island are
  /// not pushed there, so only those on the ground count.
  static List<CellRef> _hqPlaces({
    required List<StartArea> areas,
    required List<CellRef> starts,
    required StartGround ground,
    required List<CellRef> relics,
    required int tries,
    required SeededRandom random,
  }) {
    final pushed = [
      for (final relic in relics)
        if (relic.surface == groundSurface) relic,
    ];
    return [
      for (final (index, area) in areas.indexed)
        _firstFit(area, ground, pushed, tries, random) ?? starts[index],
    ];
  }

  static CellRef? _firstFit(
    StartArea area,
    StartGround ground,
    List<CellRef> relics,
    int tries,
    SeededRandom random,
  ) {
    for (var draw = 0; draw < tries; draw++) {
      final cell = area.draw(random);
      if (ground.hqFits(cell, relics)) return cell;
    }
    return null;
  }

  static void _unique(Map<String, Object> seen, String id, String what) {
    if (seen.containsKey(id)) {
      throw ArgumentError.value(id, what, 'appears twice');
    }
  }

  static SectionState _sectionState(
    SectionSetup section,
    String team,
    GameData definitions,
  ) {
    for (final weapon in section.weapons) {
      if (!definitions.combat.weaponTypes.containsKey(weapon)) {
        throw ArgumentError.value(weapon, 'weapons', 'no such weapon');
      }
    }
    return SectionState(
      id: section.id,
      accountId: section.accountId,
      team: team,
      money: section.money,
      xp: section.xp,
      medals: section.medals,
      guildId: section.guildId,
      guildChief: section.guildChief,
      serverManaged: section.serverManaged,
      storedWeapons: StoredWeapons(List.unmodifiable(section.weapons)),
    );
  }

  /// [unit] in storage with full AP and HP and base morale, playing its
  /// evolved type (UNIT-18, UNIT-31).
  static UnitState _unitState(
    UnitSetup unit,
    String sectionId, {
    required GameData definitions,
    required WarRules war,
    required Evolution evolution,
  }) {
    final base =
        definitions.units.unitTypes[unit.type] ??
        (throw ArgumentError.value(unit.type, 'type', 'no such unit'));
    final tree = unit.tree ?? SkillTree();
    final type = evolution.evolve(base, tree);
    final start = war.atBattleStart(type);
    final weapon = unit.weapon == null
        ? WeaponState.forNewUnit(type, definitions.combat)
        : WeaponState.ready(
            definitions.combat.weaponTypes[unit.weapon] ??
                (throw ArgumentError.value(
                  unit.weapon,
                  'weapon',
                  'no such weapon',
                )),
          );
    return UnitState(
      id: unit.id,
      owner: SectionOwner(sectionId),
      type: type,
      tree: tree,
      xp: unit.xp,
      location: start.location,
      pool: start.pool,
      health: start.health,
      morale: start.morale,
      weapon: weapon,
    );
  }

  /// The battle.
  final String id;

  /// Its map, shared with the other battles on it.
  final SharedMap map;

  /// The shared definitions of `plan/data`.
  final GameData definitions;

  /// Its own settings.
  final BattleSettings settings;

  /// Its seeded random (stack decision 1).
  final XorshiftRandom random;

  /// The money floor of its war's sections (SOC-10, ECO-13).
  final int minStartingMoney;

  /// The relic alerts its players have not received yet (decision 233).
  final PendingAlerts alerts;

  /// What each section learned of each event of its log (decisions 234,
  /// 237): the update stream records it, the snapshots keep it, and the
  /// players' battle log is cut by it (M7.18).
  final SectionsLearned learned;

  BattleState _state;
  Duration _time = Duration.zero;
  var _nextSeq = 1;

  BattleWorld? _world;

  /// Its own world: the shared map until it first changes (M5.14).
  BattleWorld get world => _world ??= BattleWorld(map);

  /// The command handler of this battle (Facade for every sender).
  late final CommandHandler orders = CommandHandler(this);

  /// Hears the entries the battle makes on its own, at their time (a
  /// waiting order carried out, a work done, an order of a server-managed
  /// unit's fire check): the host logs them (Observer, stack decision 7).
  void Function(LogEntry entry)? onEntry;

  /// The next sequence number of an accepted command (stack decision 8).
  int takeSeq() => _nextSeq++;
  final _timers = TimerQueue<BattleTimer>();
  final _waiting = <String, List<(Duration, RunOrder)>>{};
  var _fired = 0;

  /// The state at [time].
  BattleState get state => _state;

  /// The battle time reached: the time since it started.
  Duration get time => _time;

  /// The timers fired so far.
  int get timersFired => _fired;

  /// The timers waiting, in the order they fire.
  List<(Duration, BattleTimer)> get timers => _timers.pending;

  /// The AP of [unitId] at [time] (COMBAT-01, COMBAT-02).
  double apOf(String unitId) => _state.units[unitId]!.pool.apAt(_time);

  /// Makes the change [change] to the state, at [time].
  void change(BattleState Function(BattleState state) change) =>
      _state = change(_state);

  /// Admits [section] to [team] while the battle runs (SOC-30): its units
  /// start in storage as at the battle's start, with full AP and HP and base
  /// morale (UNIT-31).
  ///
  /// Throws an [ArgumentError] for an unknown unit type or weapon, a team the
  /// battle does not have, and a section or a unit that is in the battle
  /// already.
  void admit(SectionSetup section, {required String team}) {
    if (!_state.teams.containsKey(team)) {
      throw ArgumentError.value(team, 'team', 'is not in the battle');
    }
    _unique(_state.sections, section.id, 'section');
    final war = WarRules(battle: settings, morale: definitions.combat.morale);
    final evolution = Evolution(definitions.units.trees);
    final admitted = _sectionState(section, team, definitions);
    final units = <UnitState>[];
    for (final unit in section.units) {
      _unique(_state.units, unit.id, 'unit');
      units.add(
        _unitState(
          unit,
          section.id,
          definitions: definitions,
          war: war,
          evolution: evolution,
        ),
      );
    }
    change(
      (state) => [
        for (final unit in units) unit,
      ].fold(state.withSection(admitted), (next, unit) => next.withUnit(unit)),
    );
  }

  /// Schedules [timer] at the battle time [at].
  ///
  /// Throws an [ArgumentError] for a time before [time].
  void schedule(Duration at, BattleTimer timer) {
    if (at < _time) throw ArgumentError.value(at, 'at', 'is in the past');
    _schedule(at, timer);
  }

  void _schedule(Duration at, BattleTimer timer) {
    _timers.schedule(at, timer);
    if (timer case RunOrder(
      command: Command(order: UnitOrder(:final unitId)),
    )) {
      final waiting = _waiting[unitId] ??= [];
      final index = waiting.indexWhere((other) => other.$1 > at);
      waiting.insert(index < 0 ? waiting.length : index, (at, timer));
    }
  }

  void _unschedule(BattleTimer timer) {
    if (timer case RunOrder(
      command: Command(order: UnitOrder(:final unitId)),
    )) {
      final waiting = _waiting[unitId]!
        ..removeWhere((other) => identical(other.$2, timer));
      if (waiting.isEmpty) _waiting.remove(unitId);
    }
  }

  /// The orders of [unitId] that wait for its weapon (Q-CBT-41),
  /// with the battle time each runs, in the order they run.
  List<(Duration, RunOrder)> waitingOf(String unitId) =>
      switch (_waiting[unitId]) {
        final waiting? => List.unmodifiable(waiting),
        null => const [],
      };

  /// What a snapshot keeps of this battle now (Memento, stack decision 2):
  /// [Battle.restore] gives it back.
  BattleMemento save() => BattleMemento(
    battleId: id,
    mapId: map.id,
    settings: settings,
    seed: random.seed,
    randomState: random.state,
    minStartingMoney: minStartingMoney,
    state: _state,
    time: _time,
    nextSeq: _nextSeq,
    timers: _timers.pending,
    timersFired: _fired,
    alerts: alerts.pending,
    learned: learned,
  );

  /// Brings the battle to the battle time [to], firing the timers due on
  /// the way in their order.
  ///
  /// Throws an [ArgumentError] for a time before [time], and a
  /// [StateError] for a timer whose subject is gone.
  void advanceTo(Duration to) {
    if (to < _time) throw ArgumentError.value(to, 'to', 'is in the past');
    for (var due = _timers.popDue(to); due != null; due = _timers.popDue(to)) {
      final (at, timer) = due;
      _time = at;
      _unschedule(timer);
      _fire(timer);
      _fired++;
    }
    _time = to;
  }

  void _fire(BattleTimer timer) {
    final before = _state;
    final (command, events) = switch (timer) {
      SectionUnlocks(:final sectionId) => () {
        _state = _state.withSection(
          (_state.sections[sectionId] ??
                  (throw StateError('no section $sectionId to unlock')))
              .lockedTo(null),
        );
        return (null, const <BattleEvent>[]);
      }(),
      // A waiting order hears its own consequences in the handler.
      RunOrder(:final command) => (null, orders.handle(command).events),
      WorkEnds(:final unitId) => (
        null,
        orders.react(before, orders.finishWork(unitId)),
      ),
      RecallEnds(:final unitId) => (
        null,
        orders.react(before, orders.sections.finishRecall(unitId)),
      ),
      RelicArrives(:final relicId) => (
        null,
        orders.react(before, orders.relics.finishPush(relicId)),
      ),
      HoldEnds() => (null, orders.react(before, orders.relics.holdDue())),
      FlightEnds(:final unitId, :final flying) => (
        null,
        orders.finishFlight(unitId, flying: flying),
      ),
      ServerCheck(:final unitId) => orders.servers.check(unitId),
    };
    if (command != null || events.isNotEmpty) {
      onEntry?.call(LogEntry(at: _time, command: command, events: events));
    }
  }
}
