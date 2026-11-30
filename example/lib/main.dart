import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:cookoo_video_export/cookoo_video_export.dart';

void main() => runApp(const MaterialApp(home: Example()));

/// A deliberately app-independent encoder sample: two seconds of moving bars.
class Example extends StatefulWidget {
  const Example({super.key});
  @override
  State<Example> createState() => _ExampleState();
}

class _ExampleState extends State<Example> {
  String status = 'Export a two-second 640 × 360 test video.';
  bool busy = false;
  VideoFile? original;
  CompositeCancellation? compositeCancellation;
  Future<void> export() async {
    setState(() {
      busy = true;
      status = 'Encoding…';
    });
    VideoSession? session;
    try {
      final directory = await Directory.systemTemp.createTemp('cookoo-export-');
      const encoder = VideoEncoder();
      session = await encoder.start(
        VideoSpec(
          codec: VideoCodec.h264,
          width: 640,
          height: 360,
          fpsNumerator: 30,
          bitrate: 2000000,
          outputPath: '${directory.path}/example.mp4',
        ),
      );
      for (var i = 0; i < 60; i++) {
        final recorder = ui.PictureRecorder();
        final canvas = Canvas(recorder)..drawColor(Colors.black, BlendMode.src);
        canvas.drawRect(
          Rect.fromLTWH(i * 8, 100, 80, 160),
          Paint()..color = Colors.amber,
        );
        final picture = recorder.endRecording();
        final frame = await picture.toImage(640, 360);
        try {
          await session.append(frame, i);
        } finally {
          frame.dispose();
          picture.dispose();
        }
      }
      final file = await session.finish();
      session = null;
      original = file;
      if (mounted) setState(() => status = '${file.path}\n${file.bytes} bytes');
    } catch (error) {
      if (mounted) setState(() => status = '$error');
    } finally {
      await session?.cancel();
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> composite() async {
    final source = original;
    if (source == null) return;
    final cancellation = CompositeCancellation();
    setState(() {
      busy = true;
      compositeCancellation = cancellation;
      status = 'Compositing…';
    });
    final directory = await Directory.systemTemp.createTemp(
      'cookoo-composite-',
    );
    try {
      final recorder = ui.PictureRecorder();
      final painter = TextPainter(
        text: const TextSpan(
          text: 'Composite onto source video',
          style: TextStyle(color: Colors.white, fontSize: 22),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      painter.paint(Canvas(recorder), Offset.zero);
      final picture = recorder.endRecording();
      final image = await picture.toImage(
        painter.width.ceil(),
        painter.height.ceil(),
      );
      final overlay = File('${directory.path}/caption.png');
      try {
        final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
        await overlay.writeAsBytes(png.buffer.asUint8List());
      } finally {
        painter.dispose();
        picture.dispose();
        image.dispose();
      }
      final file =
          await CompositeJob(
            sourcePath: source.path,
            outputSpec: CompositeOutputSpec(
              path: '${directory.path}/captioned.mp4',
            ),
            overlays: [
              OverlayTrack([
                OverlayImage(
                  path: overlay.path,
                  start: const Duration(milliseconds: 250),
                  end: const Duration(milliseconds: 1750),
                  left: 0.25,
                  top: 0.75,
                  width: 0.5,
                  height: 0.1,
                ),
              ]),
            ],
          ).run(
            cancel: cancellation,
            onProgress: (progress) {
              if (mounted) {
                setState(
                  () => status = 'Compositing ${(progress * 100).round()}%',
                );
              }
            },
          );
      if (mounted) setState(() => status = '${file.path}\n${file.bytes} bytes');
    } catch (error) {
      if (mounted) setState(() => status = '$error');
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          compositeCancellation = null;
        });
      }
    }
  }

  @override
  void dispose() {
    compositeCancellation?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Video encoder example')),
    body: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        children: [
          SelectableText(status),
          const SizedBox(height: 24),
          ElevatedButton(
            onPressed: busy ? null : export,
            child: const Text('Export sample'),
          ),
          ElevatedButton(
            onPressed: busy || original == null ? null : composite,
            child: const Text('Composite caption'),
          ),
          if (compositeCancellation case final cancellation?)
            TextButton(
              onPressed: cancellation.cancel,
              child: const Text('Cancel composite'),
            ),
        ],
      ),
    ),
  );
}
