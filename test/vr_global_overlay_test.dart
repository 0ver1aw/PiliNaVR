import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/common/widgets/vr_global_overlay.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/vr_settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';

bool _isRingContainer(Widget widget) =>
    widget is Container &&
    widget.constraints?.maxWidth == 48 &&
    widget.constraints?.maxHeight == 48;

final Finder _ringFinder = find.byWidgetPredicate(_isRingContainer);

Future<void> _pumpOverlay(WidgetTester tester, {double dpr = 2.0}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(
          size: const Size(1080, 1920),
          devicePixelRatio: dpr,
        ),
        child: const VrGlobalOverlay(child: SizedBox.expand()),
      ),
    ),
  );
}

Future<void> _sendGaze(
  WidgetTester tester,
  String method, {
  int? act,
  double? x,
  double? y,
}) async {
  final args = <String, Object?>{
    'tag': 'node_h',
    'act': ?act,
    'x': ?x,
    'y': ?y,
  };
  final data = const StandardMethodCodec().encodeMethodCall(
    MethodCall(method, args),
  );
  unawaited(
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage('pilinavr/gaze', data, null),
  );
  await tester.pump();
}

void main() {
  late Directory tempDir;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    tempDir = await Directory('${Directory.current.path}/.dart_tool')
        .createTemp('vr-overlay-test-');
    Hive.init(tempDir.path);
    GStorage.setting = await Hive.openBox('setting');
  });

  tearDownAll(() async {
    await Hive.close();
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  setUp(() {
    VrSettings.enableHoverHighlight.value = true;
    VrSettings.enableBackPill.value = false;
  });

  testWidgets('hover act=9 places ring at content-local coordinates', (
    tester,
  ) async {
    await _pumpOverlay(tester, dpr: 2.0);
    await _sendGaze(tester, 'hover', act: 9, x: 900, y: 750);

    expect(_ringFinder, findsOneWidget);
    final topLeft = tester.getTopLeft(_ringFinder);
    expect(topLeft.dx, closeTo(900 / 2.0 - 24, 0.001));
    expect(topLeft.dy, closeTo(750 / 2.0 - 24, 0.001));
  });

  testWidgets('hover act=7 updates ring position', (tester) async {
    await _pumpOverlay(tester, dpr: 2.0);
    await _sendGaze(tester, 'hover', act: 9, x: 900, y: 750);
    await _sendGaze(tester, 'hover', act: 7, x: 400, y: 300);

    expect(_ringFinder, findsOneWidget);
    final topLeft = tester.getTopLeft(_ringFinder);
    expect(topLeft.dx, closeTo(400 / 2.0 - 24, 0.001));
    expect(topLeft.dy, closeTo(300 / 2.0 - 24, 0.001));
  });

  testWidgets('hover act=2 does not create or move ring', (tester) async {
    await _pumpOverlay(tester, dpr: 2.0);
    await _sendGaze(tester, 'hover', act: 2, x: 900, y: 750);
    expect(_ringFinder, findsNothing);

    await _sendGaze(tester, 'hover', act: 9, x: 900, y: 750);
    final placed = tester.getTopLeft(_ringFinder);

    await _sendGaze(tester, 'hover', act: 2, x: 200, y: 200);
    expect(_ringFinder, findsOneWidget);
    final afterMove = tester.getTopLeft(_ringFinder);
    expect(afterMove, placed);
  });

  testWidgets('exit debounce avoids flicker across grid cells', (tester) async {
    await _pumpOverlay(tester, dpr: 2.0);
    await _sendGaze(tester, 'hover', act: 9, x: 900, y: 750);
    expect(_ringFinder, findsOneWidget);

    await _sendGaze(tester, 'exit');
    await tester.pump(const Duration(milliseconds: 30));
    expect(_ringFinder, findsOneWidget);

    await _sendGaze(tester, 'hover', act: 9, x: 300, y: 400);
    expect(_ringFinder, findsOneWidget);
    final moved = tester.getTopLeft(_ringFinder);
    expect(moved.dx, closeTo(300 / 2.0 - 24, 0.001));
    expect(moved.dy, closeTo(400 / 2.0 - 24, 0.001));

    await tester.pump(const Duration(milliseconds: 100));
    expect(_ringFinder, findsOneWidget);
    expect(tester.getTopLeft(_ringFinder), moved);

    await _sendGaze(tester, 'exit');
    await tester.pump(const Duration(milliseconds: 79));
    expect(_ringFinder, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 2));
    expect(_ringFinder, findsNothing);
  });

  testWidgets('disabling hover highlight hides ring and diagnostic capsule', (
    tester,
  ) async {
    VrSettings.enableHoverHighlight.value = false;
    await _pumpOverlay(tester, dpr: 2.0);
    await _sendGaze(tester, 'hover', act: 9, x: 900, y: 750);

    expect(_ringFinder, findsNothing);
    expect(find.textContaining('gaze'), findsNothing);
  });

  testWidgets('unmount cancels pending exit timer', (tester) async {
    await _pumpOverlay(tester, dpr: 2.0);
    await _sendGaze(tester, 'hover', act: 9, x: 900, y: 750);
    await _sendGaze(tester, 'exit');
    await tester.pump(const Duration(milliseconds: 10));

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
  });
}
