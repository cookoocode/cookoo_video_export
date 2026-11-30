package com.cookoo.cookoo_video_export

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import androidx.media3.common.OverlaySettings
import androidx.media3.common.util.Size
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.BitmapOverlay
import androidx.media3.effect.StaticOverlaySettings
import java.io.File

internal class TimedImage(values: Map<String, Any>) {
    val path = values.getValue("path") as String
    val start = (values.getValue("startUs") as Number).toLong()
    val end = (values.getValue("endUs") as Number).toLong()
    val left = (values.getValue("left") as Number).toFloat()
    val top = (values.getValue("top") as Number).toFloat()
    val width = (values.getValue("width") as Number).toFloat()
    val height = (values.getValue("height") as Number).toFloat()
    @Suppress("UNCHECKED_CAST")
    private val keyframes = (values.getValue("keyframes") as List<Map<String, Number>>).map { frame ->
        (frame.getValue("timeUs") as Number).toLong() to (frame.getValue("scale") as Number).toFloat()
    }

    fun scale(timeUs: Long): Float {
        val relative = timeUs - start
        val next = keyframes.indexOfFirst { it.first >= relative }
        if (next < 0) return keyframes.lastOrNull()?.second ?: 1f
        val (to, finish) = keyframes[next]
        if (next == 0) return finish
        val (from, begin) = keyframes[next - 1]
        return begin + (finish - begin) * (relative - from).toFloat() / (to - from)
    }
}

@UnstableApi
internal class CompositeBitmapOverlay(private val images: List<TimedImage>) : BitmapOverlay() {
    // BitmapOverlay skips texture upload when the instance equals its previous bitmap.
    // Alternating two slots keeps that check valid and bounds decoded memory per layer.
    private val slots = arrayOfNulls<Bitmap>(2)
    private val transparent = Bitmap.createBitmap(1, 1, Bitmap.Config.ARGB_8888)
    private val options = BitmapFactory.Options().apply {
        inMutable = true
        inPreferredConfig = Bitmap.Config.ARGB_8888
        inPremultiplied = false
    }
    private var slot = 0
    private var path: String? = null
    private lateinit var size: Size

    var allocations = 0
        private set
    var reuses = 0
        private set
    var peakPoolBytes = 0
        private set

    override fun configure(videoSize: Size) {
        size = videoSize
    }

    override fun getBitmap(presentationTimeUs: Long): Bitmap {
        val next = imageAt(presentationTimeUs) ?: return transparent
        if (path == next.path) return requireNotNull(slots[slot])
        val target = 1 - slot
        val spare = slots[target]
        options.inBitmap = spare
        val reusable = try {
            File(next.path).inputStream().use { BitmapFactory.decodeStream(it, null, options) }
        } catch (error: IllegalArgumentException) {
            if (spare == null) throw error
            null
        } finally {
            options.inBitmap = null
        }
        val decoded = reusable ?: run {
            checkNotNull(spare) { "Could not decode PNG overlay." }
            slots[target] = null
            spare.recycle()
            checkNotNull(File(next.path).inputStream().use { BitmapFactory.decodeStream(it, null, options) }) {
                "Could not decode PNG overlay."
            }
        }
        if (decoded === spare) {
            reuses++
        } else {
            allocations++
            if (spare?.isRecycled == false) spare.recycle()
        }
        slots[target] = decoded
        peakPoolBytes = maxOf(peakPoolBytes, slots.sumOf { it?.allocationByteCount ?: 0 })
        slot = target
        path = next.path
        return decoded
    }

    override fun getOverlaySettings(presentationTimeUs: Long): OverlaySettings {
        val image = imageAt(presentationTimeUs) ?: return StaticOverlaySettings.Builder().build()
        val bitmap = getBitmap(presentationTimeUs)
        val scale = image.scale(presentationTimeUs)
        return StaticOverlaySettings.Builder()
            .setBackgroundFrameAnchor(2f * (image.left + image.width / 2f) - 1f, 1f - 2f * (image.top + image.height / 2f))
            .setScale(image.width * size.width / bitmap.width * scale, image.height * size.height / bitmap.height * scale)
            .build()
    }

    private fun imageAt(timeUs: Long): TimedImage? {
        val result = images.binarySearchBy(timeUs, selector = TimedImage::start)
        val index = if (result >= 0) result else -result - 2
        return images.getOrNull(index)?.takeIf { timeUs < it.end }
    }

    override fun release() {
        try {
            super.release()
        } finally {
            slots.forEach { it?.recycle() }
            transparent.recycle()
        }
    }
}
