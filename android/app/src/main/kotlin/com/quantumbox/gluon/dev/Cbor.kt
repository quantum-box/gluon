// The messages of vault-service: numbers, bytes, texts and lists, each in its shortest form. As in apple/Core/Cbor.swift.
package com.quantumbox.gluon.dev

import java.io.ByteArrayOutputStream

class BadMessage : Exception()

object Cbor {
    /** Takes Long, Int, Boolean, String, ByteArray and List. */
    fun write(v: Any): ByteArray = Wiped().use { out ->
        put(v, out)
        out.toByteArray()
    }

    private fun put(v: Any, out: Wiped) {
        when (v) {
            is Boolean -> head(0, if (v) 1 else 0, out)
            is Int -> head(0, v.toLong(), out)
            is Long -> head(0, v, out)
            is ByteArray -> { head(2, v.size.toLong(), out); out.write(v) }
            is String -> { val b = v.toByteArray(); head(3, b.size.toLong(), out); out.write(b); b.fill(0) }
            is List<*> -> { head(4, v.size.toLong(), out); v.forEach { put(it!!, out) } }
            else -> throw BadMessage()
        }
    }
    private fun head(kind: Int, n: Long, out: Wiped) {
        val (code, size) = when {
            n < 0 -> 27 to 8 // as an unsigned number it is above all others
            n < 24 -> n.toInt() to 0
            n < 0x100 -> 24 to 1
            n < 0x10000 -> 25 to 2
            n < 0x1_0000_0000 -> 26 to 4
            else -> 27 to 8
        }
        out.write(kind shl 5 or code)
        for (i in size - 1 downTo 0) out.write((n ushr 8 * i).toInt())
    }

    /** The whole of [b] from [at] on: Long, String, ByteArray or List. */
    fun read(b: ByteArray, at: Int = 0): Any = Reader(b, at).run { value(0).also { if (next != b.size) throw BadMessage() } }

    private class Reader(val b: ByteArray, var next: Int) {
        fun value(depth: Int): Any {
            val first = byte()
            val code = first and 31
            val n = when {
                code < 24 -> code.toLong()
                code <= 27 -> (0 until (1 shl code - 24)).fold(0L) { n, _ -> n shl 8 or byte().toLong() }
                else -> throw BadMessage()
            }
            if (first shr 5 == 0) return n
            if (n < 0 || n > b.size - next || depth > 16) throw BadMessage()
            return when (first shr 5) {
                2 -> take(n.toInt()) { from, to -> b.copyOfRange(from, to) }
                3 -> take(n.toInt()) { from, to -> String(b, from, to - from) }
                4 -> List(n.toInt()) { value(depth + 1) }
                else -> throw BadMessage()
            }
        }
        private fun byte(): Int = if (next < b.size) b[next++].toInt() and 255 else throw BadMessage()
        private fun <T> take(n: Int, make: (Int, Int) -> T): T = make(next, next + n).also { next += n }
    }

    /** Its last buffer does not stay behind with a password in it. What Java copied on the way may. */
    private class Wiped : ByteArrayOutputStream(1024) { override fun close() = buf.fill(0) }
}

/** The parts of one list, in order. */
class Parts(v: Any, size: Int? = null) {
    private val all = (v as? List<*>)?.takeIf { size == null || it.size == size } ?: throw BadMessage()
    private var at = 0
    val isEmpty get() = at == all.size

    fun next(): Any = all.getOrNull(at++) ?: throw BadMessage()
    fun number(): Long = next() as? Long ?: throw BadMessage()
    fun flag(): Boolean = number().let { if (it in 0..1) it == 1L else throw BadMessage() }
    fun text(): String = next() as? String ?: throw BadMessage()
    fun bytes(): ByteArray = next() as? ByteArray ?: throw BadMessage()
    /** Of a list that is only counted. */
    fun count(): Int = (next() as? List<*> ?: throw BadMessage()).size
    fun <T> rest(read: (Parts) -> T): List<T> = buildList { while (!isEmpty) add(read(this@Parts)) }
    fun <T> each(size: Int? = null, read: (Parts) -> T): List<T> = (next() as? List<*> ?: throw BadMessage()).map { read(Parts(it!!, size)) }
}
