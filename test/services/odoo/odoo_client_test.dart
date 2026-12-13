import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'package:boteco_pro/models/connection.dart';
import 'package:boteco_pro/services/odoo/odoo_client.dart';
import 'package:boteco_pro/services/odoo/odoo_exception.dart';

class _FakeClient extends http.BaseClient {
  _FakeClient(this.handler);

  final Future<http.Response> Function(http.BaseRequest request) handler;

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

void main() {
  test('requires an HTTPS origin without embedded credentials or routing', () {
    for (final url in [
      'http://example.com',
      'https://user:password@example.com',
      'https://@example.com',
      'https://example.com/odoo',
      'https://example.com?token=placeholder',
      'https://example.com#fragment',
      'https://example.com:0',
      'https://example.com:65536',
    ]) {
      expect(
        () => ConnectionConfig.fromInput(baseUrl: url, username: 'operator'),
        throwsFormatException,
        reason: url,
      );
    }
    expect(
      ConnectionConfig.fromInput(
        baseUrl: 'https://localhost:8443/',
        username: 'operator',
        database: 'boteco_contract_test',
      ).baseUrl,
      'https://localhost:8443',
    );
  });

  test('rejects redirects before forwarding credentials or following targets',
      () async {
    var count = 0;
    final fake = _FakeClient((request) async {
      count++;
      expect(request.followRedirects, isFalse);
      return http.Response('', 307, headers: {
        'location': 'https://untrusted.example.com/',
      });
    });
    final client = OdooClient(
      connection: ConnectionConfig.fromInput(
        baseUrl: 'https://odoo.example.com',
        username: 'operator',
      ),
      apiKey: 'unit-test-placeholder',
      httpClient: fake,
    );
    addTearDown(client.close);
    final rejected = throwsA(isA<OdooException>().having(
      (error) => error.kind,
      'kind',
      OdooErrorKind.invalidConfiguration,
    ));
    await expectLater(client.getVersion(), rejected);
    await expectLater(client.call('res.users', 'context_get'), rejected);
    expect(count, 2);
  });

  test('rejects invalid legacy configuration before any network call', () async {
    final fake = _FakeClient((_) async {
      fail('Invalid persisted origin must not reach transport');
    });
    final client = OdooClient(
      connection: const ConnectionConfig(
        baseUrl: 'http://example.com',
        username: 'operator',
      ),
      apiKey: 'unit-test-placeholder',
      httpClient: fake,
    );
    addTearDown(client.close);
    await expectLater(
      client.call('res.users', 'context_get'),
      throwsA(isA<OdooException>().having(
        (error) => error.kind,
        'kind',
        OdooErrorKind.invalidConfiguration,
      )),
    );
  });

  test('isolates local operational data by optional Odoo database', () {
    final withoutDatabase = ConnectionConfig.fromInput(
      baseUrl: 'https://odoo.example.com/',
      username: 'user@example.com',
    );
    final databaseA = ConnectionConfig.fromInput(
      baseUrl: 'https://odoo.example.com/',
      username: 'user@example.com',
      database: ' tenant a ',
    );
    final databaseB = ConnectionConfig.fromInput(
      baseUrl: 'https://odoo.example.com',
      username: 'user@example.com',
      database: 'tenant b',
    );

    expect(withoutDatabase.instanceKey, 'https://odoo.example.com');
    expect(
        databaseA.instanceKey, 'https://odoo.example.com?database=tenant%20a');
    expect(
        databaseB.instanceKey, 'https://odoo.example.com?database=tenant%20b');
    expect(databaseA.instanceKey, isNot(databaseB.instanceKey));
  });

  test('builds a JSON-2 request with bearer authentication', () async {
    late http.BaseRequest request;
    final fake = _FakeClient((incoming) async {
      request = incoming;
      return http.Response('{}', 200);
    });
    final client = OdooClient(
      connection: ConnectionConfig.fromInput(
        baseUrl: 'https://bar-do-jonas.odoo.com/',
        username: 'user@example.com',
        database: 'bar_do_jonas',
      ),
      apiKey: 'unit-test-placeholder',
      httpClient: fake,
    );

    await client.call('res.users', 'context_get');

    expect(request.followRedirects, isFalse);
    expect(request.url.path, '/json/2/res.users/context_get');
    expect(request.headers['Authorization'], 'bearer unit-test-placeholder');
    expect(request.headers['X-Odoo-Database'], 'bar_do_jonas');
    expect(request.headers['Content-Type'], contains('application/json'));
  });

  test('redacts secrets in server errors and maps unauthorized responses',
      () async {
    final fake = _FakeClient((_) async {
      return http.Response(
        jsonEncode({
          'message': 'Invalid apikey unit-test-placeholder',
          'debug': 'traceback with credentials should not escape',
        }),
        401,
      );
    });
    final client = OdooClient(
      connection: ConnectionConfig.fromInput(
        baseUrl: 'https://bar-do-jonas.odoo.com',
        username: 'user@example.com',
      ),
      apiKey: 'unit-test-placeholder',
      httpClient: fake,
    );

    await expectLater(
      client.call('res.users', 'context_get'),
      throwsA(
        isA<OdooException>()
            .having((error) => error.kind, 'kind', OdooErrorKind.unauthorized)
            .having(
              (error) => error.message,
              'message',
              'Invalid apikey [redacted]',
            ),
      ),
    );
  });

  test('maps transport timeouts without leaking request credentials', () async {
    final fake = _FakeClient((_) async {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      return http.Response('{}', 200);
    });
    final client = OdooClient(
      connection: ConnectionConfig.fromInput(
        baseUrl: 'https://bar-do-jonas.odoo.com',
        username: 'user@example.com',
      ),
      apiKey: 'unit-test-placeholder',
      httpClient: fake,
      timeout: const Duration(milliseconds: 1),
    );

    await expectLater(
      client.call('res.users', 'context_get'),
      throwsA(
        isA<OdooException>()
            .having((error) => error.kind, 'kind', OdooErrorKind.timeout)
            .having(
              (error) => error.toString(),
              'safe message',
              isNot(contains('unit-test-placeholder')),
            ),
      ),
    );
  });
}
