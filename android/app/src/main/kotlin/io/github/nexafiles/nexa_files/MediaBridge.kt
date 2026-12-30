package io.github.nexafiles.nexa_files

import android.app.Activity
import android.graphics.Rect
import android.media.AudioFormat
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaMuxer
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * Corta vídeo e tira o som dele sem refazer nada (as amostras são só copiadas), e faz o que precisa ser refeito no
 * som: outro formato, começo e fim devagar. Também lê a onda de um áudio.
 */
class MediaBridge(private val activity: Activity, private val channel: MethodChannel) : MethodChannel.MethodCallHandler {
    private val io = Executors.newSingleThreadExecutor()
    private val waves = Executors.newSingleThreadExecutor() // a onda não espera um corte em andamento
    private val main = Handler(Looper.getMainLooper())
    @Volatile private var job = 0
    @Volatile private var waveJob = 0

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path").orEmpty()
        when (call.method) {
            "info" -> waves.execute { answer(result) { info(path) } }
            "wave" -> {
                val mine = ++waveJob
                val bars = call.argument<Int>("bars") ?: 120
                waves.execute { answer(result) { wave(path, bars) { mine != waveJob } } }
            }
            "splitPoints" -> {
                val every = call.argument<Number>("every")!!.toLong()
                waves.execute { answer(result) { splitPoints(path, every) } }
            }
            "cut" -> {
                val mine = ++job
                val outs = call.argument<List<String>>("outs")!!
                val starts = call.argument<List<Number>>("starts")!!.map { it.toLong() }
                io.execute { answer(result, outs) { cut(path, outs, starts, { mine != job }, ::progress) } }
            }
            "audio" -> {
                val mine = ++job
                val out = call.argument<String>("out")!!
                val from = call.argument<Number>("from")!!.toLong()
                val to = call.argument<Number>("to")!!.toLong()
                val fadeIn = call.argument<Number>("fadeIn")!!.toLong()
                val fadeOut = call.argument<Number>("fadeOut")!!.toLong()
                io.execute { answer(result, listOf(out)) { audio(path, out, from, to, fadeIn, fadeOut) { mine != job } } }
            }
            // Onde puxar a partir da beirada é da ferramenta, e não o "voltar" do Android.
            "ownEdges" -> {
                val r = call.argument<List<Int>>("rect")
                if (Build.VERSION.SDK_INT >= 29) {
                    activity.window.decorView.systemGestureExclusionRects =
                        if (r == null) emptyList() else listOf(Rect(r[0], r[1], r[2], r[3]))
                }
                result.success(null)
            }
            "cancel" -> {
                job++
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /** Responde na thread principal; se falhar, não deixa arquivo pela metade em [outs]. */
    private fun answer(result: MethodChannel.Result, outs: List<String> = emptyList(), work: () -> Any?) {
        val done = runCatching(work)
        if (done.isFailure) outs.forEach { File(it).delete() }
        main.post {
            done.fold({ result.success(if (it == Unit) null else it) }, {
                val code = if (it is Cancelled) "cancelled" else if (it is NoSound) "no_sound" else "media"
                result.error(code, it.message ?: it.javaClass.simpleName, null)
            })
        }
    }

    private class Cancelled : Exception("cancelado")
    private class NoSound : Exception("sem som")

    private var told = 0L
    private fun progress(v: Double) {
        val now = System.nanoTime()
        if (now - told < 100_000_000) return
        told = now
        main.post { channel.invokeMethod("progress", v.coerceIn(0.0, 1.0)) }
    }

    private fun MediaFormat.mime() = getString(MediaFormat.KEY_MIME).orEmpty()
    private fun MediaFormat.long(key: String) = if (containsKey(key)) runCatching { getLong(key) }.getOrNull() else null
    private fun MediaFormat.int(key: String) = if (containsKey(key)) runCatching { getInteger(key) }.getOrNull() else null
    private fun MediaExtractor.track(kind: String) =
        (0 until trackCount).firstOrNull { getTrackFormat(it).mime().startsWith(kind) }

    private inline fun <T> open(path: String, work: (MediaExtractor) -> T): T {
        val x = MediaExtractor()
        try {
            x.setDataSource(path)
            return work(x)
        } finally {
            x.release()
        }
    }

    private fun info(path: String): Map<String, Any?> = open(path) { x ->
        val video = x.track("video/")?.let(x::getTrackFormat)
        val audio = x.track("audio/")?.let(x::getTrackFormat)
        val meta = MediaMetadataRetriever()
        try {
            meta.setDataSource(path)
            fun number(key: Int) = meta.extractMetadata(key)?.toDoubleOrNull()
            val us = max(video?.long(MediaFormat.KEY_DURATION) ?: 0, audio?.long(MediaFormat.KEY_DURATION) ?: 0)
            val frames = if (Build.VERSION.SDK_INT >= 28) number(MediaMetadataRetriever.METADATA_KEY_VIDEO_FRAME_COUNT) else null
            val length = video?.long(MediaFormat.KEY_DURATION) ?: us
            mapOf(
                "us" to if (us > 0) us else ((number(MediaMetadataRetriever.METADATA_KEY_DURATION) ?: 0.0) * 1000).toLong(),
                "width" to video?.int(MediaFormat.KEY_WIDTH),
                "height" to video?.int(MediaFormat.KEY_HEIGHT),
                "turn" to (number(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toInt() ?: 0),
                "fps" to if (frames != null && length > 0) frames * 1e6 / length else video?.int(MediaFormat.KEY_FRAME_RATE)?.toDouble(),
                "audio" to audio?.mime(),
                "audioRate" to audio?.int(MediaFormat.KEY_BIT_RATE),
                "title" to meta.extractMetadata(MediaMetadataRetriever.METADATA_KEY_TITLE),
                "artist" to meta.extractMetadata(MediaMetadataRetriever.METADATA_KEY_ARTIST),
            )
        } finally {
            meta.release()
        }
    }

    /**
     * Onde cada parte começa, com no máximo [every] µs cada uma. O corte cai sempre em um quadro inteiro (os outros
     * dependem dele), por isso não precisa refazer o vídeo nem repete imagem. Vazio: não há quadro inteiro onde cortar.
     */
    private fun splitPoints(path: String, every: Long): List<Long> = open(path) { x ->
        val track = x.track("video/") ?: error("sem imagem")
        x.selectTrack(track)
        val end = x.getTrackFormat(track).long(MediaFormat.KEY_DURATION) ?: 0
        x.seekTo(0, MediaExtractor.SEEK_TO_CLOSEST_SYNC)
        val points = mutableListOf(0L)
        // Sobra menor que meio segundo não vira parte: é arredondamento da duração.
        while (points.last() + every + 500_000 < end) {
            x.seekTo(points.last() + every, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            val at = x.sampleTime
            if (at <= points.last()) return@open emptyList()
            points += at
        }
        points
    }

    private fun cut(path: String, outs: List<String>, starts: List<Long>, cancelled: () -> Boolean, tell: (Double) -> Unit) {
        val turn = MediaMetadataRetriever().run {
            try {
                setDataSource(path)
                extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
            } finally {
                release()
            }
        }
        val length = starts.last().let { last -> open(path) { x -> x.getTrackFormat(x.track("video/")!!).long(MediaFormat.KEY_DURATION) ?: last } }
        for ((i, out) in outs.withIndex()) {
            part(path, out, starts[i], starts.getOrNull(i + 1) ?: Long.MAX_VALUE, turn, cancelled) { tell(it.toDouble() / max(1, length)) }
        }
    }

    private fun part(path: String, out: String, from: Long, to: Long, turn: Int, cancelled: () -> Boolean, at: (Long) -> Unit) = open(path) { x ->
        val muxer = MediaMuxer(out, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        try {
            muxer.setOrientationHint(turn)
            val tracks = HashMap<Int, Int>()
            val video = x.track("video/")!!
            var size = 1 shl 20
            for (t in listOfNotNull(video, x.track("audio/"))) {
                val f = x.getTrackFormat(t)
                f.int(MediaFormat.KEY_MAX_INPUT_SIZE)?.let { size = max(size, it) }
                tracks[t] = muxer.addTrack(f)
                x.selectTrack(t)
            }
            muxer.start()
            x.seekTo(from, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            var buffer = ByteBuffer.allocate(size)
            val info = MediaCodec.BufferInfo()
            var wrote = false
            var videoOver = false
            var audioOver = !tracks.keys.any { it != video }
            while (!videoOver || !audioOver) {
                if (cancelled()) throw Cancelled()
                val track = x.sampleTrackIndex
                if (track < 0) break
                val time = x.sampleTime
                val key = x.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC != 0
                val picture = track == video
                // A imagem acaba no quadro inteiro da próxima parte: os quadros intermediários dele vêm fora de ordem.
                if (picture && key && time >= to) videoOver = true
                if (!picture && time >= to) audioOver = true
                if (time < from || (if (picture) videoOver else audioOver)) {
                    if (!x.advance()) break
                    continue
                }
                if (Build.VERSION.SDK_INT >= 28 && x.sampleSize > buffer.capacity()) buffer = ByteBuffer.allocate(x.sampleSize.toInt())
                info.set(0, x.readSampleData(buffer, 0), time - from, if (key) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0)
                muxer.writeSampleData(tracks[track]!!, buffer, info)
                wrote = true
                at(time)
                if (!x.advance()) break
            }
            check(wrote) { "parte vazia" }
            muxer.stop()
        } finally {
            runCatching { muxer.release() }
        }
    }

    private fun audio(path: String, out: String, from: Long, to: Long, fadeIn: Long, fadeOut: Long, cancelled: () -> Boolean) = open(path) { x ->
        val track = x.track("audio/") ?: throw NoSound()
        x.selectTrack(track)
        val format = x.getTrackFormat(track)
        val end = min(to, format.long(MediaFormat.KEY_DURATION) ?: to)
        val muxer = MediaMuxer(out, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        try {
            // AAC já é o que vai no M4A: copiar não perde nada.
            if (format.mime() == MediaFormat.MIMETYPE_AUDIO_AAC && fadeIn == 0L && fadeOut == 0L) copy(x, format, muxer, from, end, cancelled)
            else remake(x, format, muxer, from, end, fadeIn, fadeOut, cancelled)
            muxer.stop()
        } finally {
            runCatching { muxer.release() }
        }
    }

    private fun copy(x: MediaExtractor, format: MediaFormat, muxer: MediaMuxer, from: Long, to: Long, cancelled: () -> Boolean) {
        val track = muxer.addTrack(format)
        muxer.start()
        x.seekTo(from, MediaExtractor.SEEK_TO_CLOSEST_SYNC)
        val buffer = ByteBuffer.allocate(max(1 shl 18, format.int(MediaFormat.KEY_MAX_INPUT_SIZE) ?: 0))
        val info = MediaCodec.BufferInfo()
        var first = -1L
        while (true) {
            if (cancelled()) throw Cancelled()
            val n = x.readSampleData(buffer, 0)
            val time = x.sampleTime
            if (n < 0 || time >= to) break
            if (first < 0) first = time
            info.set(0, n, time - first, MediaCodec.BUFFER_FLAG_KEY_FRAME)
            muxer.writeSampleData(track, buffer, info)
            progress((time - from).toDouble() / max(1, to - from))
            if (!x.advance()) break
        }
        check(first >= 0) { "trecho vazio" }
    }

    /** Abre o som, abaixa as pontas e grava em AAC. */
    private fun remake(
        x: MediaExtractor, format: MediaFormat, muxer: MediaMuxer,
        from: Long, to: Long, fadeIn: Long, fadeOut: Long, cancelled: () -> Boolean,
    ) {
        var encoder: MediaCodec? = null
        var track = -1
        var rate = 0
        var channels = 0
        var frames = 0L // já entregues ao codificador
        val info = MediaCodec.BufferInfo()

        fun drain(wait: Boolean) {
            val e = encoder ?: return
            while (true) {
                if (cancelled()) throw Cancelled()
                val o = e.dequeueOutputBuffer(info, if (wait) 10_000 else 0)
                if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    track = muxer.addTrack(e.outputFormat)
                    muxer.start()
                } else if (o >= 0) {
                    if (info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                        muxer.writeSampleData(track, e.getOutputBuffer(o)!!, info)
                    }
                    e.releaseOutputBuffer(o, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
                } else if (!wait) return
            }
        }

        fun feed(pcm: ShortArray, count: Int, last: Boolean) {
            val e = encoder ?: return
            var sent = 0
            do {
                if (cancelled()) throw Cancelled()
                val i = e.dequeueInputBuffer(10_000)
                if (i < 0) {
                    drain(false)
                    continue
                }
                val b = e.getInputBuffer(i)!!.order(ByteOrder.nativeOrder())
                val n = min(count - sent, b.remaining() / 2 / channels * channels)
                b.asShortBuffer().put(pcm, sent, n)
                sent += n
                val end = last && sent >= count
                e.queueInputBuffer(i, 0, n * 2, frames * 1_000_000 / rate, if (end) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0)
                frames += n / channels
                drain(false)
            } while (sent < count)
        }

        try {
            val total = to - from
            decode(x, format, from, to, cancelled) { pcm, count, sampleRate, ch, time ->
                if (encoder == null) {
                    rate = sampleRate
                    channels = min(ch, 2)
                    val f = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, rate, channels)
                    f.setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                    f.setInteger(MediaFormat.KEY_BIT_RATE, if (channels == 1) 96_000 else 192_000)
                    encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC).apply {
                        configure(f, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                        start()
                    }
                }
                val out = ShortArray(count / ch * channels)
                for (k in 0 until count / ch) {
                    val at = time - from + k * 1_000_000L / sampleRate
                    var gain = 1.0
                    if (fadeIn > 0) gain = min(gain, at.toDouble() / fadeIn)
                    if (fadeOut > 0) gain = min(gain, (total - at).toDouble() / fadeOut)
                    gain = gain.coerceIn(0.0, 1.0)
                    for (c in 0 until channels) out[k * channels + c] = (mix(pcm, k * ch, ch, c, channels) * gain).toInt().toShort()
                }
                feed(out, out.size, false)
                progress((time - from).toDouble() / max(1, total))
            }
            checkNotNull(encoder) { "trecho vazio" }
            feed(ShortArray(0), 0, true)
            drain(true)
        } finally {
            runCatching { encoder?.stop() }
            encoder?.release()
        }
    }

    /** Som de cinema (6 canais: esq., dir., centro, grave, trás) em dois: o centro, onde fica a fala, vai nos dois lados. */
    private fun mix(pcm: ShortArray, at: Int, ch: Int, c: Int, channels: Int): Double {
        if (ch < 6 || channels != 2) return pcm[at + c].toDouble()
        return (pcm[at + c] + .7 * pcm[at + 2] + .7 * pcm[at + 4 + c]) / 2.4
    }

    /** Entrega o som de [from] a [to] em 16 bits: (amostras, quantas, Hz, canais, instante em µs). */
    private fun decode(
        x: MediaExtractor, format: MediaFormat, from: Long, to: Long,
        cancelled: () -> Boolean, sink: (ShortArray, Int, Int, Int, Long) -> Unit,
    ) {
        val codec = MediaCodec.createDecoderByType(format.mime())
        try {
            codec.configure(format, null, null, 0)
            codec.start()
            x.seekTo(from, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            pump(x, codec, format, cancelled) { data, count, rate, ch, time ->
                // Só o que está dentro do trecho, contado em amostras.
                val skip = if (time < from) ((from - time) * rate / 1_000_000).toInt() * ch else 0
                val keep = if (to == Long.MAX_VALUE) count else min(count.toLong(), max(0, (to - time) * rate / 1_000_000) * ch).toInt()
                if (skip < keep) {
                    val piece = if (skip == 0) data else data.copyOfRange(skip, keep)
                    sink(piece, keep - skip, rate, ch, max(time, from))
                }
                time < to
            }
        } finally {
            runCatching { codec.stop() }
            codec.release()
        }
    }

    /** Roda o decodificador até o fim ou até [sink] devolver false. */
    private fun pump(
        x: MediaExtractor, codec: MediaCodec, input: MediaFormat, cancelled: () -> Boolean,
        sink: (ShortArray, Int, Int, Int, Long) -> Boolean,
    ) {
        val info = MediaCodec.BufferInfo()
        var fed = false
        var format = runCatching { codec.outputFormat }.getOrDefault(input)
        var pcm = ShortArray(0)
        while (true) {
            if (cancelled()) throw Cancelled()
            if (!fed) {
                val i = codec.dequeueInputBuffer(5_000)
                if (i >= 0) {
                    val n = x.readSampleData(codec.getInputBuffer(i)!!, 0)
                    if (n < 0) {
                        codec.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                        fed = true
                    } else {
                        codec.queueInputBuffer(i, 0, n, x.sampleTime, 0)
                        x.advance()
                    }
                }
            }
            val o = codec.dequeueOutputBuffer(info, 5_000)
            if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) format = codec.outputFormat
            if (o < 0) continue
            var more = true
            if (info.size > 0) {
                val data = codec.getOutputBuffer(o)!!.order(ByteOrder.nativeOrder())
                data.position(info.offset).limit(info.offset + info.size)
                val floats = format.int(MediaFormat.KEY_PCM_ENCODING) == AudioFormat.ENCODING_PCM_FLOAT
                val count = info.size / if (floats) 4 else 2
                if (pcm.size < count) pcm = ShortArray(count)
                if (floats) for (k in 0 until count) pcm[k] = (data.float.coerceIn(-1f, 1f) * 32767).toInt().toShort()
                else data.asShortBuffer().get(pcm, 0, count)
                val ch = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                more = sink(pcm, count, format.getInteger(MediaFormat.KEY_SAMPLE_RATE), ch, info.presentationTimeUs)
            }
            codec.releaseOutputBuffer(o, false)
            if (!more || info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
        }
    }

    /**
     * Altura de cada barra (0 a 1). Curto: o som inteiro. Longo: um pedacinho de cada barra, pulando o resto, para uma
     * hora de áudio não demorar mais que uma música.
     */
    private fun wave(path: String, bars: Int, cancelled: () -> Boolean): List<Double> = open(path) { x ->
        val track = x.track("audio/") ?: throw NoSound()
        x.selectTrack(track)
        val format = x.getTrackFormat(track)
        val total = format.long(MediaFormat.KEY_DURATION) ?: error("sem duração")
        val high = DoubleArray(bars)
        fun add(pcm: ShortArray, count: Int, rate: Int, ch: Int, time: Long) {
            var k = 0
            while (k < count) {
                val bar = ((time + k / ch * 1_000_000L / rate) * bars / max(1, total)).toInt()
                if (bar in 0 until bars) high[bar] = max(high[bar], abs(pcm[k].toInt()) / 32768.0)
                k += ch * 4
            }
        }
        if (total < 20_000_000) {
            decode(x, format, 0, Long.MAX_VALUE, cancelled) { p, n, r, c, t -> add(p, n, r, c, t) }
        } else {
            val codec = MediaCodec.createDecoderByType(format.mime())
            try {
                codec.configure(format, null, null, 0)
                codec.start()
                for (bar in 0 until bars) {
                    val at = total * bar / bars
                    x.seekTo(at, MediaExtractor.SEEK_TO_CLOSEST_SYNC)
                    if (bar > 0) codec.flush()
                    val stop = x.sampleTime + min(120_000, total / bars)
                    pump(x, codec, format, cancelled) { p, n, r, c, t ->
                        var k = 0
                        var v = 0
                        while (k < n) {
                            v = max(v, abs(p[k].toInt()))
                            k += c * 4
                        }
                        high[bar] = max(high[bar], v / 32768.0)
                        t < stop
                    }
                }
            } finally {
                runCatching { codec.stop() }
                codec.release()
            }
        }
        val top = high.max()
        high.map { if (top > 0) it / top else 0.0 }
    }

    fun dispose() {
        job++
        waveJob++
        io.shutdown()
        waves.shutdown()
    }
}
