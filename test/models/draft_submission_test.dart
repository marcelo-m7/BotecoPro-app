import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:boteco_pro/models/catalog.dart';
import 'package:boteco_pro/models/draft_cart.dart';
import 'package:boteco_pro/models/draft_submission.dart';
import 'package:boteco_pro/models/pos_operational_profile.dart';
import 'package:boteco_pro/models/restaurant.dart';
import 'package:boteco_pro/models/sync_snapshot.dart';

const context = OperationalContext(
  instanceKey: 'https://example.odoo.test?database=local',
  userId: 2,
  companyId: 1,
  posConfigId: 3,
);
const session = PosSessionSummary(
  id: 8,
  name: 'Session',
  state: 'opened',
  configId: 3,
  userId: 99,
  userName: 'Manager',
  currencyId: 6,
  paymentMethodIds: [],
);
const table = RestaurantTable(
  id: 12, number: 1, floorId: 4, floorName: 'Room', active: true,
);
const product = CatalogProduct(
  id: 20, name: 'QA', catalogPrice: 3, currencyId: 6,
);

DraftCart prepared() {
  var n = 0;
  return DraftCart(context: context, table: table)
      .add(product)
      .updateQuantity(20, 2)
      .prepareSubmissionIdentity(
        () => '00000000-0000-4000-8000-${(++n).toString().padLeft(12, '0')}',
      );
}

void main() {
  test('freezes the narrow v1 wire payload independently of cart edits', () {
    final cart = prepared();
    final pending = DraftSubmission.prepare(cart: cart, session: session);
    final edited = cart.updateQuantity(20, 3).updateNote(20, 'changed');
    expect(edited.items.single.quantity, 3);
    final payload = pending.payload;
    expect(payload.keys.toSet(), {
      'version', 'order_uuid', 'company_id', 'pos_id',
      'session_id', 'table_id', 'lines',
    });
    expect(payload['table_id'], 12);
    expect(payload['session_id'], 8);
    expect((payload['lines'] as List).single['quantity'], 2);
    expect((payload['lines'] as List).single['note'], '');
    expect(pending.encodedPayload, isNot(contains('price')));
    expect(pending.encodedPayload, isNot(contains('apiKey')));
    (payload['lines'] as List).single['quantity'] = 99;
    expect((pending.payload['lines'] as List).single['quantity'], 2);
    final restored = DraftSubmission.restore(
      context: context, encodedPayload: pending.encodedPayload,
    );
    expect(restored.encodedPayload, pending.encodedPayload);
    expect(restored.matchesContext(context), isTrue);
    expect(restored.matchesContext(const OperationalContext(
      instanceKey: 'https://example.odoo.test?database=other',
      userId: 2, companyId: 1, posConfigId: 3,
    )), isFalse);
  });

  test('rejects altered scope, unexpected fields and invalid quantities', () {
    final pending = DraftSubmission.prepare(cart: prepared(), session: session);
    for (final patch in [
      {'company_id': 9},
      {'amount_total': 1},
      {'state': 'paid'},
      {'lines': []},
    ]) {
      expect(() => DraftSubmission.restore(
        context: context,
        encodedPayload: jsonEncode({...pending.payload, ...patch}),
      ), throwsFormatException);
    }
    final bad = pending.payload;
    (bad['lines'] as List).single['quantity'] = 101;
    expect(() => DraftSubmission.restore(
      context: context, encodedPayload: jsonEncode(bad),
    ), throwsFormatException);
  });

  test('rejects missing table, unstable UUID and changed catalog', () {
    final cart = prepared();
    for (final invalid in [
      cart.copyWith(clearTable: true),
      DraftCart(context: context, table: table).add(product),
      cart.reconcile(const []),
    ]) {
      expect(() => DraftSubmission.prepare(cart: invalid, session: session),
          throwsFormatException);
    }
  });
}
