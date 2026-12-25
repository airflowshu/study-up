import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:homework_app/widgets/image_grid.dart';

/// 1×1 的 PNG，测试里当作业图片。
const List<int> _png = <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, //
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, //
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, //
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, //
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00, //
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, //
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, //
  0x42, 0x60, 0x82, //
];

late Directory _tmp;

String _image(String name) {
  final f = File('${_tmp.path}/$name.png');
  f.writeAsBytesSync(_png);
  return f.path;
}

Future<void> _openViewer(
  WidgetTester tester, {
  required List<String> images,
  int initialIndex = 0,
  Size viewport = const Size(400, 800),
}) async {
  tester.view.physicalSize = viewport;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: Center(
            child: ElevatedButton(
              onPressed: () => openImageViewer(context, images, initialIndex),
              child: const Text('打开看图'),
            ),
          ),
        ),
      ),
    ),
  );

  await tester.tap(find.text('打开看图'));
  await tester.pumpAndSettle();

  // 等待本地 FileImage 异步解码完成
  for (var i = 0; i < 20; i++) {
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await tester.pump();
    if (find.byType(Image).evaluate().isNotEmpty) break;
  }
  await tester.pumpAndSettle();
}

Future<void> _doubleTapCenter(WidgetTester tester, Size viewport) async {
  final center = Offset(viewport.width / 2, viewport.height / 2);
  await tester.tapAt(center);
  await tester.pump(const Duration(milliseconds: 60));
  await tester.tapAt(center);
  await tester.pumpAndSettle();
}

double _maxSlideScale(WidgetTester tester) {
  var maxScale = 1.0;
  for (final widget in tester.widgetList<Transform>(find.byType(Transform))) {
    final s = widget.transform.getMaxScaleOnAxis();
    if (s > maxScale) maxScale = s;
  }
  return maxScale;
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    _tmp = Directory.systemTemp.createTempSync('photo_viewer_test');
  });

  tearDownAll(() {
    if (_tmp.existsSync()) _tmp.deleteSync(recursive: true);
  });

  testWidgets('默认大小：左右流畅切图，首尾边界给出清晰提示且自动消失', (tester) async {
    final imgs = [_image('p1'), _image('p2'), _image('p3')];
    const vp = Size(400, 800);
    await _openViewer(tester, images: imgs, initialIndex: 0, viewport: vp);

    expect(find.text('1 / 3'), findsOneWidget);

    // 第 1 张向右拖（试图看前面一张）→ 弹出首张提示
    await tester.dragFrom(const Offset(200, 400), const Offset(120, 0));
    await tester.pump(const Duration(milliseconds: 220));
    expect(find.text('已是第一张，前面没有图片了'), findsOneWidget);

    // 切到第 2 张时，首张提示立刻收起
    await tester.dragFrom(const Offset(320, 400), const Offset(-260, 0));
    await tester.pumpAndSettle();
    expect(find.text('2 / 3'), findsOneWidget);
    expect(find.text('已是第一张，前面没有图片了'), findsNothing);

    // 切到最后一张（第 3 张）
    await tester.dragFrom(const Offset(320, 400), const Offset(-260, 0));
    await tester.pumpAndSettle();
    expect(find.text('3 / 3'), findsOneWidget);

    // 最后一张继续向左拖（试图看后面一张）→ 弹出尾张提示
    await tester.dragFrom(const Offset(200, 400), const Offset(-120, 0));
    await tester.pump(const Duration(milliseconds: 220));
    expect(find.text('已是最后一张，后面没有图片了'), findsOneWidget);

    // 超过 1.5s 后提示自动淡出
    await tester.pump(const Duration(milliseconds: 1600));
    await tester.pumpAndSettle();
    expect(find.text('已是最后一张，后面没有图片了'), findsNothing);
  });

  testWidgets('从第 2 张滑回第 1 张：不会误触发首张边界提示', (tester) async {
    final imgs = [_image('n1'), _image('n2')];
    const vp = Size(400, 800);
    await _openViewer(tester, images: imgs, initialIndex: 1, viewport: vp);

    expect(find.text('2 / 2'), findsOneWidget);

    // 大幅右滑回到第 1 张（即使顺带拉过头也不该误弹提示）
    await tester.dragFrom(const Offset(40, 400), const Offset(340, 0));
    await tester.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
    expect(find.text('已是第一张，前面没有图片了'), findsNothing);
  });

  testWidgets('横屏双击铺满整屏后：单指横向跟手切图，离屏后自动复位缩放', (tester) async {
    final imgs = [_image('l1'), _image('l2'), _image('l3')];
    // 1×1 图在 800×400 横屏下 1x 为 400×400，双击按宽度铺满为 2.0×（横向无余量）
    const vp = Size(800, 400);
    await _openViewer(tester, images: imgs, initialIndex: 0, viewport: vp);

    await _doubleTapCenter(tester, vp);
    expect(_maxSlideScale(tester), greaterThan(1.8));

    // 放大态在第一张向右拖 → 同样给出首张边界提示
    await tester.dragFrom(const Offset(400, 200), const Offset(160, 0));
    await tester.pump(const Duration(milliseconds: 220));
    expect(find.text('已是第一张，前面没有图片了'), findsOneWidget);

    // 放大态向左滑 → 直接跟手切到第 2 张
    await tester.dragFrom(const Offset(680, 200), const Offset(-520, 0));
    await tester.pumpAndSettle();
    expect(find.text('2 / 3'), findsOneWidget);
    // 原先放大的第 1 张离屏后已静默复位为 1x
    expect(_maxSlideScale(tester), closeTo(1.0, 0.05));
  });

  testWidgets('竖屏双击放大 2.2× 后：拖至右边缘继续推进可无缝切到下一张', (tester) async {
    final imgs = [_image('v1'), _image('v2')];
    const vp = Size(400, 800);
    await _openViewer(tester, images: imgs, initialIndex: 0, viewport: vp);

    await _doubleTapCenter(tester, vp);
    expect(_maxSlideScale(tester), greaterThan(2.0));

    // 先把放大的图片拖到最右边缘（需要约 240px），再继续向左推进接力翻页
    await tester.timedDragFrom(
      const Offset(360, 400),
      const Offset(-340, 0),
      const Duration(milliseconds: 300),
    );
    await tester.pumpAndSettle();

    // 若第一次已到边缘，再来一次左滑应立即切到第 2 张
    if (find.text('1 / 2').evaluate().isNotEmpty) {
      await tester.dragFrom(const Offset(320, 400), const Offset(-260, 0));
      await tester.pumpAndSettle();
    }
    expect(find.text('2 / 2'), findsOneWidget);
  });

  testWidgets('双击缩放还原与单击退出看图', (tester) async {
    final imgs = [_image('s1'), _image('s2')];
    const vp = Size(400, 800);
    await _openViewer(tester, images: imgs, initialIndex: 0, viewport: vp);

    // 双击放大 → 再次双击还原
    await _doubleTapCenter(tester, vp);
    expect(_maxSlideScale(tester), greaterThan(2.0));

    await _doubleTapCenter(tester, vp);
    expect(_maxSlideScale(tester), closeTo(1.0, 0.05));

    // 单击退出看图（需等双击窗口过后再结算）
    await tester.tapAt(const Offset(200, 400));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.text('打开看图'), findsOneWidget);
  });
}
