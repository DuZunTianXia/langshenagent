import 'package:bao_remote/acp.dart' as acp;

import 'agy_accounts_store.dart';
import 'agy_runtime_stub.dart'
    if (dart.library.io) 'agy_runtime_io.dart'
    as platform;

export 'package:bao_remote/acp.dart'
    show AgyModel, AgyUnavailable, agyEfforts, agyHello, parseAgyModels;
export 'agy_accounts_store.dart'
    show AgyAccountSlot, AgyAccountStore, AgyImportedAccount, AgyQuotaTile;

/// Result of checking whether a system/global proxy or TUN VPN mode might
/// override or conflict with an account's dedicated Antigravity proxy.
class AgyProxyCheck {
  const AgyProxyCheck({
    required this.hasConflict,
    required this.summary,
    this.tunDetected = false,
    this.globalProxy,
    this.directIp,
    this.proxyIp,
  });

  final bool hasConflict;
  final String summary;
  final bool tunDetected;
  final String? globalProxy;
  final String? directIp;
  final String? proxyIp;
}

/// Handle for a manual (copy-URL / paste-code) Antigravity sign-in session.
abstract interface class AgyManualSignIn {
  /// Emits the OAuth URL printed by `agy acp --login`.
  Stream<String> get urls;

  /// Sends an authorization code (or full callback URL containing `code=`)
  /// to the running `agy` login process.
  Future<void> submitCode(String input);

  /// Completes when sign-in succeeds; throws [AgyUnavailable] on failure.
  Future<void> get done;

  /// Aborts the sign-in process.
  void cancel();
}

/// Google's Antigravity CLI (`agy`) as LangshenAgent runs it: extends the
/// pure-Dart [acp.AgyRuntime] interface with this machine's [local] singleton.
abstract interface class AgyRuntime implements acp.AgyRuntime {
  /// This machine's.
  static AgyRuntime get local => _local ??= platform.localAgyRuntime();
  static AgyRuntime? _local;

  /// Uses [runtime] in place of this machine's, e.g. a fake under test.
  static set local(AgyRuntime runtime) => _local = runtime;

  /// Optional dedicated proxy URL for Antigravity (overrides global proxy
  /// when non-empty). Wired from the Antigravity provider's settings.
  static String? Function()? proxyOverride;

  /// Starts a manual sign-in session (`agy acp --login`) that prints an OAuth
  /// URL for the user to open anywhere and accepts a pasted code or callback.
  Future<AgyManualSignIn> startManualSignIn();

  /// Drops any pre-warmed spare `agy` process so new settings (such as a
  /// changed proxy or switched account) take effect immediately.
  void resetSpare();

  /// Saved Antigravity account slots (multi-account switching).
  List<AgyAccountSlot> get accounts;

  /// Currently active account slot id, or null when using the default home.
  String? get activeAccountId;

  /// Creates a new isolated account slot and switches to it.
  AgyAccountSlot addAccountSlot({required String label, String? email});

  /// Switches the active account slot to [id] and resets any spare process.
  bool switchAccount(String id);

  /// Removes account slot [id] and resets any spare process.
  void removeAccount(String id);

  /// Updates metadata (note, tags, proxy, label) on account [id].
  void updateAccount(
    String id,
    AgyAccountSlot Function(AgyAccountSlot current) transform,
  );

  /// Refreshes plan tier and model quota percentages for account [id] using
  /// its stored refresh token (through its dedicated proxy if configured).
  Future<AgyAccountSlot?> refreshAccountQuota(String id);

  /// Tests whether [rawProxy] is reachable for Antigravity endpoints and
  /// returns `(ok, message, latencyMs)`.
  Future<({bool ok, String message, int? latencyMs})> testProxy(
    String rawProxy,
  );

  /// Detects whether a global/system proxy or TUN VPN (e.g. 198.18.x.x) is
  /// active and may hijack [dedicatedProxy]. When [probeExitIp] is true,
  /// also compares real exit IPs (direct vs dedicated proxy).
  Future<AgyProxyCheck> checkProxyConflict({
    String? dedicatedProxy,
    bool probeExitIp = false,
  });

  /// Imports accounts from `cockpit-tools`-compatible JSON and returns the
  /// number of accounts imported/updated.
  int importAccountsJson(String raw);

  /// Exports saved accounts (or only [ids]) as `cockpit-tools`-compatible JSON.
  String exportAccountsJson({Set<String>? ids});

  /// Background auto-refresh interval for account quotas in minutes (0 = off).
  int get autoRefreshMinutes;

  /// Updates [autoRefreshMinutes] and starts/stops the background timer.
  void setAutoRefreshMinutes(int minutes);

  /// Fires whenever account list, active slot, or quotas change (including
  /// background auto-refresh ticks).
  Stream<void> get onAccountsChanged;
}

/// The local Antigravity `brain/` directory, where native swarm state lives;
/// null on platforms without a local runtime.
String? agyLocalBrainDir() => platform.localAgyBrainDir();
