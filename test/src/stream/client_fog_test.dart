import 'package:battle_client/battle_client.dart';
import 'package:battle_host/battle_host.dart';
import 'package:battle_pathfinding/battle_pathfinding.dart' show CellRef;
import 'package:battle_rules/battle_rules.dart' show Vision;
import 'package:test/test.dart';

import '../../helpers/fixtures.dart';
import '../../helpers/plain.dart';
import '../../helpers/scripted_battle.dart';
import '../../helpers/view_holder.dart';

/// The ground [holder]'s section lights, as the client computes it from what
/// the host sent: `battle_client`'s [HeldView] of the messages, and
/// [GroundSight] on the map as built with the delta layer the host sent, from
/// each own unit's position, sight range and the weather (M7 Issue 9), and
/// from its team's HQ (HQ-52, decision 264). Cell indices `y × width + x`.
Set<int> _clientLit(Battle battle, ViewHolder holder) {
  final definitions = battle.definitions;
  final view = HeldView();
  holder.received.forEach(view.apply);
  final sight = GroundSight(
    map: battle.map.host.navigation,
    terrain: definitions.terrain,
  ).withWorld(view.world);
  final lit = <int>{};
  for (final unit in view.units.values) {
    final private = unit.private;
    final position = unit.position;
    if (private == null || position == null) continue;
    lit.addAll(
      sight.seenFrom(
        from: sight.cellAt(position)!,
        flying: unit.flying,
        heightM: definitions.units.unitTypes[unit.unitType]!.hitBox.height,
        rangeM: private.sightRangeM,
        weather: view.weather!,
      ),
    );
  }
  final hq = definitions.battle.hq;
  // Its own team's HQ is the one whose AP it is told (HqView.ap).
  final own = view.hqs.values.where((hq) => hq.ap != null).firstOrNull;
  if (own != null) {
    lit.addAll(
      sight.seenFrom(
        from: sight.cellAt(own.position)!,
        flying: false,
        heightM: hq.hitBox.height,
        rangeM: hq.sightM,
        weather: battle.state.weather,
      ),
    );
  }
  return lit;
}

/// The ground the HQ of [team] sees, by the host's own lines and vision
/// rules (`World.sightLine`, `Vision.sees`), as the fog sees from it: from
/// the top of its hit volume to a soldier standing on each cell (decision
/// 246), `hq.sight_m` far (HQ-52).
Set<int> _hostHqLit(Battle battle, String team) {
  final navigation = battle.map.host.navigation;
  final vision = Vision(planData.terrain);
  final hq = battle.settings.hq;
  final at = battle.state.teams[team]!.hq.cell;
  return {
    for (var y = 0; y < navigation.depth; y++)
      for (var x = 0; x < navigation.width; x++)
        if (vision.sees(
          visionRange: hq.sightM,
          observeBonusM: 0,
          weather: battle.state.weather,
          line: battle.orders.world.sightLine(
            at,
            CellRef(x, y),
            fromHeightM: hq.hitBox.height,
            toHeightM: vision.terrain.vision.groundTargetHeightM,
          ),
        ))
          y * navigation.width + x,
  };
}

/// The ground [sectionId]'s own units see, by the host's own fog: what
/// `FogOfWar.seesGround` says of each cell (COMBAT-12), and what its team's
/// HQ sees (HQ-52, decision 264).
Set<int> _hostLit(Battle battle, String sectionId) {
  final navigation = battle.map.host.navigation;
  final lit = <int>{};
  for (final unit in battle.state.units.values) {
    if (unit.sectionId != sectionId || !unit.onField) continue;
    for (var y = 0; y < navigation.depth; y++) {
      for (var x = 0; x < navigation.width; x++) {
        if (battle.orders.fog.seesGround(unit, CellRef(x, y))) {
          lit.add(y * navigation.width + x);
        }
      }
    }
  }
  final team = battle.state.sections[sectionId]!.team;
  if (!battle.state.teams[team]!.eliminated) {
    lit.addAll(_hostHqLit(battle, team));
  }
  return lit;
}

BattleState _inWeather(BattleState state, String weather) => BattleState(
  victory: state.victory,
  units: state.units,
  sections: state.sections,
  teams: state.teams,
  relics: state.relics,
  delta: state.delta,
  offers: state.offers,
  dropped: state.dropped,
  weather: weather,
);

void main() {
  group('M7.9 the client lit cells equal the host visible set', () {
    for (final weather in ['clear', 'fog']) {
      test('M7.9 MAP-27 MAP-29 on the scripted battle of M5.15 in $weather '
          'weather, own units sight only, both sides, at every step', () async {
        final s = ScriptedHost.alone();
        await s.begin();
        s.battle.change((state) => _inWeather(state, weather));
        final holders = {
          for (final id in ['s-1', 's-2']) id: ViewHolder(),
        };
        for (final MapEntry(:key, :value) in holders.entries) {
          s.host.subscribe('b-1', key, value);
        }

        var compared = 0;
        var lit = 0;
        var dark = 0;
        for (final step in script) {
          step(s);
          for (final MapEntry(:key, :value) in holders.entries) {
            final host = _hostLit(s.battle, key);
            final client = _clientLit(s.battle, value);
            expect(
              client,
              equals(host),
              reason:
                  '$key at step ${script.indexOf(step)}: client only '
                  '${client.difference(host)}, host only '
                  '${host.difference(client)}',
            );
            compared++;
            lit += host.length;
            final cells =
                s.battle.map.host.navigation.width *
                s.battle.map.host.navigation.depth;
            dark += cells - host.length;
          }
        }

        // The comparison is not trivial: the delta layer changed, some
        // ground is lit and, in fog, some is dark.
        expect(s.battle.state.delta.built, isNotEmpty);
        expect(compared, equals(script.length * 2));
        expect(lit, greaterThan(0));
        if (weather == 'fog') expect(dark, greaterThan(0));
      });
    }

    for (final weather in planData.battle.weather.states) {
      test('HQ-52 decision 264 the HQ lights the ground of every section of '
          'its team by the ridge, in $weather weather', () {
        final f = FogFixture()..weather(weather);
        f.battle.change(
          (state) => state.withTeam(
            state.teams['team-1']!.withHq(
              HqState(
                cell: const CellRef(48, 15),
                health: state.teams['team-1']!.hq.health,
                pool: state.teams['team-1']!.hq.pool,
              ),
            ),
          ),
        );
        final holders = {
          for (final id in ['s-1', 's-3']) id: ViewHolder(),
        };
        final stream = UpdateStream(f.battle);
        for (final MapEntry(:key, :value) in holders.entries) {
          stream.subscribe(key, value);
        }

        final fromHq = _hostHqLit(f.battle, 'team-1');
        expect(fromHq, isNotEmpty);
        for (final section in ['s-1', 's-3']) {
          expect(
            _clientLit(f.battle, holders[section]!),
            equals(_hostLit(f.battle, section)),
            reason: section,
          );
          expect(_clientLit(f.battle, holders[section]!), containsAll(fromHq));
        }
      });
    }

    for (final weather in planData.battle.weather.states) {
      test('M7.9 MAP-26 MAP-27 MAP-33 decision 235 on the plain with a wood, '
          'a ridge and a building, in $weather weather, for every unit '
          'type on the field', () {
        final f = FogFixture()..weather(weather);
        // Soldiers by the wood, on and behind the ridge, by the building;
        // a scout, a radio and a mortar besides.
        const places = {
          'soldier-1': CellRef(14, 5),
          'soldier-3': CellRef(49, 14),
          'soldier-2': CellRef(52, 14),
          'soldier-4': CellRef(59, 5),
          'scout-1': CellRef(20, 4),
          'radio-1': CellRef(40, 10),
          'mortar-1': CellRef(46, 12),
        };
        for (final MapEntry(key: id, value: cell) in places.entries) {
          if (f.battle.state.units.containsKey(id)) f.place(id, cell);
        }
        final holders = {
          for (final id in ['s-1', 's-2', 's-3']) id: ViewHolder(),
        };
        final stream = UpdateStream(f.battle);
        for (final MapEntry(:key, :value) in holders.entries) {
          stream.subscribe(key, value);
        }

        for (final MapEntry(:key, :value) in holders.entries) {
          final host = _hostLit(f.battle, key);
          expect(host, isNotEmpty, reason: key);
          expect(_clientLit(f.battle, value), equals(host), reason: key);
        }
      });
    }
  });
}
