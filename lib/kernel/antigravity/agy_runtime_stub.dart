import '../acp/acp_connection.dart';
import 'agy_runtime.dart';

/// No processes here (the web): agy never runs.
AgyRuntime localAgyRuntime() => const _NoAgy();

String? localAgyBrainDir() => null;

class _NoAgy implements AgyRuntime {
  const _NoAgy();

  static const _unavailable = AgyUnavailable(
    'Antigravity runs on the desktop only',
  );

  @override
  Future<String?> version() async => null;

  @override
  Future<String> latestVersion() => Future.error(_unavailable);

  @override
  Future<void> install({void Function(double progress)? onProgress}) =>
      Future.error(_unavailable);

  @override
  Future<AcpTransport> start(String cwd) => Future.error(_unavailable);

  @override
  void warm() {}

  @override
  Future<List<AgyModel>> models() => Future.error(_unavailable);

  @override
  Future<void> signIn({Future<void>? cancel}) => Future.error(_unavailable);

  @override
  Future<AgyManualSignIn> startManualSignIn() => Future.error(_unavailable);

  @override
  void resetSpare() {}

  @override
  List<AgyAccountSlot> get accounts => const [];

  @override
  String? get activeAccountId => null;

  @override
  AgyAccountSlot addAccountSlot({required String label, String? email}) =>
      throw _unavailable;

  @override
  bool switchAccount(String id) => false;

  @override
  void removeAccount(String id) {}

  @override
  void updateAccount(
    String id,
    AgyAccountSlot Function(AgyAccountSlot current) transform,
  ) {}

  @override
  Future<AgyAccountSlot?> refreshAccountQuota(String id) async => null;

  @override
  Future<({bool ok, String message, int? latencyMs})> testProxy(
    String rawProxy,
  ) async => (ok: false, message: '当前平台不支持测试代理', latencyMs: null);

  @override
  Future<AgyProxyCheck> checkProxyConflict({
    String? dedicatedProxy,
    bool probeExitIp = false,
  }) async => const AgyProxyCheck(hasConflict: false, summary: '');

  @override
  int importAccountsJson(String raw) => throw _unavailable;

  @override
  String exportAccountsJson({Set<String>? ids}) => '[]';

  @override
  int get autoRefreshMinutes => 0;

  @override
  void setAutoRefreshMinutes(int minutes) {}

  @override
  Stream<void> get onAccountsChanged => const Stream.empty();

  @override
  Future<void> signOut() => Future.error(_unavailable);

  @override
  Future<void> deleteSession(String sessionId) async {}

  @override
  Future<void> stopAll() async {}
}
