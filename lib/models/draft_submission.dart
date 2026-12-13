import 'dart:convert';

import 'draft_cart.dart';
import 'pos_operational_profile.dart';
import 'sync_snapshot.dart';

/// Immutable wire snapshot for the create-only Boteco draft v1 contract.
/// No transport, API key, financial amount or authorization is stored here.
/// Persist this snapshot before any future attempt; never rebuild a retry
/// from the mutable cart. This model does not enable writes.
class DraftSubmission {
  DraftSubmission._(this.context, this.encodedPayload);

  final OperationalContext context;
  final String encodedPayload;

  static final _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  );

  factory DraftSubmission.prepare({
    required DraftCart cart,
    required PosSessionSummary session,
  }) {
    final context = cart.context;
    final table = cart.table;
    if (!cart.hasStableSubmissionIdentity ||
        cart.items.any((item) => item.state != DraftCartItemState.available) ||
        table == null ||
        !table.active ||
        session.state != 'opened' ||
        session.configId != context.posConfigId ||
        session.currencyId != cart.capturedCurrencyId) {
      throw const FormatException('Draft is not ready for submission');
    }
    final payload = <String, Object?>{
      'version': 1,
      'order_uuid': cart.submissionOrderUuid,
      'company_id': context.companyId,
      'pos_id': context.posConfigId,
      'session_id': session.id,
      'table_id': table.id,
      'lines': [
        for (final item in cart.items)
          {
            'uuid': item.submissionLineUuid,
            'product_id': item.productId,
            'quantity': item.quantity,
            'note': item.note,
          },
      ],
    };
    return DraftSubmission.restore(
      context: context,
      encodedPayload: jsonEncode(payload),
    );
  }

  /// Restores the exact previously prepared wire snapshot, not an edited cart.
  /// The caller must bind persisted storage to the authenticated context.
  factory DraftSubmission.restore({
    required OperationalContext context,
    required String encodedPayload,
  }) {
    final value = jsonDecode(encodedPayload);
    const keys = {
      'version', 'order_uuid', 'company_id', 'pos_id',
      'session_id', 'table_id', 'lines',
    };
    if (value is! Map<String, dynamic> ||
        value.length != keys.length ||
        !value.keys.toSet().containsAll(keys) ||
        value['version'] is! int ||
        value['version'] != 1 ||
        !_validUuid(value['order_uuid']) ||
        !_positive(value['company_id']) ||
        value['company_id'] != context.companyId ||
        !_positive(value['pos_id']) ||
        value['pos_id'] != context.posConfigId ||
        !_positive(value['session_id']) ||
        !_positive(value['table_id']) ||
        context.userId <= 0 ||
        context.instanceKey.isEmpty) {
      throw const FormatException('Invalid draft submission scope or schema');
    }
    final lines = value['lines'];
    if (lines is! List || lines.isEmpty || lines.length > 50) {
      throw const FormatException('Invalid draft submission lines');
    }
    final ids = <String>{};
    for (final line in lines) {
      if (line is! Map<String, dynamic> ||
          line.length != 4 ||
          !_validUuid(line['uuid']) ||
          !ids.add(line['uuid'] as String) ||
          !_positive(line['product_id']) ||
          !_positive(line['quantity']) ||
          (line['quantity'] as int) > 100 ||
          line['note'] is! String ||
          (line['note'] as String).runes.length > 300) {
        throw const FormatException('Invalid draft submission line');
      }
    }
    return DraftSubmission._(context, encodedPayload);
  }

  static bool _validUuid(Object? value) =>
      value is String && value.length == 36 && _uuid.hasMatch(value);
  static bool _positive(Object? value) => value is int && value > 0;

  bool matchesContext(OperationalContext other) => context.matches(other);

  /// Returns a fresh decoded object; mutations cannot affect future retries.
  Map<String, dynamic> get payload =>
      Map<String, dynamic>.from(jsonDecode(encodedPayload) as Map);
}
