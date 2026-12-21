import 'package:battle_host/src/core/battle.dart';
import 'package:battle_host/src/core/battle_state.dart';
import 'package:battle_host/src/orders/order_chain.dart';
import 'package:battle_host/src/orders/refusal.dart';
import 'package:battle_host/src/orders/world.dart';
import 'package:battle_pathfinding/battle_pathfinding.dart';
import 'package:battle_protocol/battle_protocol.dart';
import 'package:battle_rules/battle_rules.dart';

/// {@template section_orders}
/// The orders of a section about its units and its money (M5 Issue 12):
/// storage, recall and deployment (HQ-31 to HQ-36, HQ-49), purchases
/// (ECO-04 to ECO-07, HQ-46), transfers (ECO-08 to ECO-11), tree nodes
/// (UNIT-18), prisoner offers (COMBAT-44) and the HQ manager's delegation
/// (HQ-05); and the commander's death applied to his section (UNIT-28,
/// UNIT-29).
///
/// A section's storage place, where its units are stored, deploy and
/// arrive, is its guild's camp on the field, or the team's HQ (HQ-27,
/// HQ-38, HQ-41).
/// {@endtemplate}
final class SectionOrders {
  /// {@macro section_orders}
  new({required this.battle, required this.world})
    : _storage = StorageRules(
        battle: battle.settings,
        morale: battle.definitions.combat.morale,
      ),
      _money = MoneyRules(battle.definitions.economy),
      _sharing = SharingRules(battle.definitions.economy.sharing),
      _levels = SectionLevel(battle.definitions.units.progression),
      _evolution = Evolution(battle.definitions.units.trees);

  /// The battle.
  final Battle battle;

  /// Its world geometry.
  final World world;

  final StorageRules _storage;
  final MoneyRules _money;
  final SharingRules _sharing;
  final SectionLevel _levels;
  final Evolution _evolution;

  BattleState get _state => battle.state;
  Duration get _now => battle.time;

  void _put(UnitState unit) => battle.change((state) => state.withUnit(unit));

  void _putSection(SectionState section) =>
      battle.change((state) => state.withSection(section));

  Position _positionOf(CellRef cell) {
    final point = world.pointOf(cell);
    return Position.metres(point.x, point.y, point.z);
  }

  String _teamOf(UnitState unit) => _state.teamOf(unit);

  // Storage places (HQ-27, HQ-38, HQ-41, HQ-46).

  /// The guild camp on the field of [section]'s guild; null when it has
  /// none there.
  UnitState? _campOf(SectionState section) {
    final guild = section.guildId;
    if (guild == null) return null;
    return _state.units.values
        .where(
          (unit) =>
              unit.type.storagePlace == StoragePlaceRule.guild &&
              unit.onField &&
              _state.sections[unit.sectionId]?.guildId == guild,
        )
        .firstOrNull;
  }

  /// The unit where [section] stores, deploys and receives its units, its
  /// storage place: its guild's camp, or the unit of its team that is the
  /// storage place of the sections without a guild, the HQ (HQ-03,
  /// HQ-27); null once its team's HQ is destroyed (HQ-18).
  UnitState? storagePlaceOf(SectionState section) {
    final camp = _campOf(section);
    return switch (_storage.placeOf(
      inGuild: section.guildId != null,
      guildHasCamp: camp != null,
    )) {
      StoragePlace.guildCamp => camp,
      StoragePlace.hq =>
        _state.units.values
            .where(
              (unit) =>
                  unit.isOwnedByTeam(section.team) &&
                  unit.type.storagePlace ==
                      StoragePlaceRule.sectionsWithoutGuild,
            )
            .firstOrNull,
    };
  }

  /// The cell of [section]'s storage place. Its team is out of the battle
  /// once its HQ is destroyed (HQ-18), so no order asks then.
  CellRef storageCellOf(SectionState section) => storagePlaceOf(section)!.cell!;

  /// The distance from [section]'s storage place to the nearest enemy unit
  /// on the field; null when there is none (HQ-36).
  double? _nearestEnemyM(SectionState section) {
    final place = storageCellOf(section);
    double? nearest;
    for (final unit in _state.units.values) {
      if (!unit.onField || _teamOf(unit) == section.team) continue;
      final metres = world.distanceM(place, unit.cell!);
      if (nearest == null || metres < nearest) nearest = metres;
    }
    return nearest;
  }

  /// Whether [section]'s commander is on the field, deployed or carried: no
  /// unit of it deploys and nothing is bought otherwise (decision 250).
  bool commanderOnField(SectionState section) => _state.units.values.any(
    (unit) =>
        unit.sectionId == section.id &&
        unit.type.life.leadsSection &&
        unit.onField,
  );

  /// Whether [section] has room for one more unit on the field: its units
  /// that count toward its cap, on the field and owned (UNIT-39, UNIT-40).
  bool hasRoom(SectionState section) {
    final own = _counted(section);
    return _levels.hasRoom(
      level: _levels.levelFor(section.xp),
      active: own.where((unit) => unit.onField).length,
      owned: own.length,
    );
  }

  /// Whether [section] may receive a unit of [type], bought or defecting to
  /// it: the type's buy level is not above the section's level, whatever
  /// level the unit has reached (UNIT-47, decision 268).
  bool mayReceive(SectionState section, UnitType type) =>
      _levels.mayReceive(type, level: _levels.levelFor(section.xp));

  /// Whether [section] has room on the field for one more unit under its
  /// cap: a stored unit deploys only then (UNIT-39, decision 252).
  bool hasRoomOnField(SectionState section) => _levels.hasRoomOnField(
    level: _levels.levelFor(section.xp),
    active: _counted(section).where((unit) => unit.onField).length,
  );

  /// [section]'s units that count toward its cap (UNIT-39, UNIT-40).
  List<UnitState> _counted(SectionState section) => [
    for (final unit in _state.units.values)
      if (unit.sectionId == section.id && unit.type.life.countsInSectionCap)
        unit,
  ];

  // Storage (HQ-31, HQ-32, HQ-49).

  /// [unit] stored at once, within the storage radius of its storage place
  /// (HQ-31); [recall] recalls it from anywhere (HQ-32).
  OrderPlan store(UnitState unit, {required bool recall}) {
    // A unit its team owns is never stored (HQ-03).
    final section = _state.sections[unit.sectionId];
    if (section == null) return refused(StoreRefusal.neverStored);
    final result = _storage.store(
      type: unit.type,
      location: unit.location,
      distanceM: world.distanceM(unit.cell!, storageCellOf(section)),
      carriesUnits: _state.units.values.any(
        (other) => switch (other.location) {
          Carried(:final transportId) => transportId == unit.id,
          _ => false,
        },
      ),
      now: _now,
    );
    return switch (result) {
      StoreRefused(:final reason) => refused(reason),
      StoredAtOnce() => PlanReady(() => [_stored(unit)]),
      // A store order does not turn into a recall.
      RecallStarted() when !recall => refused(HostRule.notAtStorage),
      RecallStarted(:final location) => PlanReady(() {
        _put(unit.copyWith(location: location));
        final doneAt = location.recallDoneAt!;
        battle.schedule(doneAt, RecallEnds(unit.id));
        return [RecallBegan(unitId: unit.id, storedAt: doneAt)];
      }),
    };
  }

  UnitStored _stored(UnitState unit) {
    _put(
      unit.copyWith(
        location: const Stored(),
        flying: false,
        clearCell: true,
        clearMove: true,
        clearWork: true,
        clearObservation: true,
      ),
    );
    return UnitStored(unitId: unit.id);
  }

  /// Ends the recall of [unitId] due now: it is stored, unless it died,
  /// was taken or was stored since (HQ-32).
  List<BattleEvent> finishRecall(String unitId) {
    final unit = _state.units[unitId];
    if (unit == null) return const [];
    return switch (unit.location) {
      OnField(:final recallDoneAt) when recallDoneAt == _now => [_stored(unit)],
      _ => const [],
    };
  }

  // Deployment (HQ-33 to HQ-36, HQ-39).

  /// [unit] deployed next to its storage place, for its AP (HQ-33).
  OrderPlan deploy(UnitState unit) {
    // A unit its team owns is never stored, so never deployed (HQ-01).
    final section = _state.sections[unit.sectionId];
    if (section == null) return refused(DeployRefusal.notStored);
    final result = _storage.deploy(
      location: unit.location,
      pool: unit.pool,
      now: _now,
      nearestEnemyM: _nearestEnemyM(section),
      lockedUntil: section.lockedUntil,
      commanderOnField: commanderOnField(section),
      hasRoom: !unit.type.life.countsInSectionCap || hasRoomOnField(section),
      isCommander: unit.type.life.leadsSection,
    );
    return switch (result) {
      DeployRefused(reason: DeployRefusal.notEnoughAp) => const PlanRefused(
        ApRefused(),
      ),
      DeployRefused(:final reason) => refused(reason),
      DeployStarts(:final at, :final pool) => planAt(at, _now, () {
        final place = storageCellOf(section);
        _put(
          unit.copyWith(location: const Deployed(), cell: place, pool: pool),
        );
        return [UnitDeployed(unitId: unit.id, at: _positionOf(place))];
      }),
    };
  }

  // Purchases (ECO-04 to ECO-07, HQ-42, HQ-46, COMBAT-27).

  /// [section] buys a unit of [typeId] as `unit-[seq]` (ECO-04, ECO-05). The
  /// test unit is sold only where the battle allows it (UNIT-44).
  OrderPlan buyUnit(SectionState section, String typeId, int seq) {
    final type = battle.definitions.units.unitTypes[typeId];
    if (type == null) return refused(HostRule.unknownType);
    if (type.id == testUnitId && !battle.settings.testUnits) {
      return refused(HostRule.testUnitsOff);
    }
    return _buy(section, type, seq);
  }

  /// [section]'s chief buys the guild camp as `unit-[seq]` (ECO-06, HQ-42).
  OrderPlan buyCamp(SectionState section, int seq) => _buy(
    section,
    battle.definitions.units.unitTypes.values.firstWhere(
      (type) => type.owner == UnitOwnership.guildChief,
    ),
    seq,
  );

  /// A bought unit's AP: `purchase.arrival_ap`, at most its `ap_max`; the
  /// test unit's, full (ECO-07, UNIT-44, decision 256).
  ApPool _arrivalPool(UnitType type) {
    final recoveryDelayS = battle.settings.ap.recoveryDelayS;
    if (type.id == testUnitId) {
      return ApPool.full(
        max: type.stats.apMax,
        recoveryDelayS: recoveryDelayS,
        at: _now,
      );
    }
    return ApPool.arriving(
      max: type.stats.apMax,
      recoveryDelayS: recoveryDelayS,
      ap: battle.settings.purchase.arrivalAp,
      at: _now,
    );
  }

  OrderPlan _buy(SectionState section, UnitType type, int seq) {
    final guild = section.guildId;
    final result = _money.buyUnit(
      type: type,
      money: section.money,
      hasRoom: hasRoom(section),
      levelReached: mayReceive(section, type),
      locked: _storage.isLocked(lockedUntil: section.lockedUntil, now: _now),
      arrivalBlocked: _storage.blocks(_nearestEnemyM(section)),
      commanderOnField: commanderOnField(section),
      guildChief: section.guildChief,
      guildHasCamp:
          guild != null &&
          _state.units.values.any(
            (unit) =>
                unit.type.storagePlace == StoragePlaceRule.guild &&
                _state.sections[unit.sectionId]?.guildId == guild,
          ),
    );
    return switch (result) {
      PurchaseRefused(:final reason) => refused(reason),
      Bought(:final price, :final moneyLeft) => PlanReady(() {
        final id = 'unit-$seq';
        final place = storageCellOf(section);
        _putSection(section.withWallet(money: moneyLeft));
        _put(
          UnitState(
            id: id,
            owner: SectionOwner(section.id),
            type: type,
            tree: SkillTree(),
            xp: const UnitXp(),
            location: const Deployed(),
            pool: _arrivalPool(type),
            health: Health.full(type.stats.hp),
            morale: battle.definitions.combat.morale.base,
            weapon: WeaponState.forNewUnit(type, battle.definitions.combat),
            cell: place,
          ),
        );
        return [
          UnitPurchased(
            sectionId: section.id,
            unitId: id,
            unitType: type.id,
            price: price,
          ),
          UnitDeployed(unitId: id, at: _positionOf(place)),
        ];
      }),
    };
  }

  /// [section] buys [weaponId] for its storage (COMBAT-27, decision 151).
  OrderPlan buyWeapon(SectionState section, String weaponId) {
    final weapon = battle.definitions.combat.weaponTypes[weaponId];
    if (weapon == null) return refused(HostRule.unknownType);
    return switch (_money.buyWeapon(weapon: weapon, money: section.money)) {
      PurchaseRefused(:final reason) => refused(reason),
      Bought(:final price, :final moneyLeft) => PlanReady(() {
        _putSection(
          section
              .withWallet(money: moneyLeft)
              .withWeapons(section.storedWeapons.added(weaponId)),
        );
        return [
          WeaponPurchased(
            sectionId: section.id,
            weapon: weaponId,
            price: price,
          ),
        ];
      }),
    };
  }

  // Transfers and sharing (ECO-08 to ECO-11, ECO-19, ECO-23 to ECO-25).

  /// How far apart the commanders of [one] and [other] stand, in metres;
  /// null when either is off the field or they stand on different surfaces
  /// (decision 270).
  double? commandersApartM(SectionState one, SectionState other) {
    final a = _commanderOnField(one)?.cell;
    final b = _commanderOnField(other)?.cell;
    if (a == null || b == null || a.surface != b.surface) return null;
    return world.distanceM(a, b);
  }

  UnitState? _commanderOnField(SectionState section) => _state.units.values
      .where(
        (unit) =>
            unit.sectionId == section.id &&
            unit.type.life.leadsSection &&
            unit.onField,
      )
      .firstOrNull;

  bool _carriesUnits(UnitState unit) => _state.units.values.any(
    (other) => switch (other.location) {
      Carried(:final transportId) => transportId == unit.id,
      _ => false,
    },
  );

  /// The level of [unit], from the XP it has earned (UNIT-48).
  int levelOf(UnitState unit) => _levels.unitLevel(unit.xp.earned);

  /// [from]'s commander sends its unit [unitId] to [toSectionId]'s, within
  /// reach (ECO-23 to ECO-25, decision 270). The unit changes section where
  /// it stands, stored or on the field; its move, work and observation end.
  /// The sender pays `unit_fee_per_level` per level of the unit, destroyed.
  OrderPlan sendUnit(SectionState from, String unitId, String toSectionId) {
    final to = _state.sections[toSectionId];
    if (to == null) return refused(HostRule.unknownSection);
    if (to.id == from.id) return refused(HostRule.toItself);
    if (to.team != from.team) return refused(TransferRefusal.otherTeam);
    final unit = _state.units[unitId];
    if (unit == null) {
      return refused(RightProblem.unknownUnit);
    }
    if (unit.sectionId != from.id) {
      return refused(RightProblem.notYourUnit);
    }
    final location = unit.location;
    final stored = location is Stored;
    final counted = _counted(to);
    final result = _sharing.sendUnit(
      sendable:
          _sharing.typeSendable(unit.type) &&
          (stored || location is Deployed) &&
          !_carriesUnits(unit),
      withinReach: _sharing.withinReach(commandersApartM(from, to)),
      levelReached: mayReceive(to, unit.type),
      receiverHasRoom: stored
          ? _levels.hasStorageRoom(
              level: _levels.levelFor(to.xp),
              owned: counted.length,
            )
          : hasRoom(to),
      level: levelOf(unit),
      money: from.money,
    );
    return switch (result) {
      SendRefused(:final reason) => refused(reason),
      SendAccepted(:final fee, :final moneyLeft) => PlanReady(() {
        _putSection(from.withWallet(money: moneyLeft));
        _put(
          unit.copyWith(
            owner: SectionOwner(to.id),
            clearMove: true,
            clearWork: true,
            clearObservation: true,
          ),
        );
        return [
          UnitSent(
            unitId: unit.id,
            fromSectionId: from.id,
            toSectionId: to.id,
            fee: fee,
          ),
        ];
      }),
    };
  }

  /// [from] sends [amount] w€ to [toSectionId], their commanders within
  /// reach (ECO-08, decision 270).
  OrderPlan transfer(SectionState from, String toSectionId, int amount) {
    final to = _state.sections[toSectionId];
    if (to == null) return refused(HostRule.unknownSection);
    if (to.id == from.id) return refused(HostRule.toItself);
    final result = _money.transfer(
      amount: amount,
      senderMoney: from.money,
      sameTeam: to.team == from.team,
      sameGuild: from.guildId != null && from.guildId == to.guildId,
      withinReach: _sharing.withinReach(commandersApartM(from, to)),
    );
    return switch (result) {
      TransferRefused(:final reason) => refused(reason),
      Transferred(:final received, :final fee) => PlanReady(() {
        _putSection(from.withWallet(money: from.money - amount));
        _putSection(to.withWallet(money: to.money + received));
        return [
          MoneyTransferred(
            fromSectionId: from.id,
            toSectionId: to.id,
            received: received,
            fee: fee,
          ),
        ];
      }),
    };
  }

  // Tree nodes (UNIT-18 to UNIT-23).

  /// [unit] buys step [step] of [statKey] with its own unspent XP.
  OrderPlan buyNode(UnitState unit, String statKey, int step) {
    if (unit.location is Prisoner) return refused(HostRule.isPrisoner);
    final stat = EvolvableStat.values
        .where((stat) => stat.key == statKey)
        .firstOrNull;
    if (stat == null) return refused(HostRule.unknownType);
    final base = battle.definitions.units.unitTypes[unit.type.id]!;
    final result = _evolution.buy(
      type: base,
      tree: unit.tree,
      stat: stat,
      step: step,
      unspentXp: unit.xp.unspent,
    );
    return switch (result) {
      NodeRefused(:final reason) => refused(reason),
      NodeBought(:final tree, :final xpLeft) => PlanReady(() {
        final type = _evolution.evolve(base, tree);
        _put(
          unit.copyWith(
            type: type,
            tree: tree,
            xp: unit.xp.spent(unit.xp.unspent - xpLeft),
            health: Health(current: unit.health.current, max: type.stats.hp),
          ),
        );
        return [NodePurchased(unitId: unit.id, stat: statKey, step: step)];
      }),
    };
  }

  // Prisoner offers (COMBAT-44).

  /// [captor] posts [offer], as the offer [seq].
  OrderPlan offer(SectionState captor, PrisonerOffer offer, int seq) {
    final owner = _state.sections[offer.ownerSectionId];
    if (owner == null) return refused(HostRule.unknownSection);
    if (owner.id == captor.id) return refused(HostRule.toItself);
    return PlanReady(() {
      battle.change((state) => state.withOffer(seq, offer));
      return [
        OfferPosted(
          offerId: seq,
          captorSectionId: captor.id,
          ownerSectionId: owner.id,
          released: offer.released,
          wanted: switch (offer) {
            ExchangeOffer(:final wanted) => wanted,
            RansomOffer() => const [],
          },
          price: switch (offer) {
            ExchangeOffer() => 0,
            RansomOffer(:final price) => price,
          },
        ),
      ];
    });
  }

  /// [owner] answers the offer [offerId]: accepts it or [refuse]s it.
  OrderPlan answer(SectionState owner, int offerId, {required bool refuse}) {
    final offer = _state.offers[offerId];
    if (offer == null) return refused(HostRule.unknownOffer);
    if (offer.ownerSectionId != owner.id) {
      return refused(HostRule.notYourOffer);
    }
    if (refuse) {
      return PlanReady(() {
        battle.change((state) => state.withoutOffer(offerId));
        return [OfferRefused(offerId: offerId)];
      });
    }
    final result = offer.accept(
      captorPrisoners: _state.prisonersOf(offer.captorSectionId),
      ownerPrisoners: _state.prisonersOf(owner.id),
      ownerMoney: owner.money,
    );
    return switch (result) {
      DealRefused(:final reason) => refused(reason),
      DealDone(:final ransom) => PlanReady(() {
        final captor = _state.sections[offer.captorSectionId]!;
        _putSection(owner.withWallet(money: owner.money - ransom));
        _putSection(captor.withWallet(money: captor.money + ransom));
        battle.change((state) => state.withoutOffer(offerId));
        final released = [
          ...offer.released,
          if (offer case ExchangeOffer(:final wanted)) ...wanted,
        ];
        return [
          OfferAccepted(offerId: offerId),
          for (final id in released) _stored(_state.units[id]!),
        ];
      }),
    };
  }

  // The HQ manager's delegation (HQ-05).

  /// The manager of [section]'s team hands the role to [accountId].
  OrderPlan delegate(SectionState section, String sender, String accountId) {
    final team = _state.teams[section.team]!;
    final manager = team.managerAccountId;
    final result = manager == null
        ? const DelegationRefused(DelegationRefusal.notManager)
        : HqManager(manager).delegate(
            by: sender,
            to: accountId,
            teamPlayers: {
              for (final other in _state.sections.values)
                if (other.team == team.id) other.accountId,
            },
          );
    return switch (result) {
      DelegationRefused(:final reason) => refused(reason),
      Delegated(manager: HqManager(:final playerId)) => PlanReady(() {
        battle.change((state) => state.withTeam(team.withManager(playerId)));
        return [ManagerChanged(team: team.id, accountId: playerId)];
      }),
    };
  }

  /// The manager of [section]'s team hands the role to the player of the
  /// section [sectionId], another section of the team (HQ-51).
  OrderPlan transferHq(SectionState section, String sender, String sectionId) =>
      delegate(section, sender, _state.sections[sectionId]?.accountId ?? '');

  // The commander's death (UNIT-28, UNIT-29, ECO-13).

  /// [commander] killed now: he resurrects in storage with his losses and
  /// his type's default weapon, loaded (decision 253), and his section's
  /// units on the field are stored with theirs; other sections' units his
  /// transports carry are set down (decision 206). The section's money gets
  /// its floor (ECO-13). There is no lock (decision 125).
  List<BattleEvent> commanderDied(UnitState commander) {
    final back = _storage.resurrect(
      commander: commander.type,
      pool: commander.pool,
      morale: commander.morale,
      xp: commander.xp,
      at: _now,
    );
    final events = <BattleEvent>[_stored(commander)];
    _put(
      _state.units[commander.id]!.copyWith(
        pool: back.condition.pool,
        morale: back.condition.morale,
        health: back.health,
        xp: back.xp,
        weapon: WeaponState.forNewUnit(
          commander.type,
          battle.definitions.combat,
        ),
      ),
    );
    final section = commander.sectionId;
    // Where its transports stood, for the passengers set down.
    final stood = <String, CellRef>{};
    for (final unit in _state.units.values.toList()) {
      if (unit.sectionId != section || unit.id == commander.id) continue;
      if (!unit.onField || !unit.type.life.storable) continue;
      stood[unit.id] = unit.cell!;
      final condition = _storage.atCommanderDeath(
        type: unit.type,
        location: unit.location,
        pool: unit.pool,
        morale: unit.morale,
        at: _now,
      );
      events.add(_stored(unit));
      _put(
        _state.units[unit.id]!.copyWith(
          pool: condition.pool,
          morale: condition.morale,
        ),
      );
    }
    // Decision 206: other sections' passengers are set down where their
    // transport stood.
    for (final unit in _state.units.values.toList()) {
      if (unit.location case final Carried carried
          when stood.containsKey(carried.transportId)) {
        final cell = stood[carried.transportId]!;
        _put(unit.copyWith(location: carried.setDown(), cell: cell));
        events.add(Disembarked(unitId: unit.id, at: _positionOf(cell)));
      }
    }
    final wallet = _state.sections[section!]!;
    _putSection(
      wallet.withWallet(
        money: _money.afterCommanderDeath(
          wallet.money,
          warMinStartingMoney: battle.minStartingMoney,
        ),
      ),
    );
    return events;
  }
}
