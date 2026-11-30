package com.cookoo.cookoo_video_export

import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import kotlin.math.roundToLong

/** Preserves a source AAC track's single, unity-rate edit after a sample-for-sample remux. */
internal object AacEditList {
    fun restore(source: File, output: File) {
        val original = RandomAccessFile(source, "r").use { readMovie(it).movie }
        val sourceAudio = audioTrack(original) ?: return
        val edits = sourceAudio.child("edts")?.child("elst") ?: return
        val edit = edits.buffer
        val editVersion = edit.get(0).toInt()
        require(editVersion in 0..1 && edit.getInt(4) == 1) { "Unsupported AAC edit list." }
        val segment = edit.duration(8, editVersion)
        val mediaStart = if (editVersion == 0) edit.getInt(12).toLong() else edit.getLong(16)
        require(mediaStart >= 0 && edit.getInt(if (editVersion == 0) 16 else 24) == 0x10000) {
            "Unsupported AAC edit rate or offset."
        }

        RandomAccessFile(output, "rw").use { file ->
            val (movie, offset) = readMovie(file)
            val outputAudio = requireNotNull(audioTrack(movie))
            val sourceMedia = sourceAudio.required("mdia")
            val outputMedia = outputAudio.required("mdia")
            require(isAac(sourceMedia) && isAac(outputMedia)) { "AAC passthrough was not preserved." }
            val audioScale = timescale(sourceMedia.required("mdhd"))
            require(audioScale == timescale(outputMedia.required("mdhd"))) { "AAC timescale changed." }
            require(sampleCount(sourceMedia) == sampleCount(outputMedia)) { "AAC sample count changed." }

            val movieHeader = movie.required("mvhd")
            val duration = (segment.toDouble() * timescale(movieHeader) /
                timescale(original.required("mvhd"))).roundToLong()
            val trackHeader = outputAudio.required("tkhd")
            val newTrackHeader = trackHeader.withDuration(trackDurationOffset(trackHeader), duration)
            val correctedEdit = Box("elst", ByteBuffer.allocate(28)
                .putInt(0x01000000).putInt(1).putLong(duration).putLong(mediaStart).putInt(0x10000).array())
            val correctedTrack = Box.container("trak",
                outputAudio.children().filter { it.type != "edts" }.map {
                    if (it.type == "tkhd") newTrackHeader else it
                } + Box.container("edts", listOf(correctedEdit)))
            val children = movie.children().map {
                if (it.type == "trak" && it.content.contentEquals(outputAudio.content)) correctedTrack else it
            }
            val movieDuration = children.filter { it.type == "trak" }.maxOf {
                val header = it.required("tkhd")
                header.buffer.duration(trackDurationOffset(header), header.version)
            }
            val correctedMovie = Box.container("moov", children.map {
                if (it.type == "mvhd") it.withDuration(if (it.version == 0) 16 else 24, movieDuration) else it
            }).bytes()

            // Replace metadata without moving media bytes or changing chunk offsets.
            if (offset + movie.content.size + 8 == file.length()) {
                file.seek(offset)
                file.write(correctedMovie)
                file.setLength(file.filePointer)
            } else {
                file.seek(offset + 4)
                file.writeBytes("free")
                file.seek(file.length())
                file.write(correctedMovie)
            }
        }
    }

    private fun audioTrack(movie: Box): Box? {
        val tracks = movie.children().filter {
            it.type == "trak" && it.child("mdia")?.child("hdlr")?.buffer?.getInt(8) == 0x736f756e
        }
        require(tracks.size <= 1) { "Only one source audio track is supported." }
        return tracks.singleOrNull()
    }

    private fun timescale(header: Box): Int = header.buffer.getInt(if (header.version == 0) 12 else 20)
        .also { require(it > 0) }

    private fun trackDurationOffset(header: Box) = if (header.version == 0) 20 else 28

    private fun sampleTable(media: Box) = media.required("minf").required("stbl")

    private fun isAac(media: Box): Boolean =
        sampleTable(media).required("stsd").buffer.getInt(12) == 0x6d703461

    private fun sampleCount(media: Box): Int = sampleTable(media).required("stsz").buffer.getInt(8)

    private fun ByteBuffer.duration(offset: Int, version: Int): Long =
        if (version == 0) getInt(offset).toLong() and 0xffffffffL else getLong(offset)

    private data class MovieLocation(val movie: Box, val offset: Long)

    private fun readMovie(file: RandomAccessFile): MovieLocation {
        while (file.filePointer + 8 <= file.length()) {
            val offset = file.filePointer
            val size32 = file.readInt().toLong() and 0xffffffffL
            val type = ByteArray(4).also(file::readFully).toString(Charsets.US_ASCII)
            val size = when (size32) {
                0L -> file.length() - offset
                1L -> file.readLong()
                else -> size32
            }
            val dataSize = size - (file.filePointer - offset)
            require(dataSize >= 0 && size <= file.length() - offset)
            if (type == "moov") {
                require(size32 > 1 && dataSize <= 16 * 1024 * 1024) { "Unsupported MP4 metadata size." }
                return MovieLocation(Box(type, ByteArray(dataSize.toInt()).also(file::readFully)), offset)
            }
            file.seek(offset + size)
        }
        error("Missing MP4 movie metadata.")
    }

    private data class Box(val type: String, val content: ByteArray) {
        val buffer: ByteBuffer get() = ByteBuffer.wrap(content)
        val version: Int get() = content[0].toInt()

        fun bytes(): ByteArray = ByteBuffer.allocate(content.size + 8)
            .putInt(content.size + 8).put(type.toByteArray(Charsets.US_ASCII)).put(content).array()

        fun children(): List<Box> = buildList {
            val input = buffer
            while (input.hasRemaining()) {
                val length = input.int
                val name = ByteArray(4).also(input::get).toString(Charsets.US_ASCII)
                require(length >= 8 && length - 8 <= input.remaining()) { "Invalid MP4 child box." }
                add(Box(name, ByteArray(length - 8).also(input::get)))
            }
        }

        fun child(name: String): Box? = children().firstOrNull { it.type == name }
        fun required(name: String): Box = requireNotNull(child(name)) { "Missing MP4 box: $name" }

        fun withDuration(offset: Int, duration: Long): Box {
            val data = ByteBuffer.wrap(content.copyOf())
            if (version == 0) {
                require(duration in 0..0xffffffffL)
                data.putInt(offset, duration.toInt())
            } else data.putLong(offset, duration)
            return copy(content = data.array())
        }

        companion object {
            fun container(name: String, children: List<Box>): Box {
                val bytes = ByteBuffer.allocate(children.sumOf { it.content.size + 8 })
                children.forEach { bytes.put(it.bytes()) }
                return Box(name, bytes.array())
            }
        }
    }
}
