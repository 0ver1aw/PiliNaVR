import 'dart:io';
import 'dart:ui' as ui;

import 'package:PiliPlus/common/widgets/animated_height.dart';
import 'package:PiliPlus/common/widgets/flutter/popup_menu.dart';
import 'package:PiliPlus/common/widgets/main_layout.dart';
import 'package:PiliPlus/common/widgets/vr_global_overlay.dart';
import 'package:PiliPlus/common/widgets/vr_press_ink.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/vr_settings.dart';
import 'package:flutter/rendering.dart'
    show RenderProxyBox, RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';

const MethodChannel _hoverChannel = MethodChannel('pilinavr/hover');

final List<List<Map<String, int>>> _syncCalls = <List<Map<String, int>>>[];

bool _isRingContainer(Widget widget) =>
    widget is Container &&
    widget.constraints?.maxWidth == 48 &&
    widget.constraints?.maxHeight == 48;

FixedScrollMetrics _scrollMetrics() => FixedScrollMetrics(
  minScrollExtent: 0,
  maxScrollExtent: 1000,
  pixels: 100,
  viewportDimension: 600,
  axisDirection: AxisDirection.down,
  devicePixelRatio: 2.0,
);

class _OverlayHost extends StatefulWidget {
  const _OverlayHost({required this.child});

  final Widget child;

  @override
  State<_OverlayHost> createState() => _OverlayHostState();
}

class _OverlayHostState extends State<_OverlayHost> {
  @override
  Widget build(BuildContext context) {
    return MediaQuery(
      data: const MediaQueryData(
        size: Size(1080, 1920),
        devicePixelRatio: 2.0,
      ),
      child: VrGlobalOverlay(child: widget.child),
    );
  }
}

Future<void> _pumpOverlay(WidgetTester tester, {Widget? body}) async {
  tester.view.physicalSize = const Size(1080, 1920);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  _syncCalls.clear();
  await tester.pumpWidget(
    MaterialApp(
      home: _OverlayHost(
        child:
            body ??
            const Material(
              child: SizedBox.expand(
                key: ValueKey('bodyRoot'),
                child: SizedBox.shrink(),
              ),
            ),
      ),
    ),
  );
}

Future<void> _pumpOverlayAboveNavigator(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1080, 1920);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  _syncCalls.clear();
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: const MediaQueryData(
          size: Size(1080, 1920),
          devicePixelRatio: 2.0,
        ),
        child: VrGlobalOverlay(child: child!),
      ),
      home: const Material(
        child: SizedBox.expand(key: ValueKey('bodyRoot')),
      ),
    ),
  );
}

Future<void> _pumpInitialScan(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump();
}

Future<void> _disposeOverlay(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

Future<void> _dispatchScroll(
  WidgetTester tester,
  ScrollNotification notification,
) async {
  final context = tester.element(find.byKey(const ValueKey('bodyRoot')));
  notification.dispatch(context);
}

Future<List<int>> _readPixel(GlobalKey key, int x, int y) async {
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: 1.0);
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  final offset = (y * image.width + x) * 4;
  final pixel = <int>[
    data!.getUint8(offset),
    data.getUint8(offset + 1),
    data.getUint8(offset + 2),
    data.getUint8(offset + 3),
  ];
  image.dispose();
  return pixel;
}

class _NonFiniteTransformBox extends SingleChildRenderObjectWidget {
  const _NonFiniteTransformBox({required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderNonFinite();
}

class _RenderNonFinite extends RenderProxyBox {
  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    transform.storage[12] = double.nan;
  }
}

Widget _testNavigationBar() => NavigationBar(
  destinations: const [
    NavigationDestination(icon: Icon(Icons.home_outlined), label: 'Home'),
    NavigationDestination(icon: Icon(Icons.explore_outlined), label: 'Zone'),
    NavigationDestination(icon: Icon(Icons.person_outline), label: 'Mine'),
  ],
);

/// Full-height page body covered by [bottomNav], mirroring MainLayout.
Widget _navOcclusionLayout(Widget bottomNav) => MainLayout(
  sideBar: null,
  body: Material(
    child: SizedBox.expand(
      child: Stack(
        fit: StackFit.expand,
        children: [
          Positioned(
            left: 40,
            bottom: 0,
            width: 80,
            height: 30,
            child: Material(
              child: InkWell(
                key: const ValueKey('underNavButton'),
                onTap: () {},
                child: const SizedBox.expand(),
              ),
            ),
          ),
          Positioned(
            left: 40,
            top: 1700,
            width: 320,
            height: 220,
            child: Material(
              child: InkWell(
                key: const ValueKey('spanningCard'),
                onTap: () {},
                child: const SizedBox.expand(),
              ),
            ),
          ),
        ],
      ),
    ),
  ),
  bottomNav: bottomNav,
);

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
    VrSettings.isPlayerFullScreen.value = false;
    VrSettings.enableBackPill.value = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_hoverChannel, (call) async {
          if (call.method == 'syncTargets') {
            final raw = (call.arguments as List<dynamic>?) ?? const <dynamic>[];
            _syncCalls.add(
              raw
                  .map(
                    (item) => (item as Map).map(
                      (key, value) => MapEntry(key as String, value as int),
                    ),
                  )
                  .toList(growable: false),
            );
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_hoverChannel, null);
  });

  testWidgets('collects card and inner button sorted by area with DPR radius', (
    tester,
  ) async {
    await _pumpOverlay(
      tester,
      body: Material(
        child: SizedBox.expand(
          key: const ValueKey('bodyRoot'),
          child: Stack(
            children: [
              Positioned(
                left: 40,
                top: 60,
                child: InkWell(
                  key: const ValueKey('card'),
                  borderRadius: BorderRadius.circular(12),
                  onTap: () {},
                  child: SizedBox(
                    width: 300,
                    height: 200,
                    child: Stack(
                      children: [
                        Positioned(
                          left: 200,
                          top: 140,
                          width: 80,
                          height: 40,
                          child: InkWell(
                            key: const ValueKey('button'),
                            borderRadius: BorderRadius.circular(999),
                            onTap: () {},
                            child: const SizedBox.expand(),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await _pumpInitialScan(tester);

    expect(_syncCalls, isNotEmpty);
    final targets = _syncCalls.last;
    expect(targets, hasLength(2));

    final cardTopLeft = tester.getTopLeft(find.byKey(const ValueKey('card')));
    final buttonTopLeft = tester.getTopLeft(
      find.byKey(const ValueKey('button')),
    );
    // Card is larger, so it must come first for bottom z-order.
    expect(targets[0], <String, int>{
      'l': (cardTopLeft.dx * 2).round(),
      't': (cardTopLeft.dy * 2).round(),
      'w': 600,
      'h': 400,
      'r': 24,
    });
    expect(targets[1], <String, int>{
      'l': (buttonTopLeft.dx * 2).round(),
      't': (buttonTopLeft.dy * 2).round(),
      'w': 160,
      'h': 80,
      'r': 40, // 999dp radius clamped to min(160, 80) / 2
    });
    await _disposeOverlay(tester);
  });

  testWidgets('filters hidden, ignored, oversized and too-small controls', (
    tester,
  ) async {
    Widget ink(String key, double width, double height) => InkWell(
      key: ValueKey(key),
      borderRadius: BorderRadius.circular(8),
      onTap: () {},
      child: SizedBox(width: width, height: height),
    );

    await _pumpOverlay(
      tester,
      body: Material(
        child: SizedBox.expand(
          key: const ValueKey('bodyRoot'),
          child: Stack(
            children: [
              Positioned(
                left: 10,
                top: 10,
                child: Offstage(
                  offstage: true,
                  child: ink('offstage', 120, 60),
                ),
              ),
              Positioned(
                left: 20,
                top: 100,
                child: Opacity(
                  opacity: 0.0,
                  child: ink('opacityZero', 120, 60),
                ),
              ),
              Positioned(
                left: 20,
                top: 200,
                child: IgnorePointer(
                  ignoring: true,
                  child: ink('ignorePointer', 120, 60),
                ),
              ),
              Positioned(
                left: 20,
                top: 300,
                child: AbsorbPointer(
                  absorbing: true,
                  child: ink('absorbPointer', 120, 60),
                ),
              ),
              Positioned(
                left: 20,
                top: 400,
                child: Visibility(
                  visible: false,
                  child: ink('invisible', 120, 60),
                ),
              ),
              Positioned(
                left: 200,
                top: 500,
                child: ink('oversized', 600, 600),
              ),
              Positioned(
                left: 20,
                top: 700,
                child: ink('tooSmall', 19, 19),
              ),
              Positioned(
                left: 50,
                top: 900,
                child: ink('valid', 100, 50),
              ),
            ],
          ),
        ),
      ),
    );
    await _pumpInitialScan(tester);

    expect(_syncCalls, isNotEmpty);
    final targets = _syncCalls.last;
    expect(targets, hasLength(1));
    final validTopLeft = tester.getTopLeft(find.byKey(const ValueKey('valid')));
    expect(targets.single, <String, int>{
      'l': (validTopLeft.dx * 2).round(),
      't': (validTopLeft.dy * 2).round(),
      'w': 200,
      'h': 100,
      'r': 16,
    });
    await _disposeOverlay(tester);
  });

  testWidgets('clips targets to ClipRect and drops fully offscreen cards', (
    tester,
  ) async {
    await _pumpOverlay(
      tester,
      body: Material(
        child: SizedBox.expand(
          key: const ValueKey('bodyRoot'),
          child: Stack(
            children: [
              Positioned(
                left: 100,
                top: 100,
                width: 300,
                height: 300,
                child: ClipRect(
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned(
                        left: 50,
                        top: 200,
                        child: InkWell(
                          key: const ValueKey('halfCard'),
                          borderRadius: BorderRadius.circular(10),
                          onTap: () {},
                          child: const SizedBox(width: 200, height: 300),
                        ),
                      ),
                      Positioned(
                        left: 400,
                        top: 0,
                        child: InkWell(
                          key: const ValueKey('outsideCard'),
                          onTap: () {},
                          child: const SizedBox(width: 100, height: 100),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await _pumpInitialScan(tester);

    expect(_syncCalls, isNotEmpty);
    final targets = _syncCalls.last;
    expect(targets, hasLength(1));
    expect(targets.single, <String, int>{
      'l': 300,
      't': 600,
      'w': 400,
      'h': 200,
      'r': 20,
    });
    await _disposeOverlay(tester);
  });

  testWidgets('slight scroll keeps targets; >=6dp hides and restores', (
    tester,
  ) async {
    await _pumpOverlay(
      tester,
      body: Material(
        child: SizedBox.expand(
          key: const ValueKey('bodyRoot'),
          child: Stack(
            children: [
              Positioned(
                left: 40,
                top: 60,
                child: InkWell(
                  key: const ValueKey('card'),
                  borderRadius: BorderRadius.circular(12),
                  onTap: () {},
                  child: const SizedBox(width: 200, height: 100),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await _pumpInitialScan(tester);
    expect(_syncCalls, isNotEmpty);
    final initialTargets = _syncCalls.last;
    expect(initialTargets, hasLength(1));

    // Scroll start alone and small jitter must not clear hover targets.
    await _dispatchScroll(
      tester,
      ScrollStartNotification(
        metrics: _scrollMetrics(),
        context: tester.element(find.byKey(const ValueKey('bodyRoot'))),
      ),
    );
    await tester.pump();
    expect(_syncCalls.last, initialTargets);

    await _dispatchScroll(
      tester,
      ScrollUpdateNotification(
        metrics: _scrollMetrics(),
        context: tester.element(find.byKey(const ValueKey('bodyRoot'))),
        scrollDelta: 2.0,
      ),
    );
    await tester.pump();
    expect(_syncCalls.last, initialTargets);

    // Accumulated movement >= 6dp clears targets.
    await _dispatchScroll(
      tester,
      ScrollUpdateNotification(
        metrics: _scrollMetrics(),
        context: tester.element(find.byKey(const ValueKey('bodyRoot'))),
        scrollDelta: 4.1,
      ),
    );
    await tester.pump();
    expect(_syncCalls.last, isEmpty);

    await _dispatchScroll(
      tester,
      ScrollEndNotification(
        metrics: _scrollMetrics(),
        context: tester.element(find.byKey(const ValueKey('bodyRoot'))),
      ),
    );
    await tester.pump();
    expect(_syncCalls.last, isEmpty);

    await tester.pump(const Duration(milliseconds: 119));
    await tester.pump();
    expect(_syncCalls.last, isEmpty);

    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(_syncCalls.last, initialTargets);
    await _disposeOverlay(tester);
  });

  testWidgets('pointer activity during scroll does not rescan early', (
    tester,
  ) async {
    await _pumpOverlay(
      tester,
      body: Material(
        child: SizedBox.expand(
          key: const ValueKey('bodyRoot'),
          child: Stack(
            children: [
              Positioned(
                left: 40,
                top: 60,
                child: InkWell(
                  key: const ValueKey('card'),
                  borderRadius: BorderRadius.circular(12),
                  onTap: () {},
                  child: const SizedBox(width: 200, height: 100),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await _pumpInitialScan(tester);
    expect(_syncCalls, isNotEmpty);
    final initialTargets = _syncCalls.last;
    expect(initialTargets, hasLength(1));

    await _dispatchScroll(
      tester,
      ScrollStartNotification(
        metrics: _scrollMetrics(),
        context: tester.element(find.byKey(const ValueKey('bodyRoot'))),
      ),
    );
    await tester.pump();
    expect(_syncCalls.last, initialTargets);

    await _dispatchScroll(
      tester,
      ScrollUpdateNotification(
        metrics: _scrollMetrics(),
        context: tester.element(find.byKey(const ValueKey('bodyRoot'))),
        scrollDelta: 8,
      ),
    );
    await tester.pump();
    expect(_syncCalls.last, isEmpty);

    await tester.tapAt(const Offset(10, 10));
    await tester.pump(const Duration(milliseconds: 100));
    await _dispatchScroll(
      tester,
      ScrollUpdateNotification(
        metrics: _scrollMetrics(),
        context: tester.element(find.byKey(const ValueKey('bodyRoot'))),
        scrollDelta: 8,
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    expect(_syncCalls.last, isEmpty);

    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    expect(_syncCalls.last, initialTargets);
    await _disposeOverlay(tester);
  });

  testWidgets('disable immediately clears; full-screen keeps targets', (
    tester,
  ) async {
    await _pumpOverlay(
      tester,
      body: Material(
        child: SizedBox.expand(
          key: const ValueKey('bodyRoot'),
          child: Stack(
            children: [
              Positioned(
                left: 40,
                top: 60,
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () {},
                  child: const SizedBox(width: 200, height: 100),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await _pumpInitialScan(tester);
    final initialTargets = _syncCalls.last;
    expect(initialTargets, hasLength(1));

    VrSettings.enableHoverHighlight.value = false;
    await tester.pump();
    expect(_syncCalls.last, isEmpty);

    VrSettings.enableHoverHighlight.value = true;
    await tester.pump();
    expect(_syncCalls.last, initialTargets);

    VrSettings.isPlayerFullScreen.value = true;
    await tester.pump();
    expect(_syncCalls.last, initialTargets);

    VrSettings.isPlayerFullScreen.value = false;
    await tester.pump();
    expect(_syncCalls.last, initialTargets);
    await _disposeOverlay(tester);
  });

  testWidgets('skips redundant IPC when layout signature is unchanged', (
    tester,
  ) async {
    await _pumpOverlay(
      tester,
      body: Material(
        child: SizedBox.expand(
          key: const ValueKey('bodyRoot'),
          child: Stack(
            children: [
              Positioned(
                left: 40,
                top: 60,
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () {},
                  child: const SizedBox(width: 200, height: 100),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await _pumpInitialScan(tester);
    expect(_syncCalls, hasLength(1));

    // The 1000ms init timer rescans the same layout.
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
    expect(_syncCalls, hasLength(1));
    await _disposeOverlay(tester);
  });

  testWidgets('has no gaze diagnostics capsule or fake hover ring', (
    tester,
  ) async {
    await _pumpOverlay(
      tester,
      body: const Material(
        child: SizedBox.expand(
          key: ValueKey('bodyRoot'),
          child: Center(child: Text('home')),
        ),
      ),
    );
    await _pumpInitialScan(tester);

    expect(find.text('gaze: none yet'), findsNothing);
    expect(find.byWidgetPredicate(_isRingContainer), findsNothing);
    await _disposeOverlay(tester);
  });

  testWidgets('dispose cancels timers and workers', (tester) async {
    await _pumpOverlay(
      tester,
      body: Material(
        child: SizedBox.expand(
          key: const ValueKey('bodyRoot'),
          child: Stack(
            children: [
              Positioned(
                left: 40,
                top: 60,
                child: InkWell(
                  onTap: () {},
                  child: const SizedBox(width: 200, height: 100),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await _pumpInitialScan(tester);
    final countAtDispose = _syncCalls.length;
    expect(countAtDispose, greaterThan(0));

    await _disposeOverlay(tester);
    await tester.pump(const Duration(seconds: 3));
    expect(_syncCalls.length, countAtDispose);

    VrSettings.enableHoverHighlight.value = false;
    VrSettings.isPlayerFullScreen.value = true;
    await tester.pump();
    expect(_syncCalls.length, countAtDispose);
  });

  testWidgets(
    'full-screen still collects controls and filters video backdrop',
    (
      tester,
    ) async {
      VrSettings.isPlayerFullScreen.value = true;
      await _pumpOverlay(
        tester,
        body: Material(
          child: SizedBox.expand(
            key: const ValueKey('bodyRoot'),
            child: Stack(
              children: [
                Positioned.fill(
                  child: GestureDetector(
                    key: const ValueKey('videoBg'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () {},
                    child: const SizedBox.expand(),
                  ),
                ),
                Positioned(
                  left: 100,
                  top: 100,
                  child: InkWell(
                    key: const ValueKey('bgInk'),
                    onTap: () {},
                    child: const SizedBox(width: 1000, height: 700),
                  ),
                ),
                Positioned(
                  left: 40,
                  top: 60,
                  child: InkWell(
                    key: const ValueKey('ctrl'),
                    borderRadius: BorderRadius.circular(8),
                    onTap: () {},
                    child: const SizedBox(width: 120, height: 60),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await _pumpInitialScan(tester);

      expect(_syncCalls, isNotEmpty);
      final targets = _syncCalls.last;
      expect(targets, hasLength(1));
      final topLeft = tester.getTopLeft(find.byKey(const ValueKey('ctrl')));
      expect(targets.single, <String, int>{
        'l': (topLeft.dx * 2).round(),
        't': (topLeft.dy * 2).round(),
        'w': 240,
        'h': 120,
        'r': 16,
      });
      await _disposeOverlay(tester);
    },
  );

  testWidgets('route change clears targets immediately then rescans', (
    tester,
  ) async {
    await _pumpOverlay(
      tester,
      body: Material(
        child: SizedBox.expand(
          key: const ValueKey('bodyRoot'),
          child: Stack(
            children: [
              Positioned(
                left: 40,
                top: 60,
                child: InkWell(
                  borderRadius: BorderRadius.circular(12),
                  onTap: () {},
                  child: const SizedBox(width: 200, height: 100),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await _pumpInitialScan(tester);
    final initialTargets = _syncCalls.last;
    expect(initialTargets, hasLength(1));

    VrRouteObserver.routeVersion.value++;
    await tester.pump();
    expect(_syncCalls.last, isEmpty);

    await tester.pump(const Duration(milliseconds: 180));
    await tester.pump();
    expect(_syncCalls.last, initialTargets);
    await _disposeOverlay(tester);
  });

  testWidgets('600ms periodic rescan syncs Tab content changes', (
    tester,
  ) async {
    final tab = ValueNotifier<int>(0);
    addTearDown(tab.dispose);
    await _pumpOverlay(
      tester,
      body: Material(
        child: SizedBox.expand(
          key: const ValueKey('bodyRoot'),
          child: ValueListenableBuilder<int>(
            valueListenable: tab,
            builder: (context, value, _) => Stack(
              children: [
                Positioned(
                  left: value == 0 ? 40 : 300,
                  top: 60,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () {},
                    child: const SizedBox(width: 200, height: 100),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await _pumpInitialScan(tester);
    expect(_syncCalls.last.single['l'], 80);

    tab.value = 1;
    await tester.pump();
    expect(_syncCalls.last.single['l'], 80);

    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(_syncCalls.last.single['l'], 600);
    await _disposeOverlay(tester);
  });

  testWidgets(
    'no-radius target gets 8dp default radius; narrow strips skipped',
    (
      tester,
    ) async {
      await _pumpOverlay(
        tester,
        body: Material(
          child: SizedBox.expand(
            key: const ValueKey('bodyRoot'),
            child: Stack(
              children: [
                Positioned(
                  left: 50,
                  top: 50,
                  child: InkWell(
                    key: const ValueKey('plain'),
                    onTap: () {},
                    child: const SizedBox(width: 120, height: 60),
                  ),
                ),
                Positioned(
                  left: 100,
                  top: 200,
                  width: 300,
                  height: 300,
                  child: ClipRect(
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned(
                          left: 50,
                          top: 50,
                          child: InkWell(
                            key: const ValueKey('visibleInClip'),
                            borderRadius: BorderRadius.circular(10),
                            onTap: () {},
                            child: const SizedBox(width: 100, height: 60),
                          ),
                        ),
                        Positioned(
                          left: 20,
                          top: 290,
                          child: InkWell(
                            key: const ValueKey('narrowStrip'),
                            borderRadius: BorderRadius.circular(10),
                            onTap: () {},
                            child: const SizedBox(width: 200, height: 300),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await _pumpInitialScan(tester);

      final targets = _syncCalls.last;
      expect(targets, hasLength(2));
      final plainTopLeft = tester.getTopLeft(
        find.byKey(const ValueKey('plain')),
      );
      final plain = targets.firstWhere(
        (t) =>
            t['l'] == (plainTopLeft.dx * 2).round() &&
            t['t'] == (plainTopLeft.dy * 2).round(),
      );
      expect(plain, <String, int>{
        'l': (plainTopLeft.dx * 2).round(),
        't': (plainTopLeft.dy * 2).round(),
        'w': 240,
        'h': 120,
        'r': 16,
      });
      // The 200x300 target clipped to a 10dp-tall strip is dropped.
      expect(targets.any((t) => (t['h'] ?? 0) < 48), isFalse);
      await _disposeOverlay(tester);
    },
  );

  testWidgets('periodic rescan survives hover gate off/on toggle', (
    tester,
  ) async {
    final tab = ValueNotifier<int>(0);
    addTearDown(tab.dispose);
    await _pumpOverlay(
      tester,
      body: Material(
        child: SizedBox.expand(
          key: const ValueKey('bodyRoot'),
          child: ValueListenableBuilder<int>(
            valueListenable: tab,
            builder: (context, value, _) => Stack(
              children: [
                Positioned(
                  left: value == 0 ? 40 : 300,
                  top: 60,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () {},
                    child: const SizedBox(width: 200, height: 100),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await _pumpInitialScan(tester);
    expect(_syncCalls.last.single['l'], 80);

    VrSettings.enableHoverHighlight.value = false;
    await tester.pump();
    expect(_syncCalls.last, isEmpty);
    VrSettings.enableHoverHighlight.value = true;
    await tester.pump();
    expect(_syncCalls.last.single['l'], 80);

    tab.value = 1;
    await tester.pump();
    expect(_syncCalls.last.single['l'], 80);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(_syncCalls.last.single['l'], 600);
    await _disposeOverlay(tester);
  });

  testWidgets('collapsed AnimatedHeight hides gesture targets completely', (
    tester,
  ) async {
    await _pumpOverlay(
      tester,
      body: Material(
        child: SizedBox.expand(
          key: const ValueKey('bodyRoot'),
          child: Stack(
            children: [
              Positioned(
                left: 20,
                top: 20,
                child: AnimatedHeightWidgetExt(
                  expand: false,
                  duration: const Duration(milliseconds: 200),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {},
                    child: const SizedBox(
                      key: ValueKey('collapsedChild'),
                      width: 120,
                      height: 60,
                    ),
                  ),
                ),
              ),
              Positioned(
                left: 40,
                top: 200,
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () {},
                  child: const SizedBox(
                    key: ValueKey('visibleButton'),
                    width: 200,
                    height: 100,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await _pumpInitialScan(tester);
    final targets = _syncCalls.last;
    expect(targets, hasLength(1));
    final topLeft = tester.getTopLeft(
      find.byKey(const ValueKey('visibleButton')),
    );
    expect(targets.single['l'], (topLeft.dx * 2).round());
    expect(targets.single['t'], (topLeft.dy * 2).round());
    await _disposeOverlay(tester);
  });

  testWidgets('non-finite render rect is skipped without dropping siblings', (
    tester,
  ) async {
    await _pumpOverlay(
      tester,
      body: Material(
        child: SizedBox.expand(
          key: const ValueKey('bodyRoot'),
          child: Stack(
            children: [
              ExcludeSemantics(
                child: _NonFiniteTransformBox(
                  child: InkWell(
                    onTap: () {},
                    child: const SizedBox(
                      key: ValueKey('infiniteTarget'),
                      width: 120,
                      height: 60,
                    ),
                  ),
                ),
              ),
              Positioned(
                left: 40,
                top: 200,
                child: InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () {},
                  child: const SizedBox(
                    key: ValueKey('finiteButton'),
                    width: 200,
                    height: 100,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await _pumpInitialScan(tester);
    expect(tester.takeException(), isNull);
    final targets = _syncCalls.last;
    expect(targets, hasLength(1));
    final topLeft = tester.getTopLeft(
      find.byKey(const ValueKey('finiteButton')),
    );
    expect(targets.single['l'], (topLeft.dx * 2).round());
    expect(targets.single['t'], (topLeft.dy * 2).round());
    await _disposeOverlay(tester);
  });

  testWidgets('text-only popup buttons keep a full rounded touch target', (
    tester,
  ) async {
    await _pumpOverlay(
      tester,
      body: Material(
        child: SizedBox.expand(
          key: const ValueKey('bodyRoot'),
          child: Stack(
            children: [
              Positioned(
                left: 20,
                top: 30,
                child: StaticPopupMenuButton<double>(
                  tooltip: '倍速',
                  onSelected: (_) {},
                  itemBuilder: (_) => const <PopupMenuEntry<double>>[],
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 8),
                    child: Text('1.0X', style: TextStyle(fontSize: 13)),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await _pumpInitialScan(tester);
    final targets = _syncCalls.last;
    expect(targets, hasLength(1));
    expect(targets.single['h'], greaterThanOrEqualTo(64));
    expect(targets.single['w'], greaterThanOrEqualTo(64));
    expect(targets.single['r'], greaterThan(0));
    await _disposeOverlay(tester);
  });

  testWidgets('pressed InkWell tints on first frame and stays held', (
    tester,
  ) async {
    final boundaryKey = GlobalKey();
    final inkKey = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          useMaterial3: true,
          splashFactory: VrPressInk.splashFactory,
          splashColor: const Color.fromRGBO(0, 0, 255, 0.20),
          highlightColor: Colors.transparent,
          hoverColor: Colors.transparent,
          focusColor: Colors.transparent,
        ),
        home: Scaffold(
          body: Center(
            child: RepaintBoundary(
              key: boundaryKey,
              child: SizedBox(
                width: 300,
                height: 120,
                child: Material(
                  color: Colors.white,
                  child: Stack(
                    children: [
                      Positioned(
                        left: 90,
                        top: 30,
                        width: 120,
                        height: 60,
                        child: InkWell(
                          key: inkKey,
                          onTap: () {},
                          child: const SizedBox.expand(),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    final rest = (await tester.runAsync(
      () => _readPixel(boundaryKey, 150, 60),
    ))!;
    expect(rest.sublist(0, 3), everyElement(255));

    final gesture = await tester.startGesture(
      tester.getCenter(find.byKey(inkKey)),
    );
    await tester.pump();
    final first = (await tester.runAsync(
      () => _readPixel(boundaryKey, 150, 60),
    ))!;
    expect(first[0], lessThan(240));
    expect(first[2], greaterThanOrEqualTo(250));

    await tester.pump(const Duration(milliseconds: 500));
    final held = (await tester.runAsync(
      () => _readPixel(boundaryKey, 150, 60),
    ))!;
    expect(held[0], closeTo(first[0], 2));
    expect(held[2], closeTo(first[2], 2));
    final outside = (await tester.runAsync(
      () => _readPixel(boundaryKey, 30, 60),
    ))!;
    expect(outside.sublist(0, 3), everyElement(255));

    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    final released = (await tester.runAsync(
      () => _readPixel(boundaryKey, 150, 60),
    ))!;
    expect(released.sublist(0, 3), everyElement(255));
  });

  testWidgets('reverse animating route does not report stale controls', (
    tester,
  ) async {
    final controller = AnimationController(
      vsync: const TestVSync(),
      duration: const Duration(milliseconds: 200),
    );
    addTearDown(controller.dispose);
    controller.value = 1.0;

    await _pumpOverlayAboveNavigator(tester);
    await _pumpInitialScan(tester);
    tester
        .state<NavigatorState>(find.byType(Navigator).first)
        .push(_ReverseRoute(controller));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 650));
    await tester.pump();
    expect(_syncCalls.last, hasLength(1));

    controller.reverse();
    expect(controller.status, AnimationStatus.reverse);
    controller.stop();
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(_syncCalls.last, isEmpty);
    await _disposeOverlay(tester);
  });

  testWidgets('retries sync after transient PlatformException', (
    tester,
  ) async {
    var attempts = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_hoverChannel, (call) async {
          if (call.method == 'syncTargets') {
            attempts++;
            if (attempts == 1) {
              throw PlatformException(code: 'transient');
            }
          }
          return null;
        });
    await _pumpOverlay(
      tester,
      body: Material(
        child: SizedBox.expand(
          key: const ValueKey('bodyRoot'),
          child: Align(
            alignment: Alignment.topLeft,
            child: InkWell(
              onTap: () {},
              child: const SizedBox(width: 200, height: 100),
            ),
          ),
        ),
      ),
    );
    await _pumpInitialScan(tester);
    expect(attempts, 1);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();
    expect(attempts, greaterThanOrEqualTo(2));
    await _disposeOverlay(tester);
  });

  testWidgets('bottom navigation occludes page controls and stays on top', (
    tester,
  ) async {
    await _pumpOverlay(
      tester,
      body: _navOcclusionLayout(_testNavigationBar()),
    );
    await _pumpInitialScan(tester);

    final targets = _syncCalls.last;
    final navTopLeft = tester.getTopLeft(find.byType(NavigationBar));
    final navSize = tester.getSize(find.byType(NavigationBar));
    expect(navTopLeft, const Offset(0, 1840));
    expect(navSize, const Size(1080, 80));

    // Fully behind the bottom bar: dropped instead of leaking through it.
    expect(
      targets.where((target) => target['w'] == 160 && target['h'] == 60),
      isEmpty,
    );

    // Spanning card: bottom edge clipped to the bar's top, not removed.
    final spanning = targets
        .where((target) => target['l'] == 80 && target['t'] == 3400)
        .toList();
    expect(spanning, hasLength(1));
    expect(spanning.single['w'], 640);
    expect(spanning.single['h'], 280);

    // Navigation destinations stay intact and sort after page content (top).
    final navTargets = targets
        .where((target) => target['t'] == (navTopLeft.dy * 2).round())
        .toList();
    expect(navTargets, hasLength(3));
    for (var i = 0; i < navTargets.length; i++) {
      expect(navTargets[i]['l'], 720 * i);
      expect(navTargets[i]['w'], 720);
      expect(navTargets[i]['h'], 160);
    }
    expect(targets.indexOf(spanning.single), 0);
    expect(targets.sublist(1), navTargets);
    await _disposeOverlay(tester);
  });

  testWidgets('bottom navigation hidden offscreen does not clip body', (
    tester,
  ) async {
    // Translated fully below the viewport.
    await _pumpOverlay(
      tester,
      body: _navOcclusionLayout(
        SlideTransition(
          position: const AlwaysStoppedAnimation<Offset>(Offset(0, 1)),
          child: _testNavigationBar(),
        ),
      ),
    );
    await _pumpInitialScan(tester);
    var targets = _syncCalls.last;
    expect(targets, hasLength(2));
    expect(
      targets.singleWhere((target) => target['t'] == 3400)['h'],
      440,
    );
    expect(
      targets.where((target) => target['t'] == 3780),
      hasLength(1),
    );

    await _disposeOverlay(tester);

    // Offstage: subtree is skipped entirely, body remains unclipped.
    await _pumpOverlay(
      tester,
      body: _navOcclusionLayout(
        Offstage(offstage: true, child: _testNavigationBar()),
      ),
    );
    await _pumpInitialScan(tester);
    targets = _syncCalls.last;
    expect(targets, hasLength(2));
    expect(
      targets.singleWhere((target) => target['t'] == 3400)['h'],
      440,
    );
    expect(
      targets.where((target) => target['t'] == 3780),
      hasLength(1),
    );
    await _disposeOverlay(tester);
  });

  testWidgets('covered route bottom navigation does not clip current route', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 1920);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    _syncCalls.clear();
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: const MediaQueryData(
            size: Size(1080, 1920),
            devicePixelRatio: 2.0,
          ),
          child: VrGlobalOverlay(child: child!),
        ),
        home: _navOcclusionLayout(_testNavigationBar()),
      ),
    );
    await _pumpInitialScan(tester);
    Navigator.of(tester.element(find.byType(MainLayout))).push(
      MaterialPageRoute<void>(
        builder: (_) => Material(
          child: SizedBox.expand(
            child: Stack(
              fit: StackFit.expand,
              children: [
                Positioned(
                  left: 40,
                  top: 1860,
                  width: 120,
                  height: 50,
                  child: InkWell(
                    key: const ValueKey('currentPageBottom'),
                    onTap: () {},
                    child: const SizedBox.expand(),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump();

    final targets = _syncCalls.last;
    final bottom = targets
        .where((target) => target['t'] == 3720 && target['w'] == 240)
        .toList();
    expect(bottom, hasLength(1));
    expect(bottom.single['h'], 100);
    // Only the current route contributes; the covered route's nav vanished.
    expect(targets, hasLength(1));
    await _disposeOverlay(tester);
  });

  testWidgets('back pill stays above page controls with capsule radius', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1080, 1920);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    _syncCalls.clear();
    VrSettings.enableBackPill.value = true;

    await tester.pumpWidget(
      GetMaterialApp(
        home: const Material(child: SizedBox.expand()),
        getPages: [
          GetPage(
            name: '/detail',
            page: () => Material(
              child: SizedBox.expand(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Positioned(
                      left: 500,
                      top: 1860,
                      width: 60,
                      height: 60,
                      child: InkWell(
                        key: const ValueKey('underPill'),
                        onTap: () {},
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
        builder: (context, child) => MediaQuery(
          data: const MediaQueryData(
            size: Size(1080, 1920),
            devicePixelRatio: 2.0,
          ),
          child: VrGlobalOverlay(child: child!),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Get.toNamed('/detail');
    await tester.pumpAndSettle();
    VrRouteObserver.routeVersion.value++;
    await tester.pump();
    expect(Get.currentRoute, '/detail');
    expect(Get.key.currentState!.canPop(), isTrue);
    await _pumpInitialScan(tester);

    final targets = _syncCalls.last;
    expect(targets, hasLength(2));
    final underPill = tester.getTopLeft(
      find.byKey(const ValueKey('underPill')),
    );
    final pageTarget = targets.singleWhere(
      (target) =>
          target['l'] == (underPill.dx * 2).round() &&
          target['t'] == (underPill.dy * 2).round(),
    );
    final pill = targets.last;
    expect(identical(pill, pageTarget), isFalse);
    expect(targets.indexOf(pill), greaterThan(targets.indexOf(pageTarget)));
    expect(pill['r'], pill['h']! ~/ 2);
    expect(pill['r'], greaterThan(16));
    await _disposeOverlay(tester);
  });
}

class _ReverseRoute extends ModalRoute<void> {
  _ReverseRoute(this._controller)
    : super(settings: const RouteSettings(name: '/reverse'));

  final AnimationController _controller;

  @override
  Animation<double>? get animation => _controller;

  @override
  bool get isCurrent => true;

  @override
  bool get maintainState => true;

  @override
  bool get opaque => false;

  @override
  Color? get barrierColor => null;

  @override
  bool get barrierDismissible => false;

  @override
  String? get barrierLabel => null;

  @override
  Duration get transitionDuration => Duration.zero;

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    return Material(
      child: SizedBox.expand(
        key: const ValueKey('reverseBody'),
        child: Stack(
          children: [
            Positioned(
              left: 40,
              top: 60,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () {},
                child: const SizedBox(width: 200, height: 100),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child;
}
