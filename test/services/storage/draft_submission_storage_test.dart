import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:boteco_pro/models/draft_submission.dart';
import 'package:boteco_pro/models/draft_receipt.dart';
import 'package:boteco_pro/models/sync_snapshot.dart';
import 'package:boteco_pro/services/storage/draft_submission_storage.dart';

const scope = OperationalContext(
  instanceKey: 'https://local.example.test?database=one',
  userId: 3,
  companyId: 4,
  posConfigId: 5,
);
const otherScope = OperationalContext(
  instanceKey: 'https://local.example.test?database=two',
  userId: 3,
  companyId: 4,
  posConfigId: 5,
);

DraftSubmission pending({int quantity = 1, OperationalContext context = scope}) =>
    DraftSubmission.restore(
      context: context,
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('restores exact payload using a new storage service instance', () async {
    const store = DraftSubmissionStorage();
    final first = pending();
    await store.savePending(first);
    await store.savePending(first);
    final restored = await const DraftSubmissionStorage().readPending(scope);
    expect(restored?.encodedPayload, first.encodedPayload);
    expect(await store.readPending(otherScope), isNull);
  });

  test('refuses changed payload and preserves first unresolved request', () async {
    const store = DraftSubmissionStorage();
    final first = pending();
    await store.savePending(first);
    await expectLater(store.savePending(pending(quantity: 2)), throwsStateError);
    expect((await store.readPending(scope))?.encodedPayload, first.encodedPayload);
    await store.savePending(pending(context: otherScope));
    expect((await store.readPending(otherScope))?.encodedPayload,
        pending(context: otherScope).encodedPayload);
  });

  test('serializes competing writes instead of replacing the first request', () async {
    const a = DraftSubmissionStorage();
    const b = DraftSubmissionStorage();
    final first = a.savePending(pending());
    final second = b.savePending(pending(quantity: 2));
    await Future.wait<void>([
      first,
      expectLater(second, throwsStateError),
    ]);
    expect((await a.readPending(scope))?.encodedPayload, pending().encodedPayload);
  });

  test('only an exact verified receipt resolves the stored request', () async {
    const store = DraftSubmissionStorage();
    final first = pending();
    await store.savePending(first);
    final receipt = DraftReceipt.verify(
      response: {
        'version': 1, 'order_id': 12,
        'order_uuid': first.payload['order_uuid'],
        'state': 'draft', 'currency_id': 9, 'amount_total': 3,
        'amount_tax': 0,
        'line_uuids': ['00000000-0000-4000-8000-000000000002'],
        'replayed': false,
      },
      submission: first,
      expectedCurrencyId: 9,
    );
    await store.resolveConfirmed(receipt);
    expect(await store.readPending(scope), isNull);
    final restored = await const DraftSubmissionStorage().readConfirmed(scope);
    expect(restored?.orderId, 12);
    expect(restored?.submission.encodedPayload, first.encodedPayload);
    await expectLater(store.savePending(pending(quantity: 2)), throwsStateError);
    await store.acknowledgeConfirmed(restored!);
    expect(await store.readConfirmed(scope), isNull);
    final next = pending(quantity: 2);
    await store.savePending(next);
    await expectLater(store.resolveConfirmed(receipt), throwsStateError);
    await expectLater(store.acknowledgeConfirmed(receipt), throwsStateError);
    expect((await store.readPending(scope))?.encodedPayload,
        next.encodedPayload);
  });
}
