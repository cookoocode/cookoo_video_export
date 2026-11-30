import 'dart:async';

import 'package:cookoo_video_export/cookoo_video_export.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('cookoo_video_export/composite');
  final messages =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const spec = CompositeOutputSpec(path: '/out/result.mp4');

  tearDown(() => messages.setMockMethodCallHandler(channel, null));

  test('composite sends ordered tracks and returns the finalized destination',
      () async {
    messages.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'start');
      expect(call.arguments['audio'], 'passthrough');
      final track =
          (call.arguments['tracks'] as List<Object?>).single as List<Object?>;
      final overlay = track.single as Map<Object?, Object?>;
      expect(overlay['startUs'], 100000);
      expect(overlay['endUs'], 200000);
      expect(overlay['keyframes'], [
        {'timeUs': 0, 'scale': 0.8},
      ]);
      return {
        'path': spec.path,
        'bytes': 12,
        'metrics': {'frames': 6}
      };
    });
    final progress = <double>[];
    final result = await CompositeJob(
      sourcePath: '/in/source.mp4',
      outputSpec: spec,
      overlays: [
        OverlayTrack([
          const OverlayImage(
            path: '/in/caption.png',
            start: Duration(milliseconds: 100),
            end: Duration(milliseconds: 200),
            left: 0.1,
            top: 0.5,
            width: 0.8,
            height: 0.2,
            keyframes: [OverlayKeyframe(time: Duration.zero, scale: 0.8)],
          ),
        ]),
      ],
    ).run(onProgress: progress.add);
    expect(result.path, spec.path);
    expect(result.metrics['frames'], 6);
    expect(progress.last, 1);
  });

  test('cancellation reaches the native job with the same id', () async {
    final cancellation = CompositeCancellation();
    final finished = Completer<Object?>();
    Object? id;
    messages.setMockMethodCallHandler(channel, (call) {
      if (call.method == 'start') {
        id = call.arguments['id'];
        return finished.future;
      }
      expect(call.method, 'cancel');
      expect(call.arguments['id'], id);
      finished.completeError(PlatformException(code: 'cancelled'));
      return Future.value();
    });
    final export = CompositeJob(
      sourcePath: '/in/source.mp4',
      outputSpec: spec,
      overlays: [],
    ).run(cancel: cancellation);
    final check = expectLater(
        export,
        throwsA(isA<PlatformException>()
            .having((e) => e.code, 'code', 'cancelled')));
    cancellation.cancel();
    await check;
  });
}
