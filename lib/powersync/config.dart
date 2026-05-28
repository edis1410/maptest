/// Compile-time configuration for Supabase + PowerSync.
///
/// All values are passed in via `--dart-define=KEY=value` at build/run time, so
/// no secrets are committed to source. See `README.md` for the run command.
library;

const supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const supabaseAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');

/// PowerSync instance URL, e.g.
/// `https://<instance-id>.powersync.journeyapps.com`.
const powerSyncUrl = String.fromEnvironment('POWERSYNC_URL');

bool get isPowerSyncConfigured =>
    supabaseUrl.isNotEmpty &&
    supabaseAnonKey.isNotEmpty &&
    powerSyncUrl.isNotEmpty;
