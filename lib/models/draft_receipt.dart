import 'draft_submission.dart';

/// Verified response for one exact pending create-only submission.
/// A receipt is not a payment, invoice or authorization for another request.
class DraftReceipt {
  DraftReceipt._({
    required this.submission,
    required this.orderId,
    required this.currencyId,
    required this.amountTotal,
    required this.amountTax,
    required this.replayed,
  });

  final DraftSubmission submission;
  final int orderId;
  final int currencyId;
  final double amountTotal;
  final double amountTax;
  final bool replayed;

  Map<String, Object?> toJson() => {
        'version': 1,
        'order_id': orderId,
        'order_uuid': submission.payload['order_uuid'],
        'state': 'draft',
        'currency_id': currencyId,
        'amount_total': amountTotal,
        'amount_tax': amountTax,
        'line_uuids': [
          for (final line in submission.payload['lines'] as List)
            (line as Map)['uuid'],
        ],
        'replayed': replayed,
      };

  factory DraftReceipt.verify({
    required Object? response,
    required DraftSubmission submission,
    required int expectedCurrencyId,
  }) {
    const keys = {
      'version', 'order_id', 'order_uuid', 'state', 'currency_id',
      'amount_total', 'amount_tax', 'line_uuids', 'replayed',
    };
    final payload = submission.payload;
    final expectedLines = (payload['lines'] as List)
        .map((line) => (line as Map)['uuid'] as String)
        .toSet();
    if (response is! Map ||
        response.length != keys.length ||
        !response.keys.toSet().containsAll(keys) ||
        response['version'] is! int ||
        response['version'] != 1 ||
        response['order_id'] is! int ||
        (response['order_id'] as int) <= 0 ||
        response['order_uuid'] != payload['order_uuid'] ||
        response['state'] != 'draft' ||
        expectedCurrencyId <= 0 ||
        response['currency_id'] is! int ||
        response['currency_id'] != expectedCurrencyId ||
        response['replayed'] is! bool ||
        response['amount_total'] is! num ||
        response['amount_tax'] is! num) {
      throw const FormatException('Invalid Odoo draft receipt');
    }
    final total = (response['amount_total'] as num).toDouble();
    final tax = (response['amount_tax'] as num).toDouble();
    final lines = response['line_uuids'];
    if (!total.isFinite ||
        total < 0 ||
        !tax.isFinite ||
        lines is! List ||
        lines.length != expectedLines.length ||
        lines.any((line) => line is! String) ||
        lines.toSet().length != expectedLines.length ||
        !lines.toSet().containsAll(expectedLines)) {
      throw const FormatException('Invalid Odoo draft amounts or lines');
    }
    return DraftReceipt._(
      submission: submission,
      orderId: response['order_id'] as int,
      currencyId: expectedCurrencyId,
      amountTotal: total,
      amountTax: tax,
      replayed: response['replayed'] as bool,
    );
  }
}
