package io.github.nexafiles.nexa_files

import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedOutputStream
import java.io.File
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors

/** Abre qualquer áudio (ou o som de um vídeo) que o Android toque e grava em 16 kHz mono, como o leitor de fala pede. */
class SpeechBridge : MethodChannel.MethodCallHandler {
    private val io = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var job = 0

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "decode" -> {
                val path = requireNotNull(call.argument<String>("path"))
                val out = File(requireNotNull(call.argument<String>("out")))
                val mine = ++job
                io.execute {
                    val done = runCatching { decode(path, out) { mine != job } }
                    main.post {
                        done.fold({ result.success(null) }, {
                            out.delete()
                            result.error("audio", it.message ?: it.javaClass.simpleName, null)
                        })
                    }
                }
            }
            "cancel" -> {
                job++
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun decode(path: String, out: File, cancelled: () -> Boolean) {
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            extractor.setDataSource(path)
            val track = (0 until extractor.trackCount).firstOrNull {
                extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME)?.startsWith("audio/") == true
            } ?: error("sem som")
            extractor.selectTrack(track)
            val format = extractor.getTrackFormat(track)
            codec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
            codec.configure(format, null, null, 0)
            codec.start()
            BufferedOutputStream(out.outputStream(), 1 shl 16).use { pump(extractor, codec, format, it, cancelled) }
        } finally {
            runCatching { codec?.stop() }
            codec?.release()
            extractor.release()
        }
    }

    private fun pump(
        extractor: MediaExtractor,
        codec: MediaCodec,
        input: MediaFormat,
        out: OutputStream,
        cancelled: () -> Boolean,
    ) {
        val info = MediaCodec.BufferInfo()
        var fed = false
        var sink = Resampler(input, out)
        while (true) {
            if (cancelled()) error("cancelado")
            if (!fed) {
                val i = codec.dequeueInputBuffer(5_000)
                if (i >= 0) {
                    val n = extractor.readSampleData(codec.getInputBuffer(i)!!, 0)
                    if (n < 0) {
                        codec.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                        fed = true
                    } else {
                        codec.queueInputBuffer(i, 0, n, extractor.sampleTime, 0)
                        extractor.advance()
                    }
                }
            }
            val o = codec.dequeueOutputBuffer(info, 5_000)
            if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) sink = Resampler(codec.outputFormat, out)
            if (o < 0) continue
            if (info.size > 0) {
                val data = codec.getOutputBuffer(o)!!
                data.position(info.offset).limit(info.offset + info.size)
                sink.add(data)
            }
            codec.releaseOutputBuffer(o, false)
            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
        }
    }

    /** Junta os canais e leva a 16 kHz: média ao reduzir (evita chiado), interpolação ao aumentar. */
    private class Resampler(format: MediaFormat, private val out: OutputStream) {
        private val channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
        private val step = 16000.0 / format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
        private val floats = format.containsKey(MediaFormat.KEY_PCM_ENCODING) &&
            format.getInteger(MediaFormat.KEY_PCM_ENCODING) == AudioFormat.ENCODING_PCM_FLOAT
        private var at = 0.0
        private var sum = 0f
        private var count = 0
        private var last = 0f

        fun add(data: ByteBuffer) {
            data.order(ByteOrder.nativeOrder())
            val frame = channels * if (floats) 4 else 2
            while (data.remaining() >= frame) {
                var v = 0f
                repeat(channels) { v += if (floats) data.float else data.short / 32768f }
                push(v / channels)
            }
        }

        private fun push(v: Float) {
            sum += v
            count++
            at += step
            if (step > 1) {
                val from = last
                val n = at.toInt()
                for (k in 1..n) write(from + (v - from) * k / n)
                at -= n
                sum = 0f
                count = 0
            } else if (at >= 1) {
                write(sum / count)
                at -= 1
                sum = 0f
                count = 0
            }
            last = v
        }

        private fun write(v: Float) {
            val s = (v.coerceIn(-1f, 1f) * 32767).toInt()
            out.write(s and 0xFF)
            out.write(s shr 8 and 0xFF)
        }
    }

    fun dispose() {
        job++
        io.shutdown()
    }
}
