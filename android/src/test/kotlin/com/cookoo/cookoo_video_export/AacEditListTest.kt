package com.cookoo.cookoo_video_export

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.nio.ByteBuffer

class AacEditListTest {
    @get:Rule val directory = TemporaryFolder()

    @Test
    fun copiesAudioEditWithConvertedMovieTimescaleWithoutRelocatingMedia() {
        val source = directory.newFile().apply {
            writeBytes(movie(1000, 30_000, true))
        }
        val media = box("mdat", byteArrayOf(1, 2, 3, 4))
        val original = movie(10_000, 300_000, false)
        val output = directory.newFile().apply { writeBytes(original + media) }

        AacEditList.restore(source, output)

        val updated = output.readBytes()
        assertEquals("free", updated.copyOfRange(4, 8).decodeToString())
        assertArrayEquals(media, updated.copyOfRange(original.size, original.size + media.size))
        val editOffset = updated.indices.first {
            updated.copyOfRange(it, minOf(it + 4, updated.size)).contentEquals("elst".encodeToByteArray())
        } + 4
        val edit = ByteBuffer.wrap(updated, editOffset, 28)
        assertEquals(0x01000000, edit.int)
        assertEquals(1, edit.int)
        assertEquals(300_000L, edit.long)
        assertEquals(1024L, edit.long)
        assertEquals(0x10000, edit.int)
    }

    @Test
    fun rejectsAnAudioSampleCountChange() {
        val source = directory.newFile().apply { writeBytes(movie(1000, 30_000, true)) }
        val output = directory.newFile().apply { writeBytes(movie(1000, 30_000, false, samples = 646)) }
        assertThrows(IllegalArgumentException::class.java) { AacEditList.restore(source, output) }
    }

    private fun movie(scale: Int, duration: Int, withEdit: Boolean, samples: Int = 647): ByteArray {
        val movieHeader = header("mvhd", scale, duration)
        val trackHeader = box("tkhd", ByteBuffer.allocate(24).putInt(20, duration).array())
        val handler = box("hdlr", ByteBuffer.allocate(12).putInt(8, 0x736f756e).array())
        val sampleSizes = box("stsz", ByteBuffer.allocate(12).putInt(8, samples).array())
        val sampleDescription = box("stsd", ByteBuffer.allocate(16).putInt(12, 0x6d703461).array())
        val audio = box("mdia", header("mdhd", 22_050, 662_528) + handler +
            box("minf", box("stbl", sampleSizes + sampleDescription)))
        val edit = if (!withEdit) byteArrayOf() else box("edts", box("elst", ByteBuffer.allocate(20)
            .putInt(0).putInt(1).putInt(duration).putInt(1024).putInt(0x10000).array()))
        return box("moov", movieHeader + box("trak", trackHeader + edit + audio))
    }

    private fun header(name: String, scale: Int, duration: Int) = box(
        name, ByteBuffer.allocate(20).putInt(12, scale).putInt(16, duration).array(),
    )

    private fun box(name: String, payload: ByteArray): ByteArray =
        ByteBuffer.allocate(payload.size + 8).putInt(payload.size + 8).put(name.encodeToByteArray()).put(payload).array()
}
