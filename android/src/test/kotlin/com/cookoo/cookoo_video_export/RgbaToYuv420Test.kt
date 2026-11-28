package com.cookoo.cookoo_video_export

import java.nio.ByteBuffer
import org.junit.Assert.assertArrayEquals
import org.junit.Test

class RgbaToYuv420Test {
    private val red = 0xFF0000
    private val green = 0x00FF00
    private val blue = 0x0000FF
    private val white = 0xFFFFFF

    @Test
    fun writesPlanarRowsWithoutTouchingPaddingOrReadingPastFinalSample() {
        val y = filledBuffer(10)
        val u = filledBuffer(3)
        val v = filledBuffer(3)
        RgbaToYuv420(4, 2).write(
            rgba(red, green, red, red, blue, white, red, red),
            YuvOutputPlane(y, 6, 1, 4),
            YuvOutputPlane(u, 3, 1, 2),
            YuvOutputPlane(v, 3, 1, 2),
        )
        assertArrayEquals(intArrayOf(63, 172, 63, 63, 126, 126, 32, 235, 63, 63), bytes(y))
        assertArrayEquals(intArrayOf(128, 102, 126), bytes(u))
        assertArrayEquals(intArrayOf(128, 240, 126), bytes(v))
    }

    @Test
    fun preservesAliasedChromaAndRowPaddingInBothInterleaveOrders() {
        for (cbOffset in 0..1) {
            val chroma = filledBuffer(10)
            val y = filledBuffer(16)
            val converter = RgbaToYuv420(4, 4)
            converter.write(
                rgba(red, green, red, red, blue, white, red, red,
                    red, green, red, red, blue, white, red, red),
                YuvOutputPlane(y, 4, 1, 4),
                YuvOutputPlane(view(chroma, cbOffset), 6, 2, 2),
                YuvOutputPlane(view(chroma, 1 - cbOffset), 6, 2, 2),
            )

            val secondBlock = if (cbOffset == 0) intArrayOf(102, 240) else intArrayOf(240, 102)
            assertArrayEquals(
                intArrayOf(128, 128, *secondBlock, 126, 126, 128, 128, *secondBlock),
                bytes(chroma),
            )
        }
    }

    private fun rgba(vararg rgb: Int): ByteArray = ByteArray(rgb.size * 4).also { buffer ->
        for ((index, pixel) in rgb.withIndex()) {
            val offset = index * 4
            buffer[offset] = (pixel shr 16).toByte()
            buffer[offset + 1] = (pixel shr 8).toByte()
            buffer[offset + 2] = pixel.toByte()
            buffer[offset + 3] = -1
        }
    }

    private fun filledBuffer(size: Int): ByteBuffer = ByteBuffer.allocateDirect(size).also { buffer ->
        for (index in 0 until size) buffer.put(index, 126.toByte())
    }

    private fun view(buffer: ByteBuffer, offset: Int): ByteBuffer =
        buffer.duplicate().apply { position(offset) }.slice()

    private fun bytes(buffer: ByteBuffer): IntArray =
        IntArray(buffer.capacity()) { buffer.get(it).toInt() and 0xFF }
}
