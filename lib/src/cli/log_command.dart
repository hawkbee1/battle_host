import 'package:args/command_runner.dart';
import 'package:battle_host/src/adapters/appwrite_storage.dart';
import 'package:battle_host/src/ports/log_sink.dart';
import 'package:battle_protocol/battle_protocol.dart' hide Command;
import 'package:battle_stats/battle_stats.dart';
import 'package:dart_appwrite/dart_appwrite.dart';
import 'package:mason_logger/mason_logger.dart';

/// The log sink of the Appwrite project the [environment] names
/// (`APPWRITE_ENDPOINT`, `APPWRITE_PROJECT_ID`, `APPWRITE_API_KEY`); null
/// when one is missing.
LogSink? appwriteLogSinkFrom(Map<String, String> environment) {
  String? variable(String name) => switch (environment[name]) {
    final String value when value.isNotEmpty => value,
    _ => null,
  };
  final endpoint = variable('APPWRITE_ENDPOINT');
  final project = variable('APPWRITE_PROJECT_ID');
  final key = variable('APPWRITE_API_KEY');
  if (endpoint == null || project == null || key == null) return null;
  return AppwriteLogSink(
    Storage(
      Client()
        ..setEndpoint(endpoint)
        ..setProject(project)
        ..setKey(key),
    ),
  );
}

/// The columns of the log, in order.
const logColumns = [
  'datetime',
  'battle_time',
  'player',
  'section',
  'unit',
  'unit_type',
  'action',
  'result',
  'origin',
  'seq',
];

/// {@template log_command}
/// `battle_host log <battle>`: prints the log of a battle as players will
/// read it, one row per line, its columns ([logColumns]) separated by
/// tabs. For development: it reads the host's whole log with the server's
/// key, so it shows every event, unfiltered by what each section saw.
/// {@endtemplate}
final class LogCommand extends Command<int> {
  /// {@macro log_command}
  ///
  /// [logs] reads the logs; by default the Appwrite project of the
  /// [environment] ([appwriteLogSinkFrom]).
  new({
    required this._logger,
    required Map<String, String> environment,
    LogSink? logs,
  }) : _logs = logs ?? appwriteLogSinkFrom(environment);

  final Logger _logger;
  final LogSink? _logs;

  @override
  String get name => 'log';

  @override
  String get description =>
      "Prints a battle's log as players read it, with every event.";

  @override
  String get invocation => 'battle_host log <battle>';

  @override
  Future<int> run() async {
    final battleId = switch (argResults!.rest) {
      [final battleId] => battleId,
      _ => usageException('Give one battle ID.'),
    };
    final logs =
        _logs ??
        usageException(
          'APPWRITE_ENDPOINT, APPWRITE_PROJECT_ID and APPWRITE_API_KEY '
          'are required.',
        );
    final entries = await logs.read(battleId);
    if (entries.isEmpty) {
      _logger.err('No log for $battleId.');
      return ExitCode.noInput.code;
    }
    final log = BattleLog()..addAll(entries);
    _logger.info(logColumns.join('\t'));
    for (final row in log.rows) {
      _logger.info(logRowColumns(row).join('\t'));
    }
    return ExitCode.success.code;
  }
}

/// The columns of [row] in English, as [logColumns] names them.
List<String> logRowColumns(LogRow row) => [
  row.time?.toIso8601String() ?? '',
  _clock(row.at),
  row.accountId ?? '',
  row.sectionId ?? '',
  row.unitId ?? '',
  row.unitType ?? '',
  switch (row.order) {
    final Order order => _orderText(order),
    null => '',
  },
  row.events.map(_eventText).join('; '),
  row.origin?.name ?? '',
  '${row.seq ?? ''}',
];

String _orderText(Order order) => switch (order) {
  Move(:final to) => 'move to ${_position(to)}',
  Fire(:final targetId) => 'fire at $targetId',
  FireAtPosition(:final target) => 'fire at ${_position(target)}',
  Capture(:final relicId) => 'capture $relicId',
  Push(:final relicId) => 'push $relicId',
  BuyUnit(:final unitType) => 'buy a $unitType',
  _ => _words(order),
};

String _eventText(BattleEvent event) => switch (event) {
  Attacked(:final weapon, :final hit, :final impacts) =>
    '$weapon ${hit ? 'hit' : 'missed'}'
        '${impacts.isEmpty ? '' : ': ${impacts.map(_impactText).join(', ')}'}',
  MoveStarted(:final arrivesAt) => 'moving, arrives at ${_clock(arrivesAt)}',
  MoveStopped(:final at) => 'stopped at ${_position(at)}',
  OrderRefused(:final reason) => 'refused: $reason',
  OrderDelayed(:final until) => 'waits for its weapon until ${_clock(until)}',
  AddedToCapture(:final relicId) => 'capturing $relicId',
  RelicCaptured(:final relicId, :final team) => '$relicId captured by $team',
  _ => _words(event),
};

String _impactText(Impact impact) =>
    '${impact.targetId} -${impact.damage.toStringAsFixed(0)} hp'
    '${impact.result == ImpactResult.damaged ? '' : ' ${impact.result.name}'}'
    '${impact.friendly ? ' (friendly)' : ''}';

/// The type of [value] in lower-case words, for example `unit stored`.
String _words(Object value) => value.runtimeType
    .toString()
    .replaceAllMapped(RegExp('[A-Z]'), (match) => ' ${match[0]!.toLowerCase()}')
    .trim();

String _position(Position position) =>
    '(${(position.xCm / 100).round()}, ${(position.yCm / 100).round()})';

String _clock(Duration time) =>
    '${time.inHours}:${(time.inMinutes % 60).toString().padLeft(2, '0')}:'
    '${(time.inSeconds % 60).toString().padLeft(2, '0')}';
