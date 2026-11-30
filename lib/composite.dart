import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// Select whether to preserve AAC packets or encode a new AAC track.
enum AudioPolicy { passthrough, reencode }

/// MP4 destination for the source-video compositor. Video dimensions and
/// presentation times come from the source in display orientation.
final class CompositeOutputSpec {
  const CompositeOutputSpec({required this.path});

  final String path;
}

/// Relative-to-overlay-time scale, interpolated about the image center.
final class OverlayKeyframe {
  const OverlayKeyframe({required this.time, required this.scale});

  final Duration time;
  final double scale;

  Map<String, Object> _wire() => {
        'timeUs': time.inMicroseconds,
        'scale': scale,
      };
}

/// One timed PNG in normalized display coordinates, with a top-left origin.
final class OverlayImage {
  const OverlayImage({
    required this.path,
    required this.start,
    required this.end,
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    this.keyframes = const [],
  });

  final String path;
  final Duration start;
  final Duration end;
  final double left;
  final double top;
  final double width;
  final double height;
  final List<OverlayKeyframe> keyframes;

  Map<String, Object> _wire() {
    if (path.isEmpty ||
        start.isNegative ||
        start >= end ||
        !left.isFinite ||
        !top.isFinite ||
        !width.isFinite ||
        !height.isFinite ||
        width <= 0 ||
        height <= 0) {
      throw ArgumentError('Invalid timed overlay image.');
    }
    var previous = -1;
    for (final keyframe in keyframes) {
      final timestamp = keyframe.time.inMicroseconds;
      if (timestamp <= previous ||
          keyframe.time > end - start ||
          !keyframe.scale.isFinite ||
          keyframe.scale <= 0) {
        throw ArgumentError('Invalid overlay transform order or scale.');
      }
      previous = timestamp;
    }
    return {
      'path': path,
      'startUs': start.inMicroseconds,
      'endUs': end.inMicroseconds,
      'left': left,
      'top': top,
      'width': width,
      'height': height,
      'keyframes': keyframes.map((keyframe) => keyframe._wire()).toList(),
    };
  }
}

/// Non-overlapping overlays in one layer. Later tracks draw over earlier ones.
final class OverlayTrack {
  OverlayTrack(Iterable<OverlayImage> images)
      : images = List.unmodifiable(images);

  final List<OverlayImage> images;

  List<Map<String, Object>> _wire() {
    var end = Duration.zero;
    return [
      for (final image in images)
        () {
          if (image.start < end) {
            throw ArgumentError(
                'Overlays on one track must be ordered and non-overlapping.');
          }
          end = image.end;
          return image._wire();
        }(),
    ];
  }
}

/// Cooperative cancellation token. The native job removes its partial file.
final class CompositeCancellation {
  final _cancelled = Completer<void>();
  bool get isCancelled => _cancelled.isCompleted;
  void cancel() {
    if (!isCancelled) _cancelled.complete();
  }
}

/// The finalized MP4 and optional native export measurements.
final class CompositeResult {
  const CompositeResult(this.path, this.bytes, this.metrics);

  final String path;
  final int bytes;
  final Map<String, Object?> metrics;
}

/// Composites timed PNG overlays onto a local video without transferring its
/// decoded frames through Dart. Each invocation is a separate export job.
final class CompositeJob {
  CompositeJob({
    required this.sourcePath,
    required this.outputSpec,
    required Iterable<OverlayTrack> overlays,
    this.audio = AudioPolicy.passthrough,
  }) : overlays = List.unmodifiable(overlays);

  static const _channel = MethodChannel('cookoo_video_export/composite');
  static int _id = 0;

  final String sourcePath;
  final CompositeOutputSpec outputSpec;
  final List<OverlayTrack> overlays;
  final AudioPolicy audio;

  Future<CompositeResult> run({
    void Function(double fraction)? onProgress,
    CompositeCancellation? cancel,
  }) async {
    final source = File(sourcePath).absolute.path;
    final output = File(outputSpec.path).absolute.path;
    if (sourcePath.isEmpty ||
        outputSpec.path.isEmpty ||
        source == output ||
        !output.toLowerCase().endsWith('.mp4')) {
      throw ArgumentError(
          'Composite export requires a separate local MP4 destination.');
    }
    if (cancel?.isCancelled == true) {
      throw PlatformException(code: 'cancelled', message: 'Export cancelled.');
    }
    final id = '${DateTime.now().microsecondsSinceEpoch}-${_id++}';
    final arguments = {'id': id};
    final done = Completer<void>();
    final job = _channel.invokeMapMethod<String, Object?>('start', {
      ...arguments,
      'source': source,
      'output': output,
      'audio': audio.name,
      'tracks': overlays.map((track) => track._wire()).toList(),
    });
    if (cancel != null) {
      unawaited(
          Future.any<void>([cancel._cancelled.future, done.future]).then((_) {
        if (!done.isCompleted) {
          unawaited(_channel
              .invokeMethod<void>('cancel', arguments)
              .catchError((Object _) {}));
        }
      }));
    }
    var polling = false;
    final timer = onProgress == null
        ? null
        : Timer.periodic(
            const Duration(milliseconds: 150),
            (_) async {
              if (polling || done.isCompleted) return;
              polling = true;
              try {
                final value =
                    await _channel.invokeMethod<double>('progress', arguments);
                if (!done.isCompleted && value != null) onProgress(value);
              } on PlatformException {
                // The result of start owns job failures.
              } finally {
                polling = false;
              }
            },
          );
    try {
      final result = await job;
      if (result == null) {
        throw StateError('The compositor returned no output.');
      }
      final composite = CompositeResult(
        result['path'] as String,
        result['bytes'] as int,
        Map.unmodifiable(
            result['metrics'] as Map<Object?, Object?>? ?? const {}),
      );
      onProgress?.call(1);
      return composite;
    } finally {
      done.complete();
      timer?.cancel();
    }
  }
}
