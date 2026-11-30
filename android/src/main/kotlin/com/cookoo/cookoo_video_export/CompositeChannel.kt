package com.cookoo.cookoo_video_export

import android.content.Context
import android.media.metrics.LogSessionId
import android.net.Uri
import android.os.SystemClock
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.DefaultVideoFrameProcessor
import androidx.media3.effect.OverlayEffect
import androidx.media3.transformer.Codec
import androidx.media3.transformer.Composition
import androidx.media3.transformer.DefaultEncoderFactory
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteBuffer

@UnstableApi
internal class CompositeChannel(private val context: Context) : MethodChannel.MethodCallHandler {
    private data class Job(
        val transformer: Transformer,
        val temporary: File,
        val output: File,
        val result: MethodChannel.Result,
    )

    private val jobs = mutableMapOf<String, Job>()

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val id = call.argument<String>("id")
        if (id == null) {
            result.error("invalid_arguments", "Missing composite job id.", null)
            return
        }
        try {
            when (call.method) {
                "start" -> start(id, call, result)
                "progress" -> {
                    val holder = ProgressHolder()
                    val progress = jobs[id]?.transformer?.getProgress(holder)
                    result.success(if (progress == Transformer.PROGRESS_STATE_AVAILABLE) holder.progress / 100.0 else null)
                }
                "cancel" -> {
                    cancel(id)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (error: Exception) {
            result.error("composite_failed", error.message, null)
        }
    }

    private fun start(id: String, call: MethodCall, result: MethodChannel.Result) {
        val started = SystemClock.elapsedRealtimeNanos()
        val source = File(requireNotNull(call.argument<String>("source"))).canonicalFile
        val output = File(requireNotNull(call.argument<String>("output"))).canonicalFile
        require(source.isFile && source != output && !output.exists()) { "Source must exist and output must be a new file." }
        require(id !in jobs && jobs.values.none { it.output == output }) { "A composite job already owns this destination." }
        val tracks = requireNotNull(call.argument<List<List<Map<String, Any>>>>("tracks"))
        val overlays = tracks.filter { it.isNotEmpty() }.map { track ->
            CompositeBitmapOverlay(track.map(::TimedImage))
        }
        val passthrough = call.argument<String>("audio") == "passthrough"
        val encoder = TimedEncoder(
            DefaultEncoderFactory.Builder(context)
                .setRequestedVideoEncoderSettings(VideoEncoderSettings.Builder().setBitrate(8_000_000).build())
                .setEnableFallback(false)
                .build(),
            reencode = !passthrough,
        )
        val item = EditedMediaItem.Builder(MediaItem.fromUri(Uri.fromFile(source)))
            .setEffects(Effects(emptyList(), listOf(OverlayEffect(overlays))))
            .build()
        val composition = Composition.Builder(EditedMediaItemSequence.Builder(item).build())
            .setHdrMode(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL)
            .build()
        val temporary = File.createTempFile("composite-", ".mp4", output.parentFile)
        val transformer = Transformer.Builder(context)
            .setAudioMimeType(MimeTypes.AUDIO_AAC)
            .setVideoMimeType(MimeTypes.VIDEO_H264)
            .setEncoderFactory(encoder)
            .setPortraitEncodingEnabled(true)
            .setVideoFrameProcessorFactory(
                DefaultVideoFrameProcessor.Factory.Builder()
                    .setSdrWorkingColorSpace(DefaultVideoFrameProcessor.WORKING_COLOR_SPACE_ORIGINAL)
                    .build()
            )
            .addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, export: ExportResult) {
                    if (jobs.remove(id) == null) return
                    try {
                        if (passthrough) {
                            require(export.audioEncoderName == null) { "Source AAC could not be passed through." }
                            AacEditList.restore(source, temporary)
                        }
                        check(!output.exists() && temporary.renameTo(output)) { "Could not save composite MP4." }
                        result.success(mapOf(
                            "path" to output.path,
                            "bytes" to output.length(),
                            "metrics" to mapOf(
                                "frames" to export.videoFrameCount,
                                "width" to export.width,
                                "height" to export.height,
                                "outputMs" to export.durationMs,
                                "videoEncoder" to export.videoEncoderName,
                                "nativeMs" to (SystemClock.elapsedRealtimeNanos() - started) / 1_000_000.0,
                                "nativeFirstEncodedMs" to encoder.firstFrameNanos.takeIf { it > 0 }
                                    ?.let { (it - started) / 1_000_000.0 },
                                "bitmapAllocations" to overlays.sumOf { it.allocations },
                                "bitmapReuses" to overlays.sumOf { it.reuses },
                                "overlayNativeCachePeakBytes" to overlays.sumOf { it.peakPoolBytes },
                            ),
                        ))
                    } catch (error: Exception) {
                        temporary.delete()
                        result.error("composite_failed", error.message, null)
                    }
                }

                override fun onError(composition: Composition, export: ExportResult, error: ExportException) {
                    if (jobs.remove(id) == null) return
                    temporary.delete()
                    result.error("composite_failed", error.errorCodeName, error.stackTraceToString())
                }
            })
            .build()
        jobs[id] = Job(transformer, temporary, output, result)
        try {
            transformer.start(composition, temporary.path)
        } catch (error: Exception) {
            jobs.remove(id)
            temporary.delete()
            throw error
        }
    }

    private fun cancel(id: String) {
        val job = jobs.remove(id) ?: return
        try {
            job.transformer.cancel()
        } finally {
            job.temporary.delete()
            job.result.error("cancelled", "Composite export cancelled.", null)
        }
    }

    fun close() {
        jobs.keys.toList().forEach(::cancel)
    }
}

@UnstableApi
private class TimedEncoder(
    private val encoder: Codec.EncoderFactory,
    private val reencode: Boolean,
) : Codec.EncoderFactory by encoder {
    @Volatile var firstFrameNanos = 0L
        private set

    override fun audioNeedsEncoding() = reencode || encoder.audioNeedsEncoding()

    override fun createForVideoEncoding(format: Format, logSessionId: LogSessionId?): Codec {
        val video = encoder.createForVideoEncoding(format, logSessionId)
        return object : Codec by video {
            override fun getOutputBuffer(): ByteBuffer? {
                val buffer = video.outputBuffer
                if (firstFrameNanos == 0L && buffer?.hasRemaining() == true) {
                    firstFrameNanos = SystemClock.elapsedRealtimeNanos()
                }
                return buffer
            }
        }
    }
}
