import 'package:args/command_runner.dart' show CommandRunner, UsageException;
import 'package:battle_host/battle_host.dart';
import 'package:battle_protocol/battle_protocol.dart';
import 'package:battle_stats/battle_stats.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

class _MockLogger extends Mock implements Logger;

final _start = DateTime.utc(2026, 11, 30, 21);

LogRow _row(List<BattleEvent> events, {Order? order}) => LogRow(
  at: const Duration(hours: 1, minutes: 2, seconds: 3),
  events: events,
  order: order,
);

Impact _impact(ImpactResult result, {bool friendly = false}) => Impact(
  targetId: 'sol-b',
  targetType: 'soldier',
  damage: 12.4,
  friendly: friendly,
  result: result,
);

void main() {
  late Logger logger;
  late MemoryLogSink logs;

  setUp(() {
    logger = _MockLogger();
    logs = MemoryLogSink();
  });

  Future<int?> run(List<String> args) {
    final runner = CommandRunner<int>('t', 't')
      ..addCommand(
        LogCommand(logger: logger, environment: const {}, logs: logs),
      );
    return runner.run(['log', ...args]);
  }

  group('battle_host log', () {
    test("prints a battle's rows under their columns", () async {
      await logs.upload(
        LogBatch(
          battleId: 'b-1',
          from: 0,
          entries: [
            LogEntry(
              at: Duration.zero,
              events: [
                BattleStartTime(startedAt: _start),
                const SectionJoined(
                  sectionId: 's-red',
                  accountId: 'a-red',
                  team: 'red',
                  units: [JoinedUnit(unitId: 'sol-r', unitType: 'soldier')],
                ),
              ],
            ),
            const LogEntry(
              at: Duration(seconds: 65),
              command: Command(
                sender: Sender(accountId: 'a-red', sectionId: 's-red'),
                sentAt: Duration(seconds: 65),
                order: Capture(unitId: 'sol-r', relicId: 'relic-1'),
                origin: Origin.player,
                seq: 7,
              ),
              events: [
                AddedToCapture(unitId: 'sol-r', relicId: 'relic-1', potAp: 5),
              ],
            ),
          ],
        ),
      );

      expect(await run(['b-1']), ExitCode.success.code);

      final lines = verify(() => logger.info(captureAny())).captured
          .cast<String>();
      expect(lines, [
        logColumns.join('\t'),
        [
          '2026-11-30T21:00:00.000Z',
          '0:00:00',
          'a-red',
          's-red',
          '',
          '',
          '',
          'section joined',
          '',
          '',
        ].join('\t'),
        [
          '2026-11-30T21:01:05.000Z',
          '0:01:05',
          'a-red',
          's-red',
          'sol-r',
          'soldier',
          'capture relic-1',
          'capturing relic-1',
          'player',
          '7',
        ].join('\t'),
      ]);
    });

    test('says when a battle has no log', () async {
      expect(await run(['b-none']), ExitCode.noInput.code);

      verify(() => logger.err('No log for b-none.')).called(1);
    });

    test('takes one battle ID', () async {
      await expectLater(run([]), throwsA(isA<UsageException>()));
      await expectLater(run(['b-1', 'b-2']), throwsA(isA<UsageException>()));
    });

    test('needs the Appwrite project with no log sink given', () async {
      final code = await BattleHostCommandRunner(logger: logger)
          .run(['log', 'b-1']);

      expect(code, ExitCode.usage.code);
      verify(() => logger.err(any(that: contains('APPWRITE_API_KEY'))))
          .called(1);
    });
  });

  group('appwriteLogSinkFrom', () {
    const environment = {
      'APPWRITE_ENDPOINT': 'http://appwrite/v1',
      'APPWRITE_PROJECT_ID': 'hawkbee',
      'APPWRITE_API_KEY': 'key',
    };

    test('reads the logs from the Appwrite project of the environment', () {
      expect(appwriteLogSinkFrom(environment), isA<AppwriteLogSink>());
    });

    test('is null when a variable is missing or empty', () {
      expect(
        appwriteLogSinkFrom({...environment}..remove('APPWRITE_ENDPOINT')),
        isNull,
      );
      expect(
        appwriteLogSinkFrom({...environment, 'APPWRITE_API_KEY': ''}),
        isNull,
      );
    });
  });

  group('logRowColumns', () {
    test('has the date and time only when the log gives the start', () {
      final row = LogRow(
        at: const Duration(seconds: 1),
        time: _start,
        events: const [],
      );

      expect(logRowColumns(row).first, '2026-11-30T21:00:00.000Z');
      expect(logRowColumns(_row(const [])).first, '');
      expect(logRowColumns(_row(const []))[1], '1:02:03');
    });

    test('says what each order is', () {
      String action(Order order) =>
          logRowColumns(_row(const [], order: order))[6];

      expect(
        action(Move(unitId: 'u', to: Position.metres(10.4, 20.6, 0))),
        'move to (10, 21)',
      );
      expect(action(const Fire(unitId: 'u', targetId: 't')), 'fire at t');
      expect(
        action(FireAtPosition(unitId: 'u', target: Position.metres(1, 2, 0))),
        'fire at (1, 2)',
      );
      expect(action(const Push(unitId: 'u', relicId: 'r')), 'push r');
      expect(action(const BuyUnit(unitType: 'jeep')), 'buy a jeep');
      expect(action(const Reload(unitId: 'u')), 'reload');
    });

    test('says what came of it', () {
      String result(BattleEvent event) => logRowColumns(_row([event]))[7];

      expect(
        result(
          Attacked(
            attackerId: 'a',
            sectionId: 's',
            weapon: 'rifle',
            hit: true,
            impacts: [
              _impact(ImpactResult.damaged),
              _impact(ImpactResult.killed, friendly: true),
            ],
          ),
        ),
        'rifle hit: sol-b -12 hp, sol-b -12 hp killed (friendly)',
      );
      expect(
        result(
          const Attacked(
            attackerId: 'a',
            sectionId: 's',
            weapon: 'mortar',
            hit: false,
            impacts: [],
          ),
        ),
        'mortar missed',
      );
      expect(
        result(
          const MoveStarted(moverId: 'u', arrivesAt: Duration(minutes: 3)),
        ),
        'moving, arrives at 0:03:00',
      );
      expect(
        result(MoveStopped(moverId: 'u', at: Position.metres(5, 6, 0))),
        'stopped at (5, 6)',
      );
      expect(
        result(const OrderRefused(seq: 1, reason: 'not_enough_ap')),
        'refused: not_enough_ap',
      );
      expect(
        result(const OrderDelayed(seq: 1, until: Duration(seconds: 90))),
        'waits for its weapon until 0:01:30',
      );
      expect(
        result(const RelicCaptured(relicId: 'relic-1', team: 'red')),
        'relic-1 captured by red',
      );
      expect(result(const UnitStored(unitId: 'u')), 'unit stored');
    });
  });
}
