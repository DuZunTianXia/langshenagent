import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:langshenagent/kernel/codebuddy/codebuddy_accounts.dart';
import 'package:langshenagent/kernel/codebuddy/codebuddy_ipv6_proxy_io.dart';

void main() {
  test('isValidIpv6Spec validates single IPv6, CIDR, and lists', () {
    expect(isValidIpv6Spec('2001:db8::1'), isTrue);
    expect(isValidIpv6Spec('2001:db8:abcd:1234::/64'), isTrue);
    expect(isValidIpv6Spec('2001:db8::1, 2001:db8::2\n2001:db8:1::/64'), isTrue);
    expect(isValidIpv6Spec(''), isFalse);
    expect(isValidIpv6Spec('1.2.3.4'), isFalse);
    expect(isValidIpv6Spec('2001:db8::/129'), isFalse);
    expect(isValidIpv6Spec('not-an-ip'), isFalse);
  });

  test('pickRandomIpv6FromSpec preserves /64 prefix and avoids collisions', () {
    final rng = math.Random(42);
    final generated = <String>{};
    for (var i = 0; i < 10; i++) {
      final ip = pickRandomIpv6FromSpec(
        '2001:db8:abcd:1234::/64',
        avoid: generated,
        random: rng,
      );
      expect(ip, isNotNull);
      final parsed = InternetAddress(ip!);
      expect(parsed.type, InternetAddressType.IPv6);
      final base = InternetAddress('2001:db8:abcd:1234::');
      expect(parsed.rawAddress.sublist(0, 8), base.rawAddress.sublist(0, 8));
      expect(generated.add(ip), isTrue);
    }

    // Exact address list avoids already-used entry.
    final second = pickRandomIpv6FromSpec(
      '2001:db8::1\n2001:db8::2',
      avoid: {'2001:db8::1'},
      random: rng,
    );
    expect(second, '2001:db8::2');
  });

  test('CodeBuddyAccountsStore assigns unique IPv6 addresses across accounts', () {
    final store = CodeBuddyAccountsStore(persist: false);
    store.upsertAccount(
      const CodeBuddyAccount(
        id: 'a1',
        accessToken: 't1',
        nickname: 'One',
        variant: CodeBuddyVariant.cn,
      ),
    );
    store.upsertAccount(
      const CodeBuddyAccount(
        id: 'a2',
        accessToken: 't2',
        nickname: 'Two',
        variant: CodeBuddyVariant.cn,
      ),
    );
    store.setIpv6Prefix('2001:db8:abcd::/64');
    final assigned = store.assignRandomIpv6ToAll();
    expect(assigned, 2);

    final ip1 = store.accounts[0].ipv6;
    final ip2 = store.accounts[1].ipv6;
    expect(ip1, isNotNull);
    expect(ip2, isNotNull);
    expect(ip1, isNot(ip2));

    // Upserting refreshed token preserves assigned IPv6.
    store.upsertAccount(
      const CodeBuddyAccount(
        id: 'a1',
        accessToken: 't1-new',
        nickname: 'One',
        variant: CodeBuddyVariant.cn,
      ),
    );
    expect(store.accounts[0].ipv6, ip1);
  });

  test('CodeBuddyIpv6Proxy forwards HTTP CONNECT over bound IPv6 loopback', () async {
    final echo = await ServerSocket.bind(InternetAddress.loopbackIPv6, 0);
    addTearDown(echo.close);
    echo.listen((sock) async {
      final data = await sock.first;
      sock.add(data);
      await sock.flush();
      await sock.close();
    });

    final proxy = await CodeBuddyIpv6Proxy.start('::1');
    addTearDown(proxy.close);

    final client = await Socket.connect('127.0.0.1', proxy.port);
    addTearDown(client.destroy);
    client.add(ascii.encode('CONNECT [::1]:${echo.port} HTTP/1.1\r\nHost: [::1]:${echo.port}\r\n\r\n'));

    final buf = <int>[];
    await for (final chunk in client) {
      buf.addAll(chunk);
      final text = ascii.decode(buf, allowInvalid: true);
      if (text.contains('\r\n\r\n')) {
        expect(text, startsWith('HTTP/1.1 200 Connection Established'));
        break;
      }
      if (buf.length > 4096) break;
    }
    client.add(ascii.encode('ping-ipv6'));
    await client.flush();
    await client.close();
  });
}
