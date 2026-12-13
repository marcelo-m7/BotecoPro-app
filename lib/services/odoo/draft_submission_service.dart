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

enum DraftRecoveryStatus { noPending, alreadyConfirmed, confirmed, changedOrClosed, unresolved }

class DraftRecovery {
  const DraftRecovery(this.status, {this.receipt});

  final DraftRecoveryStatus status;
  final DraftReceipt? receipt;
}

/// Create and read-only recovery transport, not wired into runtime or UI.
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

  /// Persist and submit a new immutable request. Any existing slot must be
  /// resolved separately, never sent or replaced by this call.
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
        await storage.savePending(submission, expectedCurrencyId: expectedCurrencyId);
        return _send(submission, expectedCurrencyId);
      });

  /// Only the read-only reconciliation route may recover an uncertain request.
  /// An unresolved response is not evidence that creating again is safe.
  Future<DraftRecovery> reconcilePending({
    required OperationalContext currentContext,
    required int expectedCurrencyId,
  }) =>
      _exclusive(currentContext, expectedCurrencyId, () async {
        final confirmed = await storage.readConfirmed(currentContext);
        if (confirmed != null) {
          if (confirmed.currencyId != expectedCurrencyId) {
            throw const DraftSubmissionFailure(DraftFailureKind.blocked);
          }
          // Historical local acknowledgement, not a fresh remote state assertion.
          return DraftRecovery(DraftRecoveryStatus.alreadyConfirmed, receipt: confirmed);
        }
        final pending = await storage.readPending(currentContext);
        if (pending == null) {
          return const DraftRecovery(DraftRecoveryStatus.noPending);
        }
        if (pending.expectedCurrencyId != expectedCurrencyId) {
          throw const DraftSubmissionFailure(DraftFailureKind.blocked);
        }
        await _verifyActor(currentContext);
        final Object? response;
        try {
          response = await client.call('pos.order', 'boteco_reconcile_draft',
              arguments: {'payload': pending.submission.payload});
        } on OdooException catch (error) {
          throw _classify(error);
        }
        if (response is! Map ||
            response['version'] is! int || response['version'] != 1) {
          throw const DraftSubmissionFailure(DraftFailureKind.uncertain);
        }
        final status = response['status'];
        if (response.length == 2 && status == 'changed_or_closed') {
          return const DraftRecovery(DraftRecoveryStatus.changedOrClosed);
        }
        if (response.length == 2 && status == 'unresolved') {
          return const DraftRecovery(DraftRecoveryStatus.unresolved);
        }
        if (response.length != 3 || status != 'matched' ||
            response['receipt'] is! Map || response['receipt']['replayed'] != true) {
          throw const DraftSubmissionFailure(DraftFailureKind.uncertain);
        }
        final receipt = await _confirm(response['receipt'],
            pending.submission, pending.expectedCurrencyId);
        return DraftRecovery(DraftRecoveryStatus.confirmed, receipt: receipt);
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
    return _confirm(response, submission, expectedCurrencyId);
  }

  Future<DraftReceipt> _confirm(Object? response, DraftSubmission submission,
      int expectedCurrencyId) async {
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
