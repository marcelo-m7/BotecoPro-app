import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:boteco_pro/models/connection.dart';
import 'package:boteco_pro/models/draft_receipt.dart';
import 'package:boteco_pro/models/draft_submission.dart';
import 'package:boteco_pro/models/sync_snapshot.dart';
import 'package:boteco_pro/services/odoo/draft_submission_service.dart';
import 'package:boteco_pro/services/odoo/odoo_client.dart';
import 'package:boteco_pro/services/storage/draft_submission_storage.dart';

class _FakeClient extends http.BaseClient {
  _FakeClient(this.handler);

  final Future<http.Response> Function(http.BaseRequest) handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await handler(request);
    return http.StreamedResponse(
      http.ByteStream.fromBytes(response.bodyBytes),
      response.statusCode,
      headers: response.headers,
      request: request,
    );
  }
}

const scope = OperationalContext(
  instanceKey: 'https://local.example.test?database=one',
  userId: 3,
  companyId: 4,
  posConfigId: 5,
);
const store = DraftSubmissionStorage();
const currencyId = 9;

DraftSubmission pending({int quantity = 1}) => DraftSubmission.restore(
      context: scope,
      encodedPayload: jsonEncode({
        'version': 1,
        'order_uuid': '00000000-0000-4000-8000-000000000001',
        'company_id': 4,
        'pos_id': 5,
        'session_id': 6,
        'table_id': 7,
        'lines': [
          {
            'uuid': '00000000-0000-4000-8000-000000000002',
            'product_id': 8,
            'quantity': quantity,
            'note': '',
          }
        ],
      }),
    );

http.Response receipt({bool replayed = false, int currency = currencyId}) =>
    http.Response(jsonEncode({
      'version': 1,
      'order_id': 12,
      'order_uuid': pending().payload['order_uuid'],
      'state': 'draft',
      'currency_id': currency,
      'amount_total': 3,
      'amount_tax': 0,
      'line_uuids': ['00000000-0000-4000-8000-000000000002'],
      'replayed': replayed,
    }), 200);

http.Response matched({int currency = currencyId}) => http.Response(jsonEncode({
  'version': 1,
  'status': 'matched',
  'receipt': jsonDecode(receipt(replayed: true, currency: currency).body),
}), 200);

DraftSubmissionService service(
  Future<http.Response> Function(http.Request) handler, {
  bool enabled = true,
  bool reconciling = false,
  int actor = 3,
  String database = 'one',
  DraftSubmissionStorage storage = store,
}) {
  final client = OdooClient(
    connection: ConnectionConfig.fromInput(
      baseUrl: 'https://local.example.test',
      username: 'operator',
      database: database,
    ),
    apiKey: 'synthetic-only',
    httpClient: _FakeClient((request) async {
      expect(request.headers['X-Odoo-Database'], database);
      if (request.url.path == '/json/2/res.users/context_get') {
        return http.Response(jsonEncode({'uid': actor}), 200);
      }
      expect(request.url.path, reconciling
          ? '/json/2/pos.order/boteco_reconcile_draft'
          : '/json/2/pos.order/boteco_create_draft');
      expect(request.method, 'POST');
      expect(request.followRedirects, isFalse);
      return handler(request as http.Request);
    }),
  );
  addTearDown(client.close);
  return DraftSubmissionService(
    client: client,
    storage: storage,
    enabledForRehearsal: enabled,
  );
}

Future<DraftReceipt> submit(DraftSubmissionService sender) => sender.submit(
      currentContext: scope,
      submission: pending(),
      expectedCurrencyId: currencyId,
    );

Future<DraftRecovery> recover(DraftSubmissionService sender) => sender.reconcilePending(
      currentContext: scope,
      expectedCurrencyId: currencyId,
    );

Matcher failure(DraftFailureKind kind) => throwsA(
      isA<DraftSubmissionFailure>().having((e) => e.kind, 'kind', kind),
    );

class _FailingSave extends DraftSubmissionStorage {
  @override
  Future<void> savePending(DraftSubmission submission, {required int expectedCurrencyId}) async {
    throw StateError('Simulated storage failure');
  }
}

class _FailingConfirm extends DraftSubmissionStorage {
  @override
  Future<void> resolveConfirmed(DraftReceipt receipt) async {
    throw StateError('Simulated storage failure');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('disabled, wrong database and wrong actor cannot send a draft', () async {
    Future<http.Response> forbidden(http.Request _) async =>
        throw StateError('Unexpected write');
    for (final sender in [
      service(forbidden, enabled: false),
      service(forbidden, database: 'two'),
      service(forbidden, actor: 99),
    ]) {
      await expectLater(submit(sender), failure(DraftFailureKind.blocked));
    }
    expect(await store.readPending(scope), isNull);
  });

  test('durable storage failure blocks transmission', () async {
    final sender = service((_) async => throw StateError('Unexpected write'),
        storage: _FailingSave());
    await expectLater(submit(sender), throwsStateError);
    expect(await store.readPending(scope), isNull);
  });

  test('recovery without pending state sends nothing', () async {
    final sender = service((_) async => throw StateError('Unexpected write'));
    expect((await recover(sender)).status, DraftRecoveryStatus.noPending);
  });

  test('a different pending payload cannot be replaced or transmitted', () async {
    final original = pending(quantity: 2);
    await store.savePending(original, expectedCurrencyId: currencyId);
    final sender = service((_) async => throw StateError('Unexpected write'));
    await expectLater(submit(sender), throwsStateError);
    expect((await store.readPending(scope))?.submission.encodedPayload,
        original.encodedPayload);
  });

  test('lost response reconciles the exact stored payload; receipt is retained',
      () async {
    String? originalWire;
    final original = service((request) async {
      expect((await store.readPending(scope))?.submission.encodedPayload,
          pending().encodedPayload);
      originalWire = request.body;
      expect(jsonDecode(request.body), {'payload': pending().payload});
      throw http.ClientException('Simulated response loss after commit');
    });
    await expectLater(submit(original), failure(DraftFailureKind.uncertain));
    expect(await store.readPending(scope), isNotNull);
    var calls = 0;
    final restarted = service((request) async {
      calls++;
      expect(request.body, originalWire);
      return matched();
    }, reconciling: true);
    final result = await recover(restarted);
    expect(result.status, DraftRecoveryStatus.confirmed);
    expect(result.receipt?.orderId, 12);
    expect(result.receipt?.replayed, isTrue);
    expect(await store.readPending(scope), isNull);
    expect((await store.readConfirmed(scope))?.orderId, 12);
    final historical = await recover(restarted);
    expect(historical.status, DraftRecoveryStatus.alreadyConfirmed);
    expect(historical.receipt?.orderId, 12);
    expect(calls, 1);
  });

  test('conflicts, rejection and malformed response preserve pending', () async {
    for (final (response, kind) in [
      (http.Response('{"message":"Table already has an open draft"}', 422),
        DraftFailureKind.conflict),
      (http.Response('{"message":"Draft conflict"}', 400), DraftFailureKind.conflict),
      (http.Response('{}', 403), DraftFailureKind.rejected),
      (http.Response('{}', 500), DraftFailureKind.uncertain),
      (receipt(currency: 10), DraftFailureKind.uncertain),
      (http.Response('{}', 200), DraftFailureKind.uncertain),
    ]) {
      FlutterSecureStorage.setMockInitialValues({});
      final sender = service((_) async => response);
      await expectLater(submit(sender), failure(kind));
      expect((await store.readPending(scope))?.submission.encodedPayload,
          pending().encodedPayload);
      expect(await store.readConfirmed(scope), isNull);
    }
  });

  test('failure persisting receipt never discards pending request', () async {
    final sender = service((_) async => receipt(), storage: _FailingConfirm());
    await expectLater(submit(sender), failure(DraftFailureKind.uncertain));
    expect((await store.readPending(scope))?.submission.encodedPayload,
        pending().encodedPayload);
    final recovered = await recover(service((_) async => matched(), reconciling: true));
    expect(recovered.receipt?.replayed, isTrue);
  });

  test('two service instances cannot transmit competing requests in one scope',
      () async {
    final started = Completer<void>();
    final release = Completer<void>();
    final first = service((_) async {
      started.complete();
      await release.future;
      return receipt();
    });
    final second = service((_) async => throw StateError('Unexpected write'));
    final inFlight = submit(first);
    await started.future;
    try {
      await expectLater(
        second.submit(
          currentContext: scope,
          submission: pending(quantity: 2),
          expectedCurrencyId: currencyId,
        ),
        failure(DraftFailureKind.busy),
      );
    } finally {
      release.complete();
    }
    expect((await inFlight).orderId, 12);
    expect((await recover(second)).receipt?.orderId, 12);
  });

  test('changed or unresolved recovery preserves pending and never creates', () async {
    await store.savePending(pending(), expectedCurrencyId: currencyId);
    for (final (wire, expected) in [
      ('changed_or_closed', DraftRecoveryStatus.changedOrClosed),
      ('unresolved', DraftRecoveryStatus.unresolved),
    ]) {
      final sender = service((request) async {
        expect(jsonDecode(request.body), {'payload': pending().payload});
        return http.Response(jsonEncode({'version': 1, 'status': wire}), 200);
      }, reconciling: true);
      expect((await recover(sender)).status, expected);
      expect((await store.readPending(scope))?.submission.encodedPayload,
          pending().encodedPayload);
    }
    await expectLater(submit(service((_) async => throw StateError('Unexpected write'))),
        throwsStateError);
  });

  test('changed expected currency blocks recovery and invalid receipt is retained', () async {
    await store.savePending(pending(), expectedCurrencyId: currencyId);
    final sender = service((_) async => throw StateError('Unexpected network'),
        reconciling: true);
    await expectLater(sender.reconcilePending(currentContext: scope,
        expectedCurrencyId: 10), failure(DraftFailureKind.blocked));
    final wrongCurrency = service((_) async => matched(currency: 10), reconciling: true);
    await expectLater(recover(wrongCurrency), failure(DraftFailureKind.uncertain));
    expect((await store.readPending(scope))?.expectedCurrencyId, currencyId);
    expect(await store.readConfirmed(scope), isNull);
  });
  test('malformed reconciliation cannot acknowledge a pending order', () async {
    await store.savePending(pending(), expectedCurrencyId: currencyId);
    for (final body in [
      '{"version":1,"status":"unresolved","receipt":{}}',
      '{"version":1,"status":"unknown"}',
      '{"version":2,"status":"unresolved"}',
      '{"version":1,"status":"matched","receipt":{}}',
    ]) {
      final sender = service((_) async => http.Response(body, 200), reconciling: true);
      await expectLater(recover(sender), failure(DraftFailureKind.uncertain));
      expect(await store.readPending(scope), isNotNull);
      expect(await store.readConfirmed(scope), isNull);
    }
  });

}
