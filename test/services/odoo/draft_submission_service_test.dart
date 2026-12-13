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

DraftSubmissionService service(
  Future<http.Response> Function(http.Request) handler, {
  bool enabled = true,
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
      expect(request.url.path, '/json/2/pos.order/boteco_create_draft');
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

Future<DraftReceipt?> retry(DraftSubmissionService sender) => sender.retryPending(
      currentContext: scope,
      expectedCurrencyId: currencyId,
    );

Matcher failure(DraftFailureKind kind) => throwsA(
      isA<DraftSubmissionFailure>().having((e) => e.kind, 'kind', kind),
    );

class _FailingSave extends DraftSubmissionStorage {
  @override
  Future<void> savePending(DraftSubmission submission) async {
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

  test('retry without pending state sends nothing', () async {
    final sender = service((_) async => throw StateError('Unexpected write'));
    expect(await retry(sender), isNull);
  });

  test('a different pending payload cannot be replaced or transmitted', () async {
    final original = pending(quantity: 2);
    await store.savePending(original);
    final sender = service((_) async => throw StateError('Unexpected write'));
    await expectLater(submit(sender), throwsStateError);
    expect((await store.readPending(scope))?.encodedPayload,
        original.encodedPayload);
  });

  test('lost response retries the exact stored payload; receipt is retained',
      () async {
    String? originalWire;
    final original = service((request) async {
      expect((await store.readPending(scope))?.encodedPayload,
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
      return receipt(replayed: true);
    });
    final result = await retry(restarted);
    expect(result?.orderId, 12);
    expect(result?.replayed, isTrue);
    expect(await store.readPending(scope), isNull);
    expect((await store.readConfirmed(scope))?.orderId, 12);
    expect((await retry(restarted))?.orderId, 12);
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
      final sender = service((_) async => response);
      await expectLater(submit(sender), failure(kind));
      expect((await store.readPending(scope))?.encodedPayload,
          pending().encodedPayload);
      expect(await store.readConfirmed(scope), isNull);
    }
  });

  test('failure persisting receipt never discards pending request', () async {
    final sender = service((_) async => receipt(), storage: _FailingConfirm());
    await expectLater(submit(sender), failure(DraftFailureKind.uncertain));
    expect((await store.readPending(scope))?.encodedPayload,
        pending().encodedPayload);
    final recovered = await retry(service((_) async => receipt(replayed: true)));
    expect(recovered?.replayed, isTrue);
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
    expect((await retry(second))?.orderId, 12);
  });
}
