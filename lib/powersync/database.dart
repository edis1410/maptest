import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:powersync/powersync.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'config.dart';
import 'schema.dart';
import 'supabase_connector.dart';

/// Singleton handle to the local PowerSync database. Use [openAppDatabase]
/// once during `main()` before reading [db].
late PowerSyncDatabase db;

bool _initialized = false;

Future<void> openAppDatabase() async {
  if (_initialized) {
    return;
  }
  _initialized = true;

  final dir = await getApplicationSupportDirectory();
  final path = p.join(dir.path, 'maptest.db');

  db = PowerSyncDatabase(schema: appSchema, path: path);
  await db.initialize();

  if (!isPowerSyncConfigured) {
    return;
  }

  final auth = Supabase.instance.client.auth;

  // Make sure we have a Supabase user before opening the sync connection;
  // PowerSync's "Use Supabase Auth" mode rejects sessions without a user_id.
  if (auth.currentSession == null) {
    try {
      await auth.signInAnonymously();
    } catch (e) {
      // ignore: avoid_print
      print('Anonymous sign-in failed; PowerSync will stay disconnected: $e');
      return;
    }
  }

  await db.connect(connector: SupabaseConnector());

  // Re-bind sync state to auth lifecycle so a sign-out clears any cached rows
  // and a fresh sign-in immediately reconnects with the new identity.
  auth.onAuthStateChange.listen((event) async {
    switch (event.event) {
      case AuthChangeEvent.signedOut:
        await db.disconnectAndClear();
        break;
      case AuthChangeEvent.signedIn:
      case AuthChangeEvent.tokenRefreshed:
        if (event.session != null && !db.connected) {
          await db.connect(connector: SupabaseConnector());
        }
        break;
      default:
        break;
    }
  });
}
