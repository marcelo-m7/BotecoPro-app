import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../models/draft_submission.dart';
import '../../models/draft_receipt.dart';
import '../../models/sync_snapshot.dart';

/// One unresolved submission per authenticated operational context.
/// Pending requests survive ordinary restarts and must not be erased by cart
/// clearing or logout. No sender uses this store yet. Secure-storage readback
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

  /// Refuses to overwrite any unresolved payload, even when the cart changes.
  /// A failed readback blocks submission; no request should be sent.
  Future<void> savePending(DraftSubmission submission) => _serialized(() async {
        final key = _key(submission.context);
        final existing = await storage.read(key: key);
        if (existing != null && existing != submission.encodedPayload) {
          throw StateError('An unresolved draft submission already exists');
        }
        if (existing == null) {
          await storage.write(key: key, value: submission.encodedPayload);
        }
        if (await storage.read(key: key) != submission.encodedPayload) {
          throw StateError('Draft submission storage verification failed');
        }
      });

  /// Malformed data fails closed and remains available for recovery.
  Future<DraftSubmission?> readPending(OperationalContext context) =>
      _serialized(() async {
        final encoded = await storage.read(key: _key(context));
        if (encoded == null) return null;
        return DraftSubmission.restore(
          context: context,
          encodedPayload: encoded,
        );
      });

  /// Only resolves the exact pending request associated with a verified receipt.
  /// The caller must persist/display the receipt before calling this method;
  /// no UI or sender calls it yet. A stale receipt cannot clear a newer request.
  Future<void> resolveConfirmed(DraftReceipt receipt) => _serialized(() async {
        final submission = receipt.submission;
        final key = _key(submission.context);
        final current = await storage.read(key: key);
        if (current != submission.encodedPayload) {
          throw StateError('Receipt does not match the unresolved draft');
        }
        await storage.delete(key: key);
        if (await storage.read(key: key) != null) {
          throw StateError('Draft submission resolution failed');
        }
      });

  // Serialize within this isolate; multi-process coordination and native
  // crash recovery require separate device tests.
  Future<T> _serialized<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }
}
