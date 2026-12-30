package com.masicai.flutteronnxruntime

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import java.nio.FloatBuffer
import java.nio.LongBuffer
import kotlin.math.exp

/**
 * Nexa: escreve o que o Whisper ouviu em um trecho de 30 s, com o tempo de cada frase. Sempre a palavra mais provável,
 * com as regras de tempo do modelo original (os tempos vêm em pares e nunca voltam).
 */
class WhisperDecoder(
    private val env: OrtEnvironment,
    private val session: OrtSession,
    private val heard: OnnxTensor,
) {
    private val pastNames = session.inputNames.filter { it.startsWith("past_key_values") }
    private val shape = (session.inputInfo[pastNames.first()]!!.info as ai.onnxruntime.TensorInfo).shape

    /** [idioma, códigos…]. [language] 0: descobre pelo próprio trecho. */
    fun read(language: Int): List<Int> {
        val lang = if (language != 0) language else Pass().use { best(it.run(intArrayOf(START)), LANG_FIRST, LANG_LAST) }
        val out = ArrayList<Int>()
        Pass().use { pass ->
            var row = pass.run(intArrayOf(START, lang, TRANSCRIBE))
            while (out.size < MAX) {
                val next = pick(row, out)
                if (next == END) break
                out += next
                if (looping(out)) break
                row = pass.run(intArrayOf(next))
            }
        }
        return listOf(lang) + out
    }

    private fun best(row: FloatArray, from: Int, to: Int): Int {
        var b = from
        for (i in from + 1..minOf(to, row.size - 1)) if (row[i] > row[b]) b = i
        return b
    }

    private fun pick(row: FloatArray, out: List<Int>): Int {
        if (out.isEmpty()) return best(row, TIME, TIME + 50) // começa no 1º segundo
        val lastTime = out.last() >= TIME
        val pair = lastTime && (out.size < 2 || out[out.size - 2] >= TIME)
        val text = best(row, 0, END)
        if (pair) return text
        val seen = out.lastOrNull { it >= TIME } ?: TIME
        // Fechando a frase, o tempo tem de andar; abrindo a próxima, pode ser o mesmo.
        val time = best(row, if (lastTime) seen else seen + 1, row.size - 1)
        if (lastTime) return if (row[END] > row[time]) END else time
        // Se os tempos, somados, forem mais prováveis que qualquer palavra, é hora de fechar a frase.
        var sum = 0.0
        for (i in seen + 1 until row.size) sum += exp((row[i] - row[text]).toDouble())
        return if (sum > 1) time else text
    }

    /** O modelo travou repetindo o mesmo pedaço: tira as repetições e para. */
    private fun looping(out: MutableList<Int>): Boolean {
        for (n in 1..12) {
            val size = n * 4
            if (out.size < size) return false
            val tail = out.subList(out.size - size, out.size)
            if ((n until size).all { tail[it] == tail[it - n] } && tail.any { it < END }) {
                out.subList(out.size - n * 3, out.size).clear()
                return true
            }
        }
        return false
    }

    /** Uma leitura com a memória do que já foi escrito, para cada palavra custar pouco. */
    private inner class Pass : AutoCloseable {
        private val empty = pastNames.associateWith {
            OnnxTensor.createTensor(env, FloatBuffer.allocate(0), longArrayOf(1, shape[1], 0, shape[3]))
        }
        private var first: OrtSession.Result? = null // guarda o que veio do som, que não muda
        private var last: OrtSession.Result? = null

        fun run(ids: IntArray): FloatArray {
            val feed = HashMap<String, OnnxTensor>()
            for (name in pastNames) {
                val from = if ("decoder" in name) last else first
                val present = name.replace("past_key_values", "present")
                feed[name] = from?.let { it[present].get() as OnnxTensor } ?: empty[name]!!
            }
            val text = OnnxTensor.createTensor(
                env, LongBuffer.wrap(LongArray(ids.size) { ids[it].toLong() }), longArrayOf(1, ids.size.toLong()),
            )
            val cached = OnnxTensor.createTensor(env, booleanArrayOf(first != null))
            val result = try {
                feed["input_ids"] = text
                feed["encoder_hidden_states"] = heard
                feed["use_cache_branch"] = cached
                session.run(feed)
            } finally {
                text.close()
                cached.close()
            }
            if (last !== first) last?.close()
            last = result
            if (first == null) first = result
            val logits = result["logits"].get() as OnnxTensor
            val width = logits.info.shape[2].toInt()
            return FloatArray(width).also { logits.floatBuffer.apply { position((ids.size - 1) * width) }.get(it) }
        }

        override fun close() {
            if (last !== first) last?.close()
            first?.close()
            empty.values.forEach { it.close() }
        }
    }

    private companion object {
        const val END = 50257
        const val START = 50258
        const val LANG_FIRST = 50259
        const val LANG_LAST = 50357
        const val TRANSCRIBE = 50359
        const val TIME = 50364
        const val MAX = 220
    }
}
