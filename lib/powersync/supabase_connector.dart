import 'package:powersync/powersync.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'config.dart';

/// Bridges PowerSync's local CRUD queue to Supabase's PostgREST API and
/// authenticates sync sessions with a per-user Supabase Auth JWT.
///
/// Identity story: every device gets its own anonymous Supabase user (created
/// on first launch via [SupabaseClient.auth.signInAnonymously]). PowerSync's
/// "Use Supabase Auth" mode validates the JWT against the Supabase JWT secret,
/// and our scoped sync rules use `auth.user_id()` to filter rows down to the
/// owner. RLS on `rounds`/`scores` enforces the same scope on the write path.
class SupabaseConnector extends PowerSyncBackendConnector {
  SupabaseClient get _supabase => Supabase.instance.client;

  @override
  Future<PowerSyncCredentials?> fetchCredentials() async {
    if (!isPowerSyncConfigured) {
      return null;
    }

    var session = _supabase.auth.currentSession;
    if (session == null || session.isExpired) {
      try {
        await _supabase.auth.refreshSession();
      } catch (_) {
        // Refresh can fail (e.g. anonymous user lost on server); fall back to
        // creating a fresh anonymous session so we never block sync.
        final res = await _supabase.auth.signInAnonymously();
        session = res.session;
      }
      session ??= _supabase.auth.currentSession;
    }
    if (session == null) {
      return null;
    }

    final exp = session.expiresAt;
    return PowerSyncCredentials(
      endpoint: powerSyncUrl,
      token: session.accessToken,
      userId: session.user.id,
      expiresAt: exp == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(exp * 1000),
    );
  }

  @override
  Future<void> uploadData(PowerSyncDatabase database) async {
    final transaction = await database.getNextCrudTransaction();
    if (transaction == null) {
      return;
    }

    final ownerId = _supabase.auth.currentUser?.id;
    CrudEntry? lastOp;
    try {
      for (final op in transaction.crud) {
        lastOp = op;
        final table = _supabase.from(op.table);

        switch (op.op) {
          case UpdateType.put:
            // Defensive: stamp owner_id at upload time too, so a buggy UI write
            // can't produce a row that RLS will reject.
            final payload = <String, dynamic>{
              ...?op.opData,
              'id': op.id,
              'owner_id': ?ownerId,
            };
            await table.upsert(payload);
            break;
          case UpdateType.patch:
            await table.update(op.opData!).eq('id', op.id);
            break;
          case UpdateType.delete:
            await table.delete().eq('id', op.id);
            break;
        }
      }

      await transaction.complete();
    } catch (e) {
      // Throwing causes PowerSync to retry the transaction after the configured
      // backoff. Log the offending op so we can debug schema mismatches.
      // ignore: avoid_print
      print('PowerSync upload failed on $lastOp: $e');
      rethrow;
    }
  }
}
