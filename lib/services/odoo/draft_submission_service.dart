import 'dart:convert';

import '../../models/draft_receipt.dart';
import '../../models/draft_submission.dart';
import '../../models/sync_snapshot.dart';
import '../storage/draft_submission_storage.dart';
import 'odoo_client.dart';
import 'odoo_exception.dart';

enum DraftFailureKind { blocked, busy, conflict, rejected, uncertain }

/// Safe, machine-readable failure; never exposes a raw Odoo response or key.
class DraftSubmissionFailure implements Exception {
  const DraftSubmissionFailure(this.kind);

  final DraftFailureKind kind;

  @override
  String toString() => 'Draft submission: ${kind.name}';
}

/// Create-only transport, deliberately not wired into the app runtime or UI.
/// A future caller must obtain live operational preflight evidence before
/// enabling this rehearsal service. Odoo remains the authorization authority.
class DraftSubmissionService {
  const DraftSubmissionService({
    required this.client,
    this.storage = const DraftSubmissionStorage(),
    this.enabledForRehearsal = false,
  });

  final OdooClient client;
  final DraftSubmissionStorage storage;
  final bool enabledForRehearsal;
  static final _activeScopes = <String>{};

  /// Persist and submit a new immutable request. A confirmed or different
  /// pending request must be resolved separately, never replaced by this call.
  Future<DraftReceipt> submit({
    required OperationalContext currentContext,
    required DraftSubmission submission,
    required int expectedCurrencyId,
  }) =>
      _exclusive(currentContext, expectedCurrencyId, () async {
        if (!submission.matchesContext(currentContext)) {
          throw const DraftSubmissionFailure(DraftFailureKind.blocked);
        }
        await _verifyActor(currentContext);
        await storage.savePending(submission);
        return _send(submission, expectedCurrencyId);
      });

  /// Explicit recovery, including after app restart or loss of the response.
  /// Never reconstructs the request, never starts a new order. A locally
  /// confirmed receipt is returned without another create call.
  Future<DraftReceipt?> retryPending({
    required OperationalContext currentContext,
    required int expectedCurrencyId,
  }) =>
      _exclusive(currentContext, expectedCurrencyId, () async {
        final confirmed = await storage.readConfirmed(currentContext);
        if (confirmed != null) {
          if (confirmed.currencyId != expectedCurrencyId) {
            throw const DraftSubmissionFailure(DraftFailureKind.blocked);
          }
          return confirmed;
        }
        final pending = await storage.readPending(currentContext);
        if (pending == null) return null;
        await _verifyActor(currentContext);
        return _send(pending, expectedCurrencyId);
      });

  Future<T> _exclusive<T>(OperationalContext context, int currencyId,
      Future<T> Function() operation) async {
    if (!enabledForRehearsal ||
        context.instanceKey != client.connection.instanceKey ||
        context.userId <= 0 ||
        context.companyId <= 0 ||
        context.posConfigId <= 0 ||
        currencyId <= 0) {
      throw const DraftSubmissionFailure(DraftFailureKind.blocked);
    }
    final key = jsonEncode(context.toJson());
    if (!_activeScopes.add(key)) {
      throw const DraftSubmissionFailure(DraftFailureKind.busy);
    }
    try {
      return await operation();
    } finally {
      _activeScopes.remove(key);
    }
  }

  Future<void> _verifyActor(OperationalContext context) async {
    final Object? response;
    try {
      response = await client.call('res.users', 'context_get');
    } on OdooException catch (error) {
      throw _classify(error);
    }
    if (response is! Map ||
        response['uid'] is! int ||
        response['uid'] != context.userId) {
      throw const DraftSubmissionFailure(DraftFailureKind.blocked);
    }
  }

  Future<DraftReceipt> _send(
      DraftSubmission submission, int expectedCurrencyId) async {
    final Object? response;
    try {
      response = await client.call('pos.order', 'boteco_create_draft',
          arguments: {'payload': submission.payload});
    } on OdooException catch (error) {
      // Even an explicit rejection never clears the unresolved slot: a
      // previous attempt may already have committed before losing its reply.
      throw _classify(error);
    }
    final DraftReceipt receipt;
    try {
      receipt = DraftReceipt.verify(
        response: response,
        submission: submission,
        expectedCurrencyId: expectedCurrencyId,
      );
    } on FormatException {
      throw const DraftSubmissionFailure(DraftFailureKind.uncertain);
    }
    try {
      await storage.resolveConfirmed(receipt);
    } catch (_) {
      // Odoo may have committed; recover from the local slot before retrying.
      throw const DraftSubmissionFailure(DraftFailureKind.uncertain);
    }
    return receipt;
  }

  DraftSubmissionFailure _classify(OdooException error) {
    const conflicts = {
      'Draft conflict',
      'Table already has an open draft',
      'Draft line conflict',
    };
    final status = error.statusCode;
    if (status == 409 ||
        ((status == 400 || status == 422) &&
            conflicts.contains(error.message))) {
      return const DraftSubmissionFailure(DraftFailureKind.conflict);
    }
    if (status == 400 || status == 401 || status == 403 ||
        status == 404 || status == 422) {
      return const DraftSubmissionFailure(DraftFailureKind.rejected);
    }
    return const DraftSubmissionFailure(DraftFailureKind.uncertain);
  }
}
