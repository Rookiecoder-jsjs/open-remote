// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:openremote_app/pages/session/control_center.dart';
import 'package:openremote_app/pages/session/remote_models.dart';
import 'package:openremote_app/pages/session/session_displays.dart';
import 'package:openremote_app/pages/session/session_preferences.dart';
import 'package:openremote_app/strings.dart';
import 'package:openremote_ui/openremote_ui.dart' show ORMenuItem;
import 'package:shared_preferences/shared_preferences.dart';

Map<String, Object> screen(
  String id, {
  bool virtual = false,
  bool canRemove = false,
}) => {
  'id': id,
  'name': id,
  'width': 1920,
  'height': 1080,
  'virtual': virtual,
  'canRemove': canRemove,
  'canResize': virtual,
};

void main() {
  test('refresh fallback prefers a supported floor, otherwise the minimum', () {
    const select = VirtualDisplayMode.compatibleRate;
    expect(select(120000, [144000, 60000, 90000, 90000]), 90000);
    expect(select(120000, [240000, 144000, 165000]), 144000);
    expect(select(120000, [60000, 120000, 144000]), 120000);
    expect(select(60000, [60001, 59940]), 59940);
    expect(select(null, [120000, 60000]), 60000);
    expect(select(120000, [0, -1]), isNull);
    expect(select(120000, []), isNull);
  });

  testWidgets('physical resolution selects a compatible rate and notifies once', (tester) async {
    final notices = <String>[];
    final model = SessionDisplays(onNotice: (text, _) {
      notices.add(text);
      return null;
    });
    addTearDown(model.dispose);
    model.handle({
      'kind': 'display-list',
      'current': 'main',
      'displays': [{...screen('main'), 'refreshMilliHz': 60000}],
    });
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final modes = <String>[];
    final context = tester.element(find.byType(Scaffold));
    for (final rates in [[144000, 90000], [60000, 120000], <int>[]]) {
      await model.chooseResolution(context, (
        displayId: 'main', modeId: 'mode', pixels: const Size(2560, 1440),
        refreshRates: rates,
      ), modes.add);
    }
    expect(modes, ['mode@90000', 'mode@60000', 'mode']);
    expect(notices, ['This resolution doesn’t support 60 Hz. Refresh rate adjusted to 90 Hz.']);
  });

  test('display menu omits follow-local and exposes virtual ratio/device setup', () {
    final sent = <Map<String, Object>>[];
    final model = SessionDisplays(macHost: true)..send = sent.add;
    addTearDown(model.dispose);
    final strings = S.ofSystem;
    model.handle({
      'kind': 'display-list',
      'current': 'virtual',
      'maxVirtual': 4,
      'displays': [
        screen('physical'),
        {...screen('virtual', virtual: true, canRemove: true), 'systemScale': 200},
      ],
    });
    final items = model
        .menu(
          strings,
          stats: const RemoteStats(),
          nextShortcut: '',
          control: true,
          onResolution: (_) {},
          onPhysicalMode: (_) {},
          onCustomResolution: (_) {},
        )
        .whereType<ORMenuItem>()
        .toList();
    expect(items.any((i) => i.label == '跟随本机' || i.label == 'Match this device'), isFalse);
    final setup = items.singleWhere((i) => i.label == strings.virtualAdjustDisplay);
    expect(setup.enabled, isTrue);

    model.add(const Size(1080, 2400), scalePercent: 200);
    expect(sent.single, {
      'kind': 'display-add',
      'id': 'ds-1',
      'width': 1080,
      'height': 2400,
      'systemScale': 200,
    });
  });

  test('applyVirtualSelection sends scale for macOS and Windows hosts', () {
    final macCommands = <Map<String, Object>>[];
    final macDisplays = SessionDisplays(macHost: true)..send = macCommands.add;
    addTearDown(macDisplays.dispose);
    macDisplays.handle({
      'kind': 'display-list',
      'current': 'virtual-1',
      'displays': [
        {
          ...screen('virtual-1', virtual: true, canRemove: true),
          'systemScale': 100,
          'currentMode': {'width': 1920, 'height': 1080, 'refreshMilliHz': 60000},
        },
      ],
    });
    expect(macDisplays.supportedVirtualScales(macDisplays.active), [100, 200]);
    macDisplays.applyVirtualSelection(
      macDisplays.active!,
      pixels: const Size(1080, 2400),
      scalePercent: 200,
    );
    expect(macCommands.single, containsPair('kind', 'display-config'));
    expect(macCommands.single, containsPair('width', 1080));
    expect(macCommands.single, containsPair('height', 2400));
    expect(macCommands.single, containsPair('systemScale', 200));

    final winCommands = <Map<String, Object>>[];
    final winDisplays = SessionDisplays(macHost: false)..send = winCommands.add;
    addTearDown(winDisplays.dispose);
    winDisplays.handle({
      'kind': 'display-list',
      'current': 'win-2',
      'displays': [
        {
          ...screen('win-2', virtual: true, canRemove: true),
          'scale': 100,
          'recommendedScale': 150,
          'scales': [100, 125, 150, 175, 200],
        },
      ],
    });
    expect(winDisplays.supportedVirtualScales(winDisplays.active), [100, 125, 150, 175, 200]);
    expect(winDisplays.recommendedVirtualScale(winDisplays.active), 150);
    // Changing only scale on Windows sends a single scale display-config directly.
    winDisplays.applyVirtualSelection(
      winDisplays.active!,
      pixels: const Size(1920, 1080),
      scalePercent: 150,
    );
    expect(winCommands.single, {
      'kind': 'display-config',
      'id': 'ds-1',
      'display': 'win-2',
      'scale': 150,
    });
    winDisplays.handle({
      'kind': 'display-confirmed', 'id': 'ds-1', 'display': 'win-2',
    });
    winCommands.clear();

    // Changing both resolution and scale sends mode first, then scale after confirmation.
    winDisplays.applyVirtualSelection(
      winDisplays.active!,
      pixels: const Size(1080, 2400),
      scalePercent: 175,
    );
    expect(winCommands.single, containsPair('kind', 'display-config'));
    expect(winCommands.single, containsPair('width', 1080));
    expect(winCommands.single, containsPair('height', 2400));
    expect(winCommands.single, isNot(contains('scale')));
    expect(winCommands.single, isNot(contains('systemScale')));
    winDisplays.handle({
      'kind': 'display-confirmed', 'id': winCommands.single['id'], 'display': 'win-2',
    });
    expect(winCommands.last, {
      'kind': 'display-config', 'id': 'ds-3', 'display': 'win-2', 'scale': 175,
    });
  });


  test('Windows add waits for the new display before configuring DPI', () {
    final sent = <Map<String, Object>>[];
    final model = SessionDisplays(macHost: false)..send = sent.add;
    addTearDown(model.dispose);
    void report(String id) => model.handle({
      'kind': 'display-list', 'current': id, 'maxVirtual': 4,
      'displays': [
        screen('one', virtual: true),
        if (id == 'two') {
          ...screen('two', virtual: true),
          'scale': 200, 'scales': [100, 125, 150, 200],
        },
      ],
    });
    report('one');
    expect(model.supportedVirtualScales(), isEmpty);
    model.add(const Size(1920, 1080), scalePercent: 125);
    expect(sent.single, {
      'kind': 'display-add', 'id': 'ds-1', 'width': 1920, 'height': 1080,
    });
    report('two');
    expect(sent, hasLength(1));
    model.handle({'kind': 'display-confirmed', 'id': 'ds-1', 'display': 'two'});
    expect(sent.last, {
      'kind': 'display-config', 'id': 'ds-2', 'display': 'two', 'scale': 125,
    });
    model.handle({'kind': 'display-confirmed', 'id': 'ds-2', 'display': 'two'});
    expect(model.busy, isFalse);
  });

  test('Windows resize skips redundant scaling and clears deferred DPI on rejection', () {
    final sent = <Map<String, Object>>[];
    final errors = <String>[];
    final model = SessionDisplays(macHost: false, onNotice: (message, _) {
      errors.add(message);
      return null;
    })..send = sent.add;
    addTearDown(model.dispose);
    model.handle({
      'kind': 'display-list', 'current': 'one',
      'displays': [{
        ...screen('one', virtual: true),
        'scale': 100, 'scales': [100, 200], 'refreshMilliHz': 120000,
      }],
    });
    model.applyVirtualSelection(model.active!, pixels: const Size(5120, 2880),
        scalePercent: 200, refreshMilliHz: 60000);
    expect(sent.single, containsPair('refreshMilliHz', 60000));
    expect(sent.single, isNot(contains('scale')));
    model.handle({'kind': 'display-error', 'id': 'ds-1', 'error': 'rejected'});
    expect(errors, ['rejected']);
    expect(model.busy, isFalse);
    model.applyVirtualSelection(model.active!, pixels: const Size(2560, 1440), scalePercent: 100);
    expect(sent.last, isNot(contains('scale')));
    model.handle({'kind': 'display-confirmed', 'id': 'ds-2', 'display': 'one'});
    expect(sent, hasLength(2));
    expect(model.busy, isFalse);
  });

  test('HDR is independent of SDR colour and restores the last SDR mode', () {
    final s = S.ofSystem;
    final choices = [
      {'codec': 'h265', 'hardware': true},
      {'codec': 'h265-444', 'hardware': true},
      {'codec': 'h265-hdr', 'hardware': true},
    ];
    final sent = <String>[];
    var customRequests = 0;
    final bitrates = <int?>[];
    List<ORMenuItem> entries(RemoteStats stats) => RemoteQualityMenu(
      stats: stats,
      onResolution: (_) {},
      onCodec: sent.add,
      onBitrate: bitrates.add,
      onCustomBitrate: () => customRequests++,
    ).entries(s).whereType<ORMenuItem>().toList();

    final sdr = const RemoteStats().applyCodecEvent({
      'codec': 'h265-444',
      'codecs': choices,
    });
    final sdrMenu = entries(sdr);
    final colour = sdrMenu.singleWhere((item) => item.label == '${s.trueColor} 4:4:4');
    expect(colour.checked, isTrue);
    expect(colour.children, isNull);
    sdrMenu.singleWhere((item) => item.label == 'HDR').onTap!();
    expect(sent, ['h265-hdr']);

    final hdrMenu = entries(sdr.applyCodecEvent({'codec': 'h265-hdr'}));
    expect(hdrMenu.singleWhere((item) => item.label == s.videoCodec).enabled, isFalse);
    expect(hdrMenu.singleWhere((item) => item.label == colour.label).enabled, isFalse);
    final bitrate = hdrMenu.singleWhere((item) => item.label == s.bitrate);
    final rateItems = bitrate.children!.whereType<ORMenuItem>().toList();
    expect(rateItems.map((item) => item.label), [s.auto, s.custom]);
    rateItems.last.onTap!();
    expect(customRequests, 1);
    expect(bitrates, isEmpty);
    rateItems.first.onTap!();
    expect(bitrates, [null]);
    final hdr = hdrMenu.singleWhere((item) => item.label == 'HDR');
    expect(hdr.checked, isTrue);
    hdr.onTap!();
    expect(sent, ['h265-hdr', 'h265-444']);
  });

  test('remembers and restores Mac virtual system scaling', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = SessionPreferences(
      'phone',
      const SessionPreferenceHost.device('https://remote.example.com', 'mac'),
    );
    await preferences.load();
    final commands = <Map<String, Object>>[];
    final displays = SessionDisplays(preferences: preferences, macHost: true)
      ..send = commands.add;
    addTearDown(displays.dispose);
    Map<String, Object> virtual(int systemScale) =>
        {...screen('virtual', virtual: true), 'systemScale': systemScale};
    displays.handle({'kind': 'display-list', 'current': 'virtual', 'displays': [virtual(200)]});
    // Nothing saved yet: keep the host default.
    displays.restoreScale();
    expect(commands, isEmpty);

    // The user picks 100%; the confirmed choice is saved for this screen.
    final hundred = displays
        .scaleChoices(const RemoteStats())
        .singleWhere((choice) => choice.percent == 100);
    displays.applyScale(hundred, (_) {});
    expect(commands.single, containsPair('systemScale', 100));
    final id = commands.single['id'];
    displays.handle({'kind': 'display-list', 'current': 'virtual', 'displays': [virtual(100)]});
    displays.handle({'kind': 'display-confirmed', 'id': id, 'display': 'virtual'});
    expect(preferences.read<int>('virtualDisplaySystemScale.1'), 100);

    // Next session the recreated screen is back at 200%; restore 100%.
    final next = SessionDisplays(preferences: preferences, macHost: true);
    final sent = <Map<String, Object>>[];
    next.send = sent.add;
    addTearDown(next.dispose);
    next.handle({'kind': 'display-list', 'current': 'virtual', 'displays': [virtual(200)]});
    next.restoreScale();
    expect(sent.single, containsPair('kind', 'display-config'));
    expect(sent.single, containsPair('systemScale', 100));
  });

  test('migrates Mac virtual resolution without restoring a legacy scale', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = SessionPreferences(
      'phone',
      const SessionPreferenceHost.device('https://remote.example.com', 'mac'),
    );
    await preferences.load();
    preferences.write('virtualDisplayScale.1', 125);
    preferences.write(
      'virtualDisplayMode.1',
      '{"width":1920,"height":1080,"refreshMilliHz":120000}',
    );
    final commands = <Map<String, Object>>[];
    final displays = SessionDisplays(preferences: preferences, macHost: true)
      ..send = commands.add;
    addTearDown(displays.dispose);
    displays.handle({
      'kind': 'display-list',
      'current': 'virtual',
      'displays': [{
        ...screen('virtual', virtual: true),
        'scale': 100,
        'scales': [100, 125],
        'modeBackingScale': 2,
        'currentMode': {'width': 2560, 'height': 1440, 'refreshMilliHz': 60000},
      }],
    });
    expect(displays.desktopSize(const RemoteStats()), const Size(2560, 1440));
    displays.restoreScale();
    expect(commands, isEmpty);
    displays.restoreMode();
    expect(commands.single, containsPair('width', 3840));
    expect(commands.single, containsPair('height', 2160));
    expect(commands.single, containsPair('refreshMilliHz', 120000));
    expect(commands.single, isNot(contains('scale')));
  });

  testWidgets('sets an unselected display as primary after switching to it', (tester) async {
    final outgoing = <Map<String, Object>>[];
    final model = SessionDisplays()..send = outgoing.add;
    addTearDown(model.dispose);
    final physical = {...screen('physical'), 'name': 'Built-in Retina', 'primary': true, 'canSetPrimary': true};
    final virtual = {...screen('virtual', virtual: true), 'name': 'Open Remote Virtual Display 1', 'canSetPrimary': true};
    void report(String current) => model.handle({
      'kind': 'display-list', 'current': current, 'displays': [physical, virtual],
    });

    report('physical');
    expect(model.label(S.ofSystem, model.screens.first), 'Built-in Retina');
    expect(model.label(S.ofSystem, model.screens.last), S.ofSystem.virtualDisplayNumber(1));
    model.setPrimary(model.screens.last);
    expect(outgoing.single, containsPair('kind', 'display-set'));
    final switchId = outgoing.single['id'];
    report('virtual');
    model.handle({'kind': 'display-confirmed', 'id': switchId, 'display': 'virtual'});
    expect(outgoing.last, containsPair('kind', 'display-primary'));
    expect(outgoing.last, containsPair('display', 'virtual'));
    expect(outgoing, hasLength(2));
  });

  testWidgets('does not set primary when switching displays fails', (tester) async {
    final outgoing = <Map<String, Object>>[];
    final model = SessionDisplays()..send = outgoing.add;
    addTearDown(model.dispose);
    model.handle({
      'kind': 'display-list', 'current': 'a',
      'displays': [screen('a'), {...screen('b'), 'canSetPrimary': true}],
    });
    model.setPrimary(model.screens.last);
    model.handle({'kind': 'display-error', 'id': outgoing.single['id']});
    expect(outgoing, hasLength(1));
  });

  testWidgets('desktop display menu reflects the confirmed primary screen', (
    tester,
  ) async {
    final outgoing = <Map<String, Object>>[];
    final model = SessionDisplays()..send = outgoing.add;
    addTearDown(model.dispose);
    final strings = S.ofSystem;

    void report({required bool virtualPrimary}) {
      model.handle({
        'kind': 'display-list',
        'current': 'virtual',
        'displays': [
          {...screen('built-in'), 'primary': !virtualPrimary},
          {
            ...screen('virtual', virtual: true),
            'primary': virtualPrimary,
            'canSetPrimary': true,
          },
        ],
      });
    }

    ORMenuItem menuItem(String label, {bool control = true}) => model
        .menu(
          strings,
          stats: const RemoteStats(),
          nextShortcut: '',
          control: control,
          onResolution: (_) {},
          onPhysicalMode: (_) {},
          onCustomResolution: (_) {},
        )
        .whereType<ORMenuItem>()
        .singleWhere((item) => item.label == label);
    report(virtualPrimary: false);
    expect(menuItem(strings.setPrimaryDisplay, control: false).enabled, isFalse);
    menuItem(strings.setPrimaryDisplay).onTap!();
    expect(outgoing.single, containsPair('kind', 'display-primary'));
    expect(outgoing.single, containsPair('display', 'virtual'));
    report(virtualPrimary: true);
    model.handle({
      'kind': 'display-confirmed',
      'id': outgoing.single['id'],
      'display': 'virtual',
    });
    expect(menuItem(strings.primaryDisplay).checked, isTrue);
    expect(menuItem(strings.primaryDisplay).enabled, isFalse);
  });

  test('restores only confirmed scaling for the same host and virtual tab', () async {
    SharedPreferences.setMockInitialValues({});
    const server = 'https://remote.example.com';
    final host = SessionPreferences('phone', const SessionPreferenceHost.device(server, 'mac'));
    await host.load();
    final outgoing = <Map<String, Object>>[];
    final model = SessionDisplays(preferences: host)..send = outgoing.add;
    addTearDown(model.dispose);

    void report(SessionDisplays displays, String id, int scale, {bool virtual = true}) {
      displays.handle({
        'kind': 'display-list',
        'current': id,
        'displays': [
          {
            ...screen(id, virtual: virtual),
            'scale': scale,
            'scales': [100, 125, 150],
          },
        ],
      });
    }

    report(model, 'virtual-1', 100);
    model.configure(model.active!, scale: 150);
    report(model, 'virtual-1', 150);
    model.handle({
      'kind': 'display-confirmed',
      'id': outgoing.last['id'],
      'display': 'virtual-1',
    });
    model.configure(model.active!, scale: 125);
    model.handle({'kind': 'display-error', 'id': outgoing.last['id']});

    final reloaded = SessionPreferences('phone', const SessionPreferenceHost.device(server, 'mac'));
    await reloaded.load();
    final reconnect = SessionDisplays(preferences: reloaded)..send = outgoing.add;
    addTearDown(reconnect.dispose);
    outgoing.clear();
    report(reconnect, 'physical', 100, virtual: false);
    reconnect.restoreScale();
    expect(outgoing, isEmpty);
    report(reconnect, 'new-native-id', 100);
    reconnect.restoreScale();
    expect(outgoing.single, containsPair('display', 'new-native-id'));
    expect(outgoing.single, containsPair('scale', 150));
    reconnect.handle({'kind': 'display-error', 'id': outgoing.last['id']});
    reconnect.restoreScale();
    expect(outgoing, hasLength(1));

    final otherHost = SessionPreferences('phone', const SessionPreferenceHost.device(server, 'other'));
    await otherHost.load();
    final other = SessionDisplays(preferences: otherHost)..send = outgoing.add;
    addTearDown(other.dispose);
    report(other, 'new-native-id', 100);
    other.restoreScale();
    expect(outgoing, hasLength(1));
  });

  for (final surface in ['phone', 'desktop']) {
    test('restores the confirmed virtual mode on $surface after reconnect', () async {
      SharedPreferences.setMockInitialValues({});
      const server = 'https://remote.example.com';
      SessionPreferences preferences(String id) => SessionPreferences(
        surface, SessionPreferenceHost.device(server, id),
      );
      final prefs = preferences('mac');
      await prefs.load();
      final outgoing = <Map<String, Object>>[];
      final model = SessionDisplays(preferences: prefs)..send = outgoing.add;
      addTearDown(model.dispose);

      void report(SessionDisplays displays, String id, int rate, {int width = 1920}) {
        displays.handle({
          'kind': 'display-list',
          'current': id,
          'displays': [{
            ...screen(id, virtual: true),
            'currentMode': {'width': width, 'height': 1080, 'refreshMilliHz': rate},
            'virtualModes': [
              {'width': width, 'height': 1080, 'refreshRates': [60000, 240000]},
            ],
          }],
        });
      }

      report(model, 'old-id', 60000);
      model.configureMode(model.active!, const VirtualDisplayMode(Size(1920, 1080), 240000));
      report(model, 'old-id', 240000);
      model.handle({'kind': 'display-confirmed', 'id': outgoing.last['id'], 'display': 'old-id'});
      model.configureMode(model.active!, const VirtualDisplayMode(Size(1920, 1080), 60000));
      model.handle({'kind': 'display-error', 'id': outgoing.last['id']});

      final reloaded = preferences('mac');
      await reloaded.load();
      final reconnect = SessionDisplays(preferences: reloaded)..send = outgoing.add;
      addTearDown(reconnect.dispose);
      outgoing.clear();
      report(reconnect, 'new-id', 60000);
      reconnect.restoreMode();
      expect(outgoing.single, containsPair('display', 'new-id'));
      expect(outgoing.single, containsPair('refreshMilliHz', 240000));
      expect(outgoing.single, containsPair('width', 1920));
      reconnect.handle({'kind': 'display-error', 'id': outgoing.last['id']});
      reconnect.restoreMode();
      expect(outgoing, hasLength(1));

      final otherPrefs = preferences('other');
      await otherPrefs.load();
      final other = SessionDisplays(preferences: otherPrefs)..send = outgoing.add;
      addTearDown(other.dispose);
      report(other, 'new-id', 60000);
      other.restoreMode();
      expect(outgoing, hasLength(1));
    });
  }

  test(
    'passes an advertised size and refresh as a single virtual display mode',
    () {
      final model = SessionDisplays();
      addTearDown(model.dispose);
      final outgoing = <Map<String, Object>>[];
      model.send = outgoing.add;
      final virtual = screen('virtual', virtual: true)
        ..['currentMode'] = {
          'width': 1920,
          'height': 1080,
          'refreshMilliHz': 59940,
        }
        ..['virtualModes'] = [
          {
            'width': 3840,
            'height': 2160,
            'refreshRates': [60000, 240000],
          },
          {
            'width': 1920,
            'height': 1080,
            'refreshRates': [59940, 60000],
          },
          {
            'width': 7680,
            'height': 4320,
            'refreshRates': [60000],
          },
        ];
      model.handle({
        'kind': 'display-list',
        'current': 'virtual',
        'displays': [virtual],
      });

      final display = model.active!;
      expect(display.currentMode?.label, '1920 × 1080 @ 59.94 Hz');
      expect(display.virtualModes.last.refreshRates, [60000]);
      final strings = S.ofSystem;
      final displayMenu = model.menu(
        strings, stats: const RemoteStats(), nextShortcut: '', control: true,
        onResolution: (_) {},
        onPhysicalMode: (_) {},
        onCustomResolution: (_) {},
      ).whereType<ORMenuItem>();
      final modesMenu = displayMenu.singleWhere(
        (item) => item.label == strings.currentResolution,
      );
      expect(modesMenu.children!.whereType<ORMenuItem>()
          .singleWhere((item) => item.label == '3840 × 2160').checked, isFalse);
      final selected = modesMenu.children!.whereType<ORMenuItem>()
          .singleWhere((item) => item.label == '1920 × 1080');
      expect(selected.checked, isTrue);
      expect(selected.children, isNull);
      final rateMenu = displayMenu.singleWhere(
        (item) => item.label == strings.displayRefreshRate,
      );
      expect(rateMenu.children!.whereType<ORMenuItem>()
          .singleWhere((item) => item.label == '59.94 Hz').checked, isTrue);
      final options = display.virtualModes.first;
      model.configureMode(
        display,
        VirtualDisplayMode(options.size, options.refreshRates.last),
      );
      expect(outgoing.single, {
        'kind': 'display-config',
        'id': 'ds-1',
        'display': 'virtual',
        'width': 3840,
        'height': 2160,
        'refreshMilliHz': 240000,
      });
    },
  );

  testWidgets('waits for the new picture before confirming a display change', (
    tester,
  ) async {
    final model = SessionDisplays();
    addTearDown(model.dispose);
    final outgoing = <Map<String, Object>>[];
    model.send = outgoing.add;
    model.handle({
      'kind': 'display-list',
      'current': 'main',
      'maxVirtual': 4,
      'displays': [screen('main')],
    });

    model.add(const Size(1920, 1200));
    final id = outgoing.single['id'];
    expect(outgoing.single, containsPair('height', 1200));
    expect(model.busy, isTrue);
    model.handle({
      'kind': 'display-list',
      'current': 'virtual-1',
      'maxVirtual': 4,
      'displays': [
        screen('main'),
        screen('virtual-1', virtual: true, canRemove: true),
      ],
    });
    expect(model.active?.id, 'main');
    model.next();
    expect(outgoing, hasLength(1));
    model.handle({'kind': 'display-frame', 'id': 'older-request'});
    await tester.pump();
    expect(outgoing, hasLength(1));

    model.handle({'kind': 'display-frame', 'id': id});
    await tester.pump();
    expect(outgoing.last, {'kind': 'display-confirm', 'id': id});
    model.handle({
      'kind': 'display-confirmed',
      'id': id,
      'display': 'virtual-1',
    });
    expect(model.active?.id, 'virtual-1');
    expect(model.busy, isFalse);
  });

  testWidgets('shows progress only for an existing-screen switch that takes time', (
    tester,
  ) async {
    final model = SessionDisplays();
    addTearDown(model.dispose);
    final outgoing = <Map<String, Object>>[];
    model.send = outgoing.add;
    model.handle({
      'kind': 'display-list',
      'current': 'main',
      'displays': [screen('main'), screen('other')],
    });

    model.next();
    expect(model.busy, isTrue);
    expect(model.showProgress, isFalse);
    final id = outgoing.single['id'];
    model.handle({'kind': 'display-frame', 'id': id});
    await tester.pump(const Duration(milliseconds: 50));
    expect(outgoing.last['kind'], 'display-confirm');
    model.handle({'kind': 'display-confirmed', 'id': id, 'display': 'other'});
    await tester.pump(const Duration(milliseconds: 200));
    expect(model.showProgress, isFalse);

    model.handle({
      'kind': 'display-list',
      'current': 'other',
      'displays': [screen('main'), screen('other')],
    });
    model.next();
    await tester.pump(const Duration(milliseconds: 199));
    expect(model.busy, isTrue);
    expect(model.showProgress, isFalse);
    await tester.pump(const Duration(milliseconds: 1));
    expect(model.showProgress, isTrue);
    model.handle({'kind': 'display-error', 'id': outgoing.last['id']});
    expect(model.busy, isFalse);
    expect(model.showProgress, isFalse);

    model.next();
    expect(model.busy, isTrue);
    model.reset();
    await tester.pump(const Duration(milliseconds: 200));
    expect(model.showProgress, isFalse);
  });

  test('keeps the last usable display and does not count external virtual screens as owned slots', () {
    final model = SessionDisplays();
    addTearDown(model.dispose);
    final outgoing = <Map<String, Object>>[];
    model.send = outgoing.add;
    model.handle({
      'kind': 'display-list',
      'current': 'virtual-1',
      'maxVirtual': 1,
      'displays': [screen('virtual-1', virtual: true)],
    });
    model.remove(model.active!);
    model.add(const Size(1920, 1200));
    expect(outgoing, isEmpty);

    final external = screen('external', virtual: true)..['canResize'] = false;
    model.handle({
      'kind': 'display-list',
      'current': 'external',
      'maxVirtual': 1,
      'displays': [external],
    });
    model.add(const Size(1920, 1200));
    expect(outgoing.single['kind'], 'display-add');
  });

  test('macOS restores saved mode and systemScale together without staying at 8K', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = SessionPreferences(
      'desktop',
      const SessionPreferenceHost.device('https://remote.example', 'mac-1'),
    );
    await prefs.load();
    final sent1 = <Map<String, Object>>[];
    final first = SessionDisplays(preferences: prefs, macHost: true)..send = sent1.add;
    addTearDown(first.dispose);
    first.handle({
      'kind': 'display-list',
      'current': 'virtual-1',
      'displays': [
        {
          ...screen('virtual-1', virtual: true, canRemove: true),
          'width': 7680,
          'height': 4320,
          'systemScale': 200,
          'currentMode': {'width': 7680, 'height': 4320, 'refreshMilliHz': 240000},
        },
      ],
    });
    first.applyVirtualSelection(
      first.active!,
      pixels: const Size(1920, 1200),
      scalePercent: 100,
      refreshMilliHz: 240000,
    );
    final reqId = sent1.single['id'] as String;
    first.handle({
      'kind': 'display-list',
      'current': 'virtual-1',
      'displays': [
        {
          ...screen('virtual-1', virtual: true, canRemove: true),
          'width': 1920,
          'height': 1200,
          'systemScale': 100,
          'currentMode': {'width': 1920, 'height': 1200, 'refreshMilliHz': 240000},
        },
      ],
    });
    first.handle({'kind': 'display-confirmed', 'id': reqId, 'display': 'virtual-1'});

    final sent2 = <Map<String, Object>>[];
    final second = SessionDisplays(preferences: prefs, macHost: true)..send = sent2.add;
    addTearDown(second.dispose);
    second.handle({
      'kind': 'display-list',
      'current': 'virtual-2',
      'displays': [
        {
          ...screen('virtual-2', virtual: true, canRemove: true),
          'width': 7680,
          'height': 4320,
          'systemScale': 200,
          'currentMode': {'width': 7680, 'height': 4320, 'refreshMilliHz': 240000},
        },
      ],
    });
    second.restoreScale();
    second.restoreMode();
    expect(sent2, hasLength(1));
    expect(sent2.single['kind'], 'display-config');
    expect(sent2.single['width'], 1920);
    expect(sent2.single['height'], 1200);
    expect(sent2.single['refreshMilliHz'], 240000);
    expect(sent2.single['systemScale'], 100);
  });
}
