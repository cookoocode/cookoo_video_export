package com.cookoo.cookoo_video_export

import java.nio.ByteBuffer

internal class YuvOutputPlane(
    buffer: ByteBuffer,
    private val rowStride: Int,
    private val pixelStride: Int,
    columns: Int,
) {
    private val buffer = buffer.duplicate()
    private val stridedRow = if (pixelStride == 1) null else ByteArray((columns - 1) * pixelStride + 1)

    fun writeRow(row: Int, samples: ByteArray) {
        val offset = row * rowStride
        buffer.position(offset)
        val scratch = stridedRow
        if (scratch == null) {
            buffer.put(samples)
        } else {
            // Chroma planes can be offset views of the same interleaved buffer.
            // Keep bytes between samples, including any previously written
            // chroma values, and stop at the last sample in the visible row.
            buffer.get(scratch)
            for (column in samples.indices) scratch[column * pixelStride] = samples[column]
            buffer.position(offset)
            buffer.put(scratch)
        }
    }
}

/** BT.709 limited-range conversion with chroma averaged over each 2×2 RGB block. */
internal class RgbaToYuv420(private val width: Int, private val height: Int) {
    private val lumaRow = ByteArray(width)
    private val cbRow = ByteArray(width / 2)
    private val crRow = ByteArray(width / 2)

    fun write(rgba: ByteArray, y: YuvOutputPlane, u: YuvOutputPlane, v: YuvOutputPlane) {
        for (row in 0 until height) {
            var src = row * width * 4
            for (column in lumaRow.indices) {
                val r = rgba[src].toInt() and 0xFF
                val g = rgba[src + 1].toInt() and 0xFF
                val b = rgba[src + 2].toInt() and 0xFF
                lumaRow[column] = (((47 * r + 157 * g + 16 * b + 128) shr 8) + 16).toByte()
                src += 4
            }
            y.writeRow(row, lumaRow)
        }
        for (row in 0 until height / 2) {
            for (column in cbRow.indices) {
                val a = (row * 2 * width + column * 2) * 4
                val c = a + width * 4
                val r = average(rgba, a, c)
                val g = average(rgba, a + 1, c + 1)
                val b = average(rgba, a + 2, c + 2)
                cbRow[column] = (((-26 * r - 86 * g + 112 * b + 128) shr 8) + 128).toByte()
                crRow[column] = (((112 * r - 102 * g - 10 * b + 128) shr 8) + 128).toByte()
            }
            u.writeRow(row, cbRow)
            v.writeRow(row, crRow)
        }
    }

    private fun average(rgba: ByteArray, a: Int, c: Int): Int =
        ((rgba[a].toInt() and 0xFF) + (rgba[a + 4].toInt() and 0xFF) +
            (rgba[c].toInt() and 0xFF) + (rgba[c + 4].toInt() and 0xFF)) shr 2
}
