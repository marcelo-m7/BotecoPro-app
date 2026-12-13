import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../models/draft_submission.dart';
import '../../models/draft_receipt.dart';
import '../../models/sync_snapshot.dart';

class StoredDraftSubmission {
  const StoredDraftSubmission(this.submission, this.expectedCurrencyId);

  final DraftSubmission submission;
  final int expectedCurrencyId;
}

/// One unresolved submission per authenticated operational context.
/// Pending requests survive ordinary restarts and must not be erased by cart
/// clearing or logout. The gated rehearsal sender is not wired into the UI.
/// Secure-storage readback
/// is not a guarantee of persistence through power loss or platform failure.
class DraftSubmissionStorage {
  const DraftSubmissionStorage({
    this.storage = const FlutterSecureStorage(),
  });

  final FlutterSecureStorage storage;
  static Future<void> _tail = Future<void>.value();

  String _key(OperationalContext context) {
    final scope = jsonEncode([
      context.instanceKey,
      context.userId,
      context.companyId,
      context.posConfigId,
    ]);
    return 'odoo.pending_draft.v1.${base64Url.encode(utf8.encode(scope))}';
  }

  /// An existing slot must be reconciled, even if its payload is identical.
  /// Currency evidence is stored locally, not sent as an extra v1 wire field.
  Future<void> savePending(DraftSubmission submission, {
    required int expectedCurrencyId,
  }) => _serialized(() async {
        if (expectedCurrencyId <= 0) {
          throw const FormatException('Invalid expected currency');
        }
        final key = _key(submission.context);
        if (await storage.read(key: key) != null) {
          throw StateError('An unresolved draft submission already exists');
        }
        final encoded = jsonEncode({
          'storage_state': 'pending',
          'payload': submission.encodedPayload,
          'expected_currency_id': expectedCurrencyId,
        });
        await storage.write(key: key, value: encoded);
        if (await storage.read(key: key) != encoded) {
          throw StateError('Draft submission storage verification failed');
        }
      });

  /// Legacy or malformed slots cannot be safely assigned a currency now.
  /// They remain intact and block replacement until an explicit recovery policy.
  Future<StoredDraftSubmission?> readPending(OperationalContext context) =>
      _serialized(() async {
        final encoded = await storage.read(key: _key(context));
        if (encoded == null) return null;
        if (_isConfirmed(encoded)) {
          _restoreConfirmed(context, encoded);
          return null;
        }
        return _restorePending(context, encoded);
      });

  Future<void> resolveConfirmed(DraftReceipt receipt) => _serialized(() async {
        final submission = receipt.submission;
        final key = _key(submission.context);
        final current = await storage.read(key: key);
        if (current == null || _isConfirmed(current)) {
          throw StateError('No matching unresolved draft');
        }
        final pending = _restorePending(submission.context, current);
        if (pending.submission.encodedPayload != submission.encodedPayload ||
            pending.expectedCurrencyId != receipt.currencyId) {
          throw StateError('Receipt does not match the unresolved draft');
        }
        final confirmed = jsonEncode({
          'storage_state': 'confirmed',
          'payload': submission.encodedPayload,
          'expected_currency_id': pending.expectedCurrencyId,
          'receipt': receipt.toJson(),
        });
        await storage.write(key: key, value: confirmed);
        if (await storage.read(key: key) != confirmed) {
          throw StateError('Draft confirmation storage verification failed');
        }
      });

  Future<DraftReceipt?> readConfirmed(OperationalContext context) =>
      _serialized(() async {
        final encoded = await storage.read(key: _key(context));
        if (encoded == null || !_isConfirmed(encoded)) return null;
        return _restoreConfirmed(context, encoded);
      });

  /// Explicitly acknowledge a displayed confirmation. Until then, a new
  /// submission cannot replace it. A stale acknowledgement cannot clear
  /// a pending or different confirmed request.
  Future<void> acknowledgeConfirmed(DraftReceipt receipt) => _serialized(() async {
        final context = receipt.submission.context;
        final key = _key(context);
        final encoded = await storage.read(key: key);
        if (encoded == null || !_isConfirmed(encoded)) {
          throw StateError('No matching confirmed draft');
        }
        final current = _restoreConfirmed(context, encoded);
        if (current.submission.encodedPayload !=
                receipt.submission.encodedPayload ||
            jsonEncode(current.toJson()) != jsonEncode(receipt.toJson())) {
          throw StateError('Confirmation does not match stored receipt');
        }
        await storage.delete(key: key);
        if (await storage.read(key: key) != null) {
          throw StateError('Draft acknowledgement failed');
        }
      });

  bool _isConfirmed(String encoded) {
    final value = jsonDecode(encoded);
    return value is Map && value['storage_state'] == 'confirmed';
  }

  StoredDraftSubmission _restorePending(OperationalContext context, String encoded) {
    final value = jsonDecode(encoded);
    if (value is! Map ||
        value.length != 3 ||
        value['storage_state'] != 'pending' ||
        value['payload'] is! String ||
        value['expected_currency_id'] is! int ||
        (value['expected_currency_id'] as int) <= 0) {
      throw const FormatException('Invalid or legacy pending draft');
    }
    return StoredDraftSubmission(
      DraftSubmission.restore(context: context, encodedPayload: value['payload'] as String),
      value['expected_currency_id'] as int,
    );
  }

  DraftReceipt _restoreConfirmed(OperationalContext context, String encoded) {
    final value = jsonDecode(encoded);
    if (value is! Map ||
        value.length != 4 ||
        value['storage_state'] != 'confirmed' ||
        value['payload'] is! String ||
        value['receipt'] is! Map ||
        value['expected_currency_id'] is! int ||
        (value['expected_currency_id'] as int) <= 0) {
      throw const FormatException('Invalid stored draft confirmation');
    }
    final submission = DraftSubmission.restore(
      context: context,
      encodedPayload: value['payload'] as String,
    );
    return DraftReceipt.verify(
      response: value['receipt'],
      submission: submission,
      expectedCurrencyId: value['expected_currency_id'] as int,
    );
  }

  // Serialize within this isolate; multi-process coordination and native
  // crash recovery require separate device tests.
  Future<T> _serialized<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }
}
