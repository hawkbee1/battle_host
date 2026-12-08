import 'dart:async';

import 'package:battle_host/src/core/battle.dart';
import 'package:battle_host/src/core/battle_setup.dart';
import 'package:battle_host/src/core/journal.dart';
import 'package:battle_host/src/core/replay.dart';
import 'package:battle_host/src/core/shared_map.dart';
import 'package:battle_host/src/core/snapshot_codec.dart';
import 'package:battle_host/src/orders/command_handler.dart';
import 'package:battle_host/src/orders/command_sinks.dart';
import 'package:battle_host/src/orders/rate_limit.dart';
import 'package:battle_host/src/ports/clock.dart';
import 'package:battle_host/src/ports/error_reporter.dart';
import 'package:battle_host/src/ports/log_sink.dart';
import 'package:battle_host/src/ports/snapshot_store.dart';
import 'package:battle_host/src/ports/write_ahead_log.dart';
import 'package:battle_host/src/stream/update_stream.dart';
import 'package:battle_protocol/battle_protocol.dart';
import 'package:battle_rules/battle_rules.dart';
import 'package:battle_stats/battle_stats.dart' show BattleLog, LogLine;

/// {@template simulation_host}
/// One host process (stack decision 1): several battles, each started from
/// a setup, on maps loaded once and shared ([maps]), with the shared
/// [definitions] of `plan/data`. Time comes from the injected [clock];
/// errors go to the [reporter] (stack decision 6).
///
/// Every battle's log goes to the write-ahead log [wal], then in batches
/// to the [logs], with a snapshot in the [snapshots] every 5 minutes
/// (stack decision 2, `Journal`); a stopped battle is [recover]ed from
/// them. The stores are in memory unless given.
/// {@endtemplate}
final class SimulationHost {
  /// {@macro simulation_host}
  new({
    required this.clock,
    required this.maps,
    required this.definitions,
    required this.reporter,
    WriteAheadLog? wal,
    LogSink? logs,
    SnapshotStore? snapshots,
    RateLimit? rateLimit,
  }) : wal = wal ?? MemoryWriteAheadLog(),
       logs = logs ?? MemoryLogSink(),
       snapshots = snapshots ?? MemorySnapshotStore(),
       rateLimit = rateLimit ?? RateLimit();

  /// The wall clock.
  final Clock clock;

  /// The maps of this process.
  final MapLibrary maps;

  /// The shared definitions.
  final GameData definitions;

  /// Where errors go.
  final ErrorReporter reporter;

  /// The local write-ahead log of every battle.
  final WriteAheadLog wal;

  /// Where the battle logs are uploaded.
  final LogSink logs;

  /// Where the battle snapshots go.
  final SnapshotStore snapshots;

  /// The rate limit of every sender.
  final RateLimit rateLimit;

  late final _journal = Journal(
    wal: wal,
    logs: logs,
    snapshots: snapshots,
    reporter: reporter,
    beforeSnapshot: (id) => _streams[id]?.flush(),
  );

  final _commands = <String, CommandSink>{};
  final _streams = <String, UpdateStream>{};

  final _battles = <String, Battle>{};
  final _startedAt = <String, DateTime>{};
  final _failed = <String>{};

  /// The battles running.
  Iterable<Battle> get battles => _battles.values;

  /// The battles stopped by an error.
  Set<String> get failed => Set.unmodifiable(_failed);

  /// The battle [battleId], when it runs.
  Battle? operator [](String battleId) => _battles[battleId];

  /// Starts the battle of [setup] now, on its map: its log starts with the
  /// battle's start, its wall time, and every section with its units, which
  /// the statistics and the players' battle log read (decisions 83, 143),
  /// then its first snapshot is taken.
  ///
  /// Throws an [ArgumentError] for a battle ID already in use, also by a
  /// battle stopped by an error (it is [recover]ed, not started again),
  /// the errors of [Battle.start], and those of the write-ahead log: a
  /// battle whose start is not written does not start.
  Battle start(BattleSetup setup) {
    _checkFree(setup.battleId);
    if (_failed.contains(setup.battleId)) {
      throw ArgumentError.value(setup.battleId, 'battleId', 'is stopped');
    }
    final battle = Battle.start(
      setup: setup,
      map: maps.load(setup.mapId),
      definitions: definitions,
    );
    final now = clock.now();
    _run(battle, startedAt: now);
    try {
      final start = LogEntry(
        at: Duration.zero,
        events: [
          BattleStarted(
            battleId: battle.id,
            mapId: battle.map.id,
            seed: battle.random.seed,
          ),
          BattleStartTime(startedAt: now.toUtc()),
          for (final section in battle.state.sections.values)
            SectionJoined(
              sectionId: section.id,
              accountId: section.accountId,
              team: section.team,
              units: [
                for (final unit in battle.state.units.values)
                  if (unit.sectionId == section.id)
                    JoinedUnit(unitId: unit.id, unitType: unit.type.id),
              ],
            ),
        ],
      );
      _streams[battle.id]!.hear(start, position: 0);
      _journal.open(battle, startedAt: now, now: now, start: start);
    } on Object {
      _battles.remove(battle.id);
      _commands.remove(battle.id);
      _streams.remove(battle.id);
      _journal.close(battle.id);
      rethrow;
    }
    return battle;
  }

  /// Restores the battle [battleId], which stopped with its host or by an
  /// error (stack decision 2): its latest snapshot, then the batches of its
  /// log uploaded after it and its write-ahead log beyond them, replayed.
  /// The entries not uploaded yet wait for the next upload. It is then
  /// brought to the clock's time: the time it spent stopped counts
  /// (decision 222).
  ///
  /// Throws an [ArgumentError] for a battle that runs; a [StateError] for
  /// a battle with no snapshot, a write-ahead log that starts after the
  /// uploaded log ends, or a replay that diverges from the log; and the
  /// errors of [decodeSnapshot] and [Battle.restore].
  Future<Battle> recover(String battleId) async {
    _checkFree(battleId);
    final snapshot =
        await snapshots.latest(battleId) ??
        (throw StateError('$battleId has no snapshot'));
    final uploaded = await logs.read(battleId, from: snapshot.position);
    final (:memento, :startedAt) = decodeSnapshot(
      snapshot.data,
      definitions: definitions,
    );
    final battle = Battle.restore(
      memento,
      map: maps.load(memento.mapId),
      definitions: definitions,
    );
    final uploadedTo = snapshot.position + uploaded.length;
    final held = wal.read(battleId);
    if (held.from > uploadedTo) {
      throw StateError(
        'the write-ahead log of $battleId starts at ${held.from}, after the '
        'end of its uploaded log at $uploadedTo',
      );
    }
    final unsent = held.entries.sublist(
      (uploadedTo - held.from).clamp(0, held.entries.length),
    );
    final replayed = [...uploaded, ...unsent];
    // What each section learned of the replayed entries is recorded again,
    // each at its time, by the visibility of the update stream (M7.18).
    battle.learned.forgetFrom(snapshot.position);
    final stream = UpdateStream(battle);
    replay(
      battle,
      replayed,
      from: snapshot.position,
      onReplayed: (position, entry) => stream
        ..hear(entry, position: position)
        ..flush(),
    );
    // The alerts of the replayed entries: nobody is connected yet.
    for (final entry in replayed) {
      battle.alerts.hear(entry, battle.state);
    }
    _checkFree(battleId);
    _failed.remove(battleId);
    _run(battle, startedAt: startedAt, stream: stream);
    _journal.open(
      battle,
      startedAt: startedAt,
      now: clock.now(),
      from: uploadedTo,
      unsent: unsent,
      snapshotAt: snapshot.position,
    );
    _advance(battleId, battle, clock.now());
    return battle;
  }

  /// Submits [command] to the battle [battleId] from a sender signed in as
  /// [origin], at the clock's time: the one entry of every sender (Facade,
  /// AI-03, AI-09). It returns, and the command is acknowledged, only once
  /// its entry is on disk (stack decision 2).
  ///
  /// Throws an [ArgumentError] for a battle that does not run. A failure to
  /// write the log stops the battle, which is reported, and is rethrown:
  /// the command is not acknowledged.
  HandledOrder submit(
    String battleId,
    Command command, {
    required Origin origin,
  }) {
    final battle =
        _battles[battleId] ??
        (throw ArgumentError.value(battleId, 'battleId', 'does not run'));
    _advance(battleId, battle, clock.now());
    final commands =
        _commands[battleId] ??
        (throw StateError('battle $battleId failed while it caught up'));
    final HandledOrder handled;
    try {
      handled = commands.submit(command, origin: origin);
    } on Object catch (error, stackTrace) {
      _fail(battleId, error, stackTrace);
      rethrow;
    }
    if (handled.refusal == null) _streams[battleId]?.flush();
    return handled;
  }

  /// Subscribes [subscriber] to the section [sectionId] of the battle
  /// [battleId]: it gets the section's whole view, the alerts its player
  /// has not received, then its updates after each tick and each accepted
  /// order (M6 Issue 4).
  ///
  /// Throws an [ArgumentError] for a battle that does not run or a section
  /// not in it.
  void subscribe(
    String battleId,
    String sectionId,
    SectionSubscriber subscriber,
  ) => _streamOf(battleId).subscribe(sectionId, subscriber);

  /// Stops sending the battle [battleId] to [subscriber].
  void unsubscribe(String battleId, SectionSubscriber subscriber) =>
      _streams[battleId]?.unsubscribe(subscriber);

  UpdateStream _streamOf(String battleId) =>
      _streams[battleId] ??
      (throw ArgumentError.value(battleId, 'battleId', 'does not run'));

  /// The host's tick: brings every battle to the clock's time, then uploads
  /// the log batches and takes the snapshots due (stack decision 2), then,
  /// when [see], brings every battle's fog of war up to date ([see]). A
  /// battle that fails is reported and stopped; the others go on.
  void advance({bool see = true}) {
    final now = clock.now();
    for (final MapEntry(key: id, value: battle) in _battles.entries.toList()) {
      _advance(id, battle, now);
    }
    _journal.tick(now);
    if (see) this.see();
  }

  /// Brings every battle's visible sets to its state, then sends each
  /// subscribed section what changed for it: once per tick (M6 Issues 3
  /// and 4). A battle that fails is reported and stopped.
  void see() {
    for (final MapEntry(key: id, value: battle) in _battles.entries.toList()) {
      _guard(id, () {
        battle.orders.fog.sync();
        _streams[id]!.flush();
      });
    }
  }

  /// The whole log of the battle [battleId] so far: its uploaded batches,
  /// then what its write-ahead log holds beyond them.
  ///
  /// Throws an [ArgumentError] for a battle that does not run.
  Future<List<LogEntry>> logOf(String battleId) async {
    _streamOf(battleId);
    final uploaded = await logs.read(battleId);
    final held = wal.read(battleId);
    return [
      ...uploaded,
      ...held.entries.skip(
        (uploaded.length - held.from).clamp(0, held.entries.length),
      ),
    ];
  }

  /// The whole log of the battle [battleId], with every event of every
  /// section, in lines whose player is the section's account (decision
  /// 249): what players read once the battle has ended.
  ///
  /// Throws an [ArgumentError] for a battle that does not run.
  Future<List<LogLine>> wholeLog(String battleId) async {
    final entries = await logOf(battleId);
    return [
      for (final row in (BattleLog()..addAll(entries)).rows)
        LogLine.fromRow(row),
    ];
  }

  /// The log of [sectionId] in the battle [battleId] so far, cut to what the
  /// section learned (decisions 234, 237), in lines whose player is the
  /// section's account: what its players read during the battle.
  ///
  /// Throws an [ArgumentError] for a battle that does not run.
  Future<List<LogLine>> sectionLog(String battleId, String sectionId) async {
    final entries = await logOf(battleId);
    final battle = _battles[battleId]!;
    _streamOf(battleId).flush();
    return [
      for (final row in (BattleLog.section(
        sectionId,
        battle.learned,
      )..addAll(entries)).rows)
        LogLine.fromRow(row),
    ];
  }

  /// Takes a snapshot of the battle [battleId] now: before a planned stop,
  /// or once a battle is set up. It is kept once its log is uploaded.
  ///
  /// Throws an [ArgumentError] for a battle that does not run.
  void snapshot(String battleId) => _journal.snapshot(battleId);

  /// Completes once every upload and snapshot under way is done: before
  /// the process stops.
  Future<void> settle() => _journal.settle();

  /// Whether every entry of the battle [battleId] and its latest snapshot
  /// are uploaded, so that another host recovers it whole (M6 Issue 6).
  ///
  /// Throws an [ArgumentError] for a battle that does not run.
  bool saved(String battleId) => _journal.saved(battleId);

  /// Stops running the battle [battleId], without failing it: another
  /// host runs it now (M6 Issue 6). What waits for upload stays in the
  /// write-ahead log only, and nothing more of it is uploaded from here.
  /// Its subscribers get nothing more; the endpoints close their sockets
  /// at their next tick, and their clients find its new host.
  void release(String battleId) {
    _battles.remove(battleId);
    _startedAt.remove(battleId);
    _commands.remove(battleId);
    _streams.remove(battleId);
    _journal.close(battleId);
  }

  void _checkFree(String battleId) {
    if (_battles.containsKey(battleId)) {
      throw ArgumentError.value(battleId, 'battleId', 'already runs');
    }
  }

  void _run(
    Battle battle, {
    required DateTime startedAt,
    UpdateStream? stream,
  }) {
    _battles[battle.id] = battle;
    _startedAt[battle.id] = startedAt;
    final updates = _streams[battle.id] = stream ?? UpdateStream(battle);
    _commands[battle.id] = RateLimitedCommands(
      inner: BattleCommands(
        battle: battle,
        record: (entry) {
          final position = _journal.position(battle.id);
          _journal.append(battle.id, entry);
          updates.hear(entry, position: position);
        },
      ),
      limit: rateLimit,
      clock: clock,
    );
  }

  void _advance(String id, Battle battle, DateTime now) =>
      _guard(id, () => battle.advanceTo(now.difference(_startedAt[id]!)));

  void _guard(String id, void Function() work) {
    try {
      work();
    } on Object catch (error, stackTrace) {
      _fail(id, error, stackTrace);
    }
  }

  void _fail(String id, Object error, StackTrace stackTrace) {
    _battles.remove(id);
    _commands.remove(id);
    _streams.remove(id);
    _journal.close(id);
    _failed.add(id);
    unawaited(reporter.report(error, stackTrace, battleId: id));
  }
}
