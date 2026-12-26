import 'dart:math' as math;

/// Stub for non-IO platforms (web): IPv6 source-address proxy binding requires
/// raw sockets (`dart:io`).
String? pickRandomIpv6FromSpec(
  String spec, {
  Set<String> avoid = const {},
  math.Random? random,
}) => null;

/// Returns whether [value] is a valid IPv6 address or CIDR prefix.
bool isValidIpv6Spec(String value) => false;

/// Always returns null on non-IO platforms.
String? cachedIpv6ProxyUrl(String ipv6) => null;

/// Always returns null on non-IO platforms.
Future<String?> ensureIpv6ProxyUrl(String ipv6) async => null;

/// No-op on non-IO platforms.
Future<void> closeUnusedIpv6Proxies(Set<String> keep) async {}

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

/// Discovers global unicast IPv6 addresses on the local machine.
Future<DiscoveredIpv6Status> discoverLocalIpv6Status() async =>
    const DiscoveredIpv6Status();

/// Temporarily adds [count] random IPv6 addresses in the discovered `/64`.
Future<({DiscoveredIpv6Status status, int added, String? error})>
expandLocalIpv6(int count) async => (
  status: const DiscoveredIpv6Status(),
  added: 0,
  error: '当前平台不支持自动扩容 IPv6',
);

/// Removes temporary IPv6 addresses previously added by [expandLocalIpv6].
Future<({DiscoveredIpv6Status status, int removed, String? error})>
cleanupExpandedIpv6() async => (
  status: const DiscoveredIpv6Status(),
  removed: 0,
  error: null,
);

/// No-op on non-IO platforms.
Future<void> closeAllIpv6Proxies() async {}
