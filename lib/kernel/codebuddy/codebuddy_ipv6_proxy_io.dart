import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// Local HTTP CONNECT proxy bound to `127.0.0.1:0` whose outbound sockets bind
/// to a specific local IPv6 [sourceAddress].
///
/// CodeBuddy CLI (`codebuddy --acp`) is a Node.js subprocess that honors
/// `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` but has no env var to select an
/// outbound source IPv6 address. Running a lightweight loopback CONNECT relay
/// per assigned IPv6 lets every account exit from its own IPv6 without
/// external proxy software.
class CodeBuddyIpv6Proxy {
  CodeBuddyIpv6Proxy._(this.sourceAddress, this._server);

  final InternetAddress sourceAddress;
  final ServerSocket _server;
  bool _closed = false;

  int get port => _server.port;

  String get proxyUrl => 'http://127.0.0.1:$port';

  static Future<CodeBuddyIpv6Proxy> start(String ipv6) async {
    final parsed = InternetAddress.tryParse(ipv6.trim());
    if (parsed == null || parsed.type != InternetAddressType.IPv6) {
      throw ArgumentError.value(ipv6, 'ipv6', 'Not a valid IPv6 address');
    }
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = CodeBuddyIpv6Proxy._(parsed, server);
    unawaited(proxy._serve());
    return proxy;
  }

  Future<void> _serve() async {
    try {
      await for (final client in _server) {
        if (_closed) {
          client.destroy();
          break;
        }
        unawaited(_handleClient(client));
      }
    } on Object {
      // Server closed.
    }
  }

  Future<void> _handleClient(Socket client) async {
    Socket? upstream;
    try {
      final headerBytes = <int>[];
      final reader = StreamIterator<Uint8List>(client);
      // Read HTTP CONNECT request headers until CRLF CRLF (cap at 16 KiB).
      var headerEnd = -1;
      while (headerEnd < 0 && await reader.moveNext()) {
        headerBytes.addAll(reader.current);
        headerEnd = _indexOfHeaderEnd(headerBytes);
        if (headerBytes.length > 16384) {
          await _writeAndClose(client, 'HTTP/1.1 431 Request Header Fields Too Large\r\n\r\n');
          return;
        }
      }
      if (headerEnd < 0) {
        client.destroy();
        return;
      }

      final headerText = ascii.decode(
        headerBytes.sublist(0, headerEnd),
        allowInvalid: true,
      );
      final firstLine = headerText.split('\r\n').firstOrNull?.trim() ?? '';
      final parts = firstLine.split(RegExp(r'\s+'));
      if (parts.length < 2 || parts[0].toUpperCase() != 'CONNECT') {
        await _writeAndClose(client, 'HTTP/1.1 405 Method Not Allowed\r\n\r\n');
        return;
      }

      final target = _parseAuthority(parts[1]);
      if (target == null) {
        await _writeAndClose(client, 'HTTP/1.1 400 Bad Request\r\n\r\n');
        return;
      }

      Socket? connected;
      final addr = await _resolveIpv6Target(target.host);
      if (addr != null) {
        try {
          connected = await Socket.connect(
            addr,
            target.port,
            sourceAddress: sourceAddress,
            timeout: const Duration(seconds: 8),
          );
        } on Object {
          // Fall back to default dual-stack/IPv4 route below.
        }
      }
      // Target host has no IPv6 (AAAA) record or IPv6 outbound failed:
      // seamlessly fall back to a normal direct connection instead of 502.
      connected ??= await Socket.connect(
        target.host,
        target.port,
        timeout: const Duration(seconds: 15),
      );
      upstream = connected;

      client.add(ascii.encode('HTTP/1.1 200 Connection Established\r\n\r\n'));
      final extraStart = headerEnd + 4;
      if (extraStart < headerBytes.length) {
        upstream.add(headerBytes.sublist(extraStart));
      }

      final cToU = () async {
        try {
          while (await reader.moveNext()) {
            upstream?.add(reader.current);
          }
          await upstream?.flush();
        } on Object {
          // Ignore broken pipe.
        } finally {
          upstream?.destroy();
        }
      }();

      final uToC = () async {
        try {
          await for (final chunk in upstream!) {
            client.add(chunk);
          }
          await client.flush();
        } on Object {
          // Ignore broken pipe.
        } finally {
          client.destroy();
        }
      }();

      await Future.wait([cToU, uToC]);
    } on Object {
      upstream?.destroy();
      try {
        await _writeAndClose(client, 'HTTP/1.1 502 Bad Gateway\r\n\r\n');
      } on Object {
        client.destroy();
      }
    }
  }

  Future<InternetAddress?> _resolveIpv6Target(String host) async {
    final literal = InternetAddress.tryParse(host);
    if (literal != null) {
      return literal.type == InternetAddressType.IPv6 ? literal : null;
    }
    final results = await InternetAddress.lookup(
      host,
      type: InternetAddressType.IPv6,
    ).timeout(const Duration(seconds: 10));
    return results.isEmpty ? null : results.first;
  }

  static int _indexOfHeaderEnd(List<int> bytes) {
    for (var i = 0; i <= bytes.length - 4; i++) {
      if (bytes[i] == 13 &&
          bytes[i + 1] == 10 &&
          bytes[i + 2] == 13 &&
          bytes[i + 3] == 10) {
        return i;
      }
    }
    return -1;
  }

  static ({String host, int port})? _parseAuthority(String authority) {
    final trimmed = authority.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.startsWith('[')) {
      final close = trimmed.indexOf(']');
      if (close <= 1) return null;
      final host = trimmed.substring(1, close);
      final rest = trimmed.substring(close + 1);
      if (!rest.startsWith(':')) return null;
      final port = int.tryParse(rest.substring(1));
      if (port == null || port <= 0 || port > 65535) return null;
      return (host: host, port: port);
    }
    final colon = trimmed.lastIndexOf(':');
    if (colon <= 0) return null;
    final host = trimmed.substring(0, colon);
    final port = int.tryParse(trimmed.substring(colon + 1));
    if (port == null || port <= 0 || port > 65535) return null;
    return (host: host, port: port);
  }

  static Future<void> _writeAndClose(Socket socket, String response) async {
    try {
      socket.add(ascii.encode(response));
      await socket.flush();
    } finally {
      socket.destroy();
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _server.close();
  }
}

final Map<String, CodeBuddyIpv6Proxy> _proxies = {};
final Map<String, Future<CodeBuddyIpv6Proxy>> _starting = {};

String? _normalizeIpv6(String raw) {
  final addr = InternetAddress.tryParse(raw.trim());
  if (addr == null || addr.type != InternetAddressType.IPv6) return null;
  return addr.address;
}

/// Returns a cached local HTTP CONNECT proxy URL for [ipv6] if already started.
String? cachedIpv6ProxyUrl(String ipv6) {
  final norm = _normalizeIpv6(ipv6);
  if (norm == null) return null;
  return _proxies[norm]?.proxyUrl;
}

/// Starts (or reuses) a local HTTP CONNECT proxy bound to [ipv6] and returns
/// its `http://127.0.0.1:<port>` URL.
Future<String?> ensureIpv6ProxyUrl(String ipv6) async {
  final norm = _normalizeIpv6(ipv6);
  if (norm == null) return null;
  if (_proxies[norm] case final existing?) return existing.proxyUrl;
  final pending = _starting.putIfAbsent(
    norm,
    () => CodeBuddyIpv6Proxy.start(norm),
  );
  try {
    final started = await pending;
    _proxies[norm] = started;
    return started.proxyUrl;
  } finally {
    if (identical(_starting[norm], pending)) _starting.remove(norm);
  }
}

/// Closes any running IPv6 proxies whose address is not in [keep].
Future<void> closeUnusedIpv6Proxies(Set<String> keep) async {
  final normalizedKeep = {
    for (final raw in keep)
      if (_normalizeIpv6(raw) case final n?) n,
  };
  final toClose = <CodeBuddyIpv6Proxy>[];
  _proxies.removeWhere((addr, proxy) {
    if (normalizedKeep.contains(addr)) return false;
    toClose.add(proxy);
    return true;
  });
  for (final proxy in toClose) {
    await proxy.close();
  }
}

/// Stops all running local IPv6 proxies.
Future<void> closeAllIpv6Proxies() => closeUnusedIpv6Proxies(const {});

/// Discovered global unicast IPv6 status on the local machine.
class DiscoveredIpv6Status {
  const DiscoveredIpv6Status({
    this.addresses = const [],
    this.expandedAddresses = const [],
    this.interfaceName,
    this.prefix64,
  });

  final List<String> addresses;
  final List<String> expandedAddresses;
  final String? interfaceName;
  final String? prefix64;

  bool get hasIpv6 => addresses.isNotEmpty;
  bool get canExpand =>
      hasIpv6 &&
      interfaceName != null &&
      interfaceName!.isNotEmpty &&
      prefix64 != null &&
      prefix64!.isNotEmpty;
}

String? _expandedInterface;
final List<String> _expandedAddresses = [];

/// Whether [addr] is a global unicast IPv6 address (`2000::/3`).
bool _isGlobalUnicastIpv6(InternetAddress addr) {
  if (addr.type != InternetAddressType.IPv6) return false;
  if (addr.isLoopback || addr.isLinkLocal || addr.isMulticast) return false;
  final bytes = addr.rawAddress;
  if (bytes.length != 16) return false;
  // IANA global unicast range: 2000::/3 (top 3 bits == 001).
  return (bytes[0] & 0xE0) == 0x20;
}

String _prefix64Of(InternetAddress addr) {
  final bytes = Uint8List(16);
  bytes.setRange(0, 8, addr.rawAddress.sublist(0, 8));
  return '${InternetAddress.fromRawAddress(bytes).address}/64';
}

/// Discovers global unicast IPv6 addresses and the primary `/64` prefix on
/// this machine without requiring manual input (mirrors SteamRegisterWails'
/// `outlook_ipv6_pool.go`).
Future<DiscoveredIpv6Status> discoverLocalIpv6Status() async {
  final seen = <String>{};
  final addresses = <String>[];
  String? ifaceName;
  String? prefix64;

  try {
    final interfaces = await NetworkInterface.list(
      includeLoopback: false,
      type: InternetAddressType.IPv6,
    );
    for (final iface in interfaces) {
      for (final addr in iface.addresses) {
        if (!_isGlobalUnicastIpv6(addr)) continue;
        final norm = addr.address;
        if (seen.add(norm)) {
          addresses.add(norm);
          ifaceName ??= iface.name;
          prefix64 ??= _prefix64Of(addr);
        }
      }
    }
  } on Object {
    // Ignore interface query failures.
  }

  // On macOS/Linux, double-check `ifconfig` to skip deprecated addresses when
  // possible or if `NetworkInterface.list` missed any interface.
  if (addresses.isEmpty && Platform.isMacOS) {
    try {
      final res = await Process.run('/sbin/ifconfig', const []);
      if (res.exitCode == 0) {
        String? currentIface;
        for (final line in '${res.stdout}'.split('\n')) {
          if (!line.startsWith('\t') && !line.startsWith(' ') && line.contains(':')) {
            currentIface = line.split(':').first.trim();
            continue;
          }
          final trimmed = line.trim();
          if (!trimmed.startsWith('inet6 ')) continue;
          if (trimmed.contains('deprecated')) continue;
          final parts = trimmed.split(RegExp(r'\s+'));
          if (parts.length < 2) continue;
          final rawIp = parts[1].split('%').first;
          final addr = InternetAddress.tryParse(rawIp);
          if (addr == null || !_isGlobalUnicastIpv6(addr)) continue;
          final norm = addr.address;
          if (seen.add(norm)) {
            addresses.add(norm);
            ifaceName ??= currentIface;
            prefix64 ??= _prefix64Of(addr);
          }
        }
      }
    } on Object {
      // Ignore ifconfig failures.
    }
  }

  return DiscoveredIpv6Status(
    addresses: addresses,
    expandedAddresses: List.unmodifiable(_expandedAddresses),
    interfaceName: ifaceName,
    prefix64: prefix64,
  );
}

String _shellQuote(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";

/// Temporarily adds [count] random IPv6 addresses in the machine's discovered
/// `/64` prefix so multiple accounts can each use a distinct outbound IPv6.
/// Temporary aliases disappear automatically on reboot.
Future<({DiscoveredIpv6Status status, int added, String? error})>
expandLocalIpv6(int count) async {
  final targetCount = count.clamp(1, 100);
  final current = await discoverLocalIpv6Status();
  if (!current.canExpand) {
    return (
      status: current,
      added: 0,
      error: '当前设备未检测到可用的公网 IPv6 /64 前缀',
    );
  }
  final iface = current.interfaceName!;
  final prefix64 = current.prefix64!;
  final avoid = {...current.addresses};
  final newAddrs = <String>[];
  final rng = math.Random.secure();
  for (var i = 0; i < targetCount; i++) {
    final ip = pickRandomIpv6FromSpec(prefix64, avoid: avoid, random: rng);
    if (ip == null) break;
    avoid.add(ip);
    newAddrs.add(ip);
  }
  if (newAddrs.isEmpty) {
    return (status: current, added: 0, error: '无法在 $prefix64 下生成新的 IPv6 地址');
  }

  final err = await _addLocalIpv6AddressesOs(iface, newAddrs);
  if (err != null) {
    return (status: current, added: 0, error: err);
  }
  _expandedInterface = iface;
  _expandedAddresses.addAll(newAddrs);
  // Allow kernel DAD (Duplicate Address Detection) to settle.
  await Future<void>.delayed(const Duration(milliseconds: 1200));
  final updated = await discoverLocalIpv6Status();
  return (status: updated, added: newAddrs.length, error: null);
}

/// Removes temporary IPv6 aliases added during this run by [expandLocalIpv6].
Future<({DiscoveredIpv6Status status, int removed, String? error})>
cleanupExpandedIpv6() async {
  final iface = _expandedInterface;
  final toRemove = List<String>.from(_expandedAddresses);
  if (iface == null || toRemove.isEmpty) {
    return (
      status: await discoverLocalIpv6Status(),
      removed: 0,
      error: null,
    );
  }
  final err = await _removeLocalIpv6AddressesOs(iface, toRemove);
  if (err != null) {
    return (
      status: await discoverLocalIpv6Status(),
      removed: 0,
      error: err,
    );
  }
  _expandedAddresses.clear();
  _expandedInterface = null;
  return (
    status: await discoverLocalIpv6Status(),
    removed: toRemove.length,
    error: null,
  );
}

Future<String?> _addLocalIpv6AddressesOs(
  String iface,
  List<String> addrs,
) async {
  try {
    if (Platform.isMacOS) {
      final cmds = [
        for (final ip in addrs)
          '/sbin/ifconfig ${_shellQuote(iface)} inet6 $ip prefixlen 64 alias',
      ].join(' && ');
      final script =
          'do shell script "${cmds.replaceAll('"', '\\"')}" with administrator privileges';
      final res = await Process.run('osascript', ['-e', script]);
      if (res.exitCode != 0) {
        return '添加临时 IPv6 失败：${'${res.stderr}'.trim()}';
      }
      return null;
    }
    if (Platform.isLinux) {
      for (final ip in addrs) {
        final res = await Process.run('ip', ['-6', 'addr', 'add', '$ip/64', 'dev', iface]);
        if (res.exitCode != 0) {
          return '添加临时 IPv6 失败：${'${res.stderr}'.trim()}';
        }
      }
      return null;
    }
    if (Platform.isWindows) {
      for (final ip in addrs) {
        final res = await Process.run(
          'netsh',
          ['interface', 'ipv6', 'add', 'address', iface, ip, 'store=active'],
        );
        if (res.exitCode != 0) {
          return '添加临时 IPv6 失败（请以管理员权限运行）：${'${res.stderr}${res.stdout}'.trim()}';
        }
      }
      return null;
    }
    return '当前操作系统不支持自动添加 IPv6';
  } on Object catch (e) {
    return '添加临时 IPv6 异常：$e';
  }
}

Future<String?> _removeLocalIpv6AddressesOs(
  String iface,
  List<String> addrs,
) async {
  try {
    if (Platform.isMacOS) {
      final cmds = [
        for (final ip in addrs)
          '/sbin/ifconfig ${_shellQuote(iface)} inet6 $ip -alias',
      ].join(' ; ');
      final script =
          'do shell script "${cmds.replaceAll('"', '\\"')}" with administrator privileges';
      final res = await Process.run('osascript', ['-e', script]);
      if (res.exitCode != 0) {
        return '清理临时 IPv6 失败：${'${res.stderr}'.trim()}';
      }
      return null;
    }
    if (Platform.isLinux) {
      for (final ip in addrs) {
        await Process.run('ip', ['-6', 'addr', 'del', '$ip/64', 'dev', iface]);
      }
      return null;
    }
    if (Platform.isWindows) {
      for (final ip in addrs) {
        await Process.run(
          'netsh',
          ['interface', 'ipv6', 'delete', 'address', iface, ip, 'store=active'],
        );
      }
      return null;
    }
    return null;
  } on Object catch (e) {
    return '清理临时 IPv6 异常：$e';
  }
}

/// Splits a user-entered IPv6 specification (newline/comma/semicolon/whitespace
/// separated IPv6 addresses and/or CIDRs such as `2001:db8::/64`).
List<String> _splitIpv6Entries(String spec) => [
  for (final part in spec.split(RegExp(r'[\s,;]+')))
    if (part.trim().isNotEmpty) part.trim(),
];

/// Returns whether [value] contains at least one valid IPv6 address or CIDR.
bool isValidIpv6Spec(String value) {
  final entries = _splitIpv6Entries(value);
  if (entries.isEmpty) return false;
  return entries.every(_isValidEntry);
}

bool _isValidEntry(String entry) {
  final slash = entry.indexOf('/');
  if (slash < 0) return _normalizeIpv6(entry) != null;
  final addrPart = entry.substring(0, slash).trim();
  final prefixPart = entry.substring(slash + 1).trim();
  final prefix = int.tryParse(prefixPart);
  return _normalizeIpv6(addrPart) != null &&
      prefix != null &&
      prefix >= 1 &&
      prefix <= 128;
}

/// Picks a random IPv6 address from [spec] (single CIDR like
/// `2001:db8:1234::/64`, or a list of IPv6 addresses/CIDRs), avoiding [avoid]
/// when possible.
String? pickRandomIpv6FromSpec(
  String spec, {
  Set<String> avoid = const {},
  math.Random? random,
}) {
  final entries = _splitIpv6Entries(spec).where(_isValidEntry).toList();
  if (entries.isEmpty) return null;
  final rng = random ?? math.Random.secure();
  final normalizedAvoid = {
    for (final raw in avoid)
      if (_normalizeIpv6(raw) case final n?) n,
  };

  // Try picking a non-colliding IPv6 first.
  for (var attempt = 0; attempt < 32; attempt++) {
    final entry = entries[rng.nextInt(entries.length)];
    final candidate = _generateFromEntry(entry, rng);
    if (candidate != null && !normalizedAvoid.contains(candidate)) {
      return candidate;
    }
  }
  // Fall back to any valid candidate if the pool is exhausted.
  final entry = entries[rng.nextInt(entries.length)];
  return _generateFromEntry(entry, rng);
}

String? _generateFromEntry(String entry, math.Random rng) {
  final slash = entry.indexOf('/');
  if (slash < 0) return _normalizeIpv6(entry);
  final addr = InternetAddress.tryParse(entry.substring(0, slash).trim());
  final prefix = int.tryParse(entry.substring(slash + 1).trim());
  if (addr == null ||
      addr.type != InternetAddressType.IPv6 ||
      prefix == null ||
      prefix < 1 ||
      prefix > 128) {
    return null;
  }
  if (prefix == 128) return addr.address;

  final bytes = Uint8List.fromList(addr.rawAddress);
  final fullBytes = prefix ~/ 8;
  final remBits = prefix % 8;
  if (remBits > 0) {
    final keepMask = (0xFF << (8 - remBits)) & 0xFF;
    final randMask = (~keepMask) & 0xFF;
    bytes[fullBytes] = (bytes[fullBytes] & keepMask) | (rng.nextInt(256) & randMask);
  }
  for (var i = fullBytes + (remBits > 0 ? 1 : 0); i < 16; i++) {
    bytes[i] = rng.nextInt(256);
  }
  // Avoid all-zero host identifier (subnet-router anycast).
  var allZeroHost = remBits > 0 && (bytes[fullBytes] & ((1 << (8 - remBits)) - 1)) != 0 ? false : true;
  if (allZeroHost) {
    for (var i = fullBytes + (remBits > 0 ? 1 : 0); i < 16; i++) {
      if (bytes[i] != 0) {
        allZeroHost = false;
        break;
      }
    }
  }
  if (allZeroHost) bytes[15] = 1;
  return InternetAddress.fromRawAddress(bytes).address;
}
