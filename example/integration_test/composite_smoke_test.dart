import 'dart:io';
import 'dart:ui' as ui;

import 'package:cookoo_video_export/cookoo_video_export.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

Future<ui.Image> _solid(int width, int height, ui.Color color) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(color, ui.BlendMode.src);
  final picture = recorder.endRecording();
  try {
    return await picture.toImage(width, height);
  } finally {
    picture.dispose();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('composites two timed PNG states through the native channel', (
    _,
  ) async {
    final directory = await Directory.systemTemp.createTemp('composite-smoke-');
    final source = '${directory.path}/source.mp4';
    final output = '${directory.path}/output.mp4';
    try {
      final encoder = await const VideoEncoder().start(
        VideoSpec(
          width: 320,
          height: 240,
          fpsNumerator: 30,
          bitrate: 500000,
          codec: VideoCodec.h264,
          outputPath: source,
        ),
      );
      final frame = await _solid(320, 240, const ui.Color(0xFF224488));
      try {
        for (var i = 0; i < 30; i++) {
          await encoder.append(frame, i);
        }
        await encoder.finish();
      } finally {
        frame.dispose();
      }
      final pngs = <File>[];
      for (final (i, color) in [
        const ui.Color(0xCCFFFF00),
        const ui.Color(0xAAFF0000),
      ].indexed) {
        final image = await _solid(32 + i * 8, 24, color);
        try {
          final data = (await image.toByteData(
            format: ui.ImageByteFormat.png,
          ))!;
          pngs.add(
            await File('${directory.path}/$i.png')
                .writeAsBytes(data.buffer.asUint8List()),
          );
        } finally {
          image.dispose();
        }
      }
      final progress = <double>[];
      final result = await CompositeJob(
        sourcePath: source,
        outputSpec: CompositeOutputSpec(path: output),
        overlays: [
          OverlayTrack([
            for (final (i, png) in pngs.indexed)
              OverlayImage(
                path: png.path,
                start: Duration(milliseconds: i * 300),
                end: Duration(milliseconds: (i + 1) * 300),
                left: 0.25,
                top: 0.5,
                width: 0.25,
                height: 0.25,
              ),
          ]),
        ],
      ).run(onProgress: progress.add);
      expect(result.bytes, greaterThan(0));
      expect(await File(output).length(), result.bytes);
      expect(progress.last, 1.0);
    } finally {
      await directory.delete(recursive: true);
    }
  });
}
