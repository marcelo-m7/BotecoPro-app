import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:boteco_pro/models/draft_receipt.dart';
import 'package:boteco_pro/models/draft_submission.dart';
import 'package:boteco_pro/models/sync_snapshot.dart';

const context = OperationalContext(
  instanceKey: 'https://local.example.test', userId: 3,
  companyId: 4, posConfigId: 5,
);
const orderUuid = '00000000-0000-4000-8000-000000000001';
const lineUuid = '00000000-0000-4000-8000-000000000002';

DraftSubmission submission() => DraftSubmission.restore(
  context: context,
  encodedPayload: jsonEncode({
    'version': 1, 'order_uuid': orderUuid, 'company_id': 4,
    'pos_id': 5, 'session_id': 6, 'table_id': 7,
    'lines': [
      {'uuid': lineUuid, 'product_id': 8, 'quantity': 2, 'note': ''}
    ],
  }),
);

Map<String, Object?> response() => {
  'version': 1, 'order_id': 12, 'order_uuid': orderUuid,
  'state': 'draft', 'currency_id': 9, 'amount_total': 6.0,
  'amount_tax': 0.0, 'line_uuids': [lineUuid], 'replayed': false,
};

void main() {
  test('validates canonical server receipt and exact replay', () {
    final pending = submission();
    for (final replayed in [false, true]) {
      final result = DraftReceipt.verify(
        response: {...response(), 'replayed': replayed},
        submission: pending,
        expectedCurrencyId: 9,
      );
      expect(result.orderId, 12);
      expect(result.amountTotal, 6);
      expect(result.replayed, replayed);
      expect(result.submission.encodedPayload, pending.encodedPayload);
    }
  });

  test('rejects mismatched, malformed and non-draft responses', () {
    for (final patch in [
      {'order_uuid': 'other'},
      {'order_id': 0},
      {'state': 'paid'},
      {'currency_id': 10},
      {'line_uuids': []},
      {'line_uuids': [lineUuid, lineUuid]},
      {'line_uuids': ['foreign']},
      {'amount_total': double.nan},
      {'amount_total': -1},
      {'amount_tax': double.infinity},
      {'replayed': 'false'},
      {'payment_ids': []},
    ]) {
      expect(() => DraftReceipt.verify(
        response: {...response(), ...patch},
        submission: submission(),
        expectedCurrencyId: 9,
      ), throwsFormatException);
    }
  });
}
