// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openremote_app/lan_directory.dart';
import 'package:openremote_app/lan_identity.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('openremote_native/remote');
  const id = '0123456789abcdef0123456789abcdef';
  late SharedPreferences prefs;
  final calls = <MethodCall>[];
  final store = <String, String>{};
  bool locked = false;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    calls.clear();
    store.clear();
    locked = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          if (call.method == 'pairingServiceSupported') return true;
          final key =
              '${(call.arguments as Map)['purpose']}:${(call.arguments as Map)['slot']}';
          if (call.method == 'pairingServiceCertificate') {
            return locked ? null : 'public-der';
          }
          if (call.method == 'pairingServiceSign') return 'signature';
          if (call.method == 'pairingServiceAdopt' ||
              call.method == 'pairingServiceRestore') {
            return !locked;
          }
          if (locked) return call.method == 'unlockVaultRead' ? null : false;
          switch (call.method) {
            case 'unlockVaultRead':
              return store[key];
            case 'unlockVaultWrite':
              store[key] = (call.arguments as Map)['secret'] as String;
              return true;
            default:
              throw StateError(call.method);
          }
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test(
    'an unpaired Mac never requests an unlock credential on startup',
    () async {
      final key = LanIdentity(prefs, id, macOS: true);
      final seed = await key.load(hasPairs: false);
      expect(seed, matches(r'^[a-f0-9]{64}$'));
      expect(await key.load(hasPairs: false), seed);
      expect(calls, isEmpty);
      expect(prefs.getKeys(), isEmpty);
      await key.confirm();
      await key.confirm();
      expect(calls.single.method, 'unlockVaultWrite');
      expect((calls.single.arguments as Map)['purpose'], 'lan');
      expect(prefs.getString(prefs.getKeys().single), isNot(seed));
      final next = LanIdentity(prefs, id, macOS: true);
      expect(await next.load(hasPairs: true), seed);
      expect(calls.last.method, 'unlockVaultRead');
      locked = true;
      await expectLater(
        next.load(hasPairs: true),
        throwsA(isA<LanIdentityUnavailable>()),
      );
      expect(store.values.single, seed);
      expect(calls.last.method, 'unlockVaultRead');
    },
  );

  test('declined vault storage prevents approval and permits retry', () async {
    final key = LanIdentity(prefs, id, macOS: true);
    final seed = await key.load(hasPairs: false);
    locked = true;
    await expectLater(key.confirm(), throwsA(isA<LanIdentityUnavailable>()));
    expect(prefs.getKeys(), isEmpty);
    locked = false;
    await key.confirm();
    expect(store.values.single, seed);
  });

  for (final legacy in [true, false]) {
    test('service enrollment preserves old identity, legacy=$legacy', () async {
      const ref = 'lan.identity.mac.v1';
      const slot = 'abcdef01-2345-6789-abcd-ef0123456789';
      if (!legacy) await prefs.setString(ref, slot);
      final key = LanIdentity(prefs, id, macOS: true);
      final pin = 'b' * 64;
      locked = true;
      expect(await key.setService(true, pin, 'approve'), isFalse);
      expect(key.servicePin, isNull);
      locked = false;
      expect(await key.setService(true, pin, 'approve'), isTrue);
      expect(calls.last.arguments['managed'], !legacy);
      expect(
        calls.last.arguments['slot'],
        legacy ? '01234567-89ab-cdef-0123-456789abcdef' : slot,
      );
      expect(calls.last.arguments.containsKey('secret'), isFalse);
      final next = LanIdentity(prefs, id, macOS: true);
      expect(next.servicePin, pin);
      expect(await next.certificate(pin), 'public-der');
      expect(await next.sign(pin, 'challenge'), 'signature');
      locked = true;
      await expectLater(
        next.certificate(pin),
        throwsA(isA<LanIdentityUnavailable>()),
      );
      await expectLater(
        next.load(hasPairs: true),
        throwsA(isA<LanIdentityUnavailable>()),
      );
      expect(await next.setService(false, pin, 'approve'), isFalse);
      expect(next.servicePin, pin);
      locked = false;
      expect(await next.setService(false, pin, 'approve'), isTrue);
      expect(next.servicePin, isNull);
      expect(prefs.getString(ref), legacy ? null : slot);
      expect(calls.any((c) => c.method.startsWith('unlockVault')), isFalse);
    });
  }

  testWidgets('a cold service retries only the pinned identity and backs off', (
    tester,
  ) async {
    const ref = 'lan.identity.service.v1';
    final pin = 'b' * 64;
    await prefs.setString(ref, pin);
    locked = true;
    final directory = LanDirectory(() {});
    try {
      await directory.start(
        prefs,
        LocalDevice(id: id, name: 'Host', platform: 'macos'),
      );
      int attempts() =>
          calls.where((c) => c.method == 'pairingServiceCertificate').length;
      var count = 1;
      expect(attempts(), count);
      for (final seconds in [1, 2, 4, 8, 16, 30, 30]) {
        await tester.pump(Duration(milliseconds: 1000 * seconds - 1));
        expect(attempts(), count);
        await tester.pump(const Duration(milliseconds: 1));
        expect(attempts(), ++count);
        expect(directory.identityUnavailable, isTrue);
        expect(directory.ready, isFalse);
        expect(calls.last.arguments['pin'], pin);
      }
      // A pending service retry cannot use a replacement identity or
      // silently switch to the interactive vault.
      await prefs.remove(ref);
      await tester.pump(const Duration(seconds: 31));
      expect(attempts(), count);
      expect(calls.any((c) => c.method.startsWith('unlockVault')), isFalse);
    } finally {
      directory.dispose();
    }
  }, skip: !Platform.isMacOS);

  test('legacy paired identities are read without replacement', () async {
    final existing = LanIdentity(prefs, id, macOS: true);
    await expectLater(
      existing.load(hasPairs: true),
      throwsA(isA<LanIdentityUnavailable>()),
    );
    expect(calls.single.method, 'unlockVaultRead');
    final seed = 'e' * 64;
    store['null:01234567-89ab-cdef-0123-456789abcdef'] = seed;
    expect(await existing.load(hasPairs: true), seed);
    expect(store, hasLength(1));
  });

  test(
    'non-Mac installations retain their existing native vault slot',
    () async {
      final key = LanIdentity(prefs, id, macOS: false);
      final seed = await key.load(hasPairs: false);
      await key.confirm();
      expect(store['null:01234567-89ab-cdef-0123-456789abcdef'], seed);
      expect(prefs.getKeys(), isEmpty);
      expect(await key.load(hasPairs: true), seed);
    },
  );
}
