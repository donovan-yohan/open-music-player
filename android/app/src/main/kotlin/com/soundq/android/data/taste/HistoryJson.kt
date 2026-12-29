package com.soundq.android.data.taste

import java.io.Reader

// Bound each object before allocating its values. Reject duplicate keys rather than
// letting a second header, title or products array overwrite contrary evidence.
internal class HistoryJson(private val input: Reader) {
    private var next = input.read()
    private var remaining = 16384
    private var nodes = 0
    private val literal = Regex("""true|false|null|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[Ee][+-]?[0-9]+)?""")

    fun records(consume: (Map<*, *>) -> Unit) {
        expect('[')
        if (!take(']')) {
            do {
                remaining = 16384
                nodes = 0
                val record = value(0)
                require(record is Map<*, *>)
                consume(record)
            } while (take(','))
            expect(']')
        }
        whitespace()
        require(next == -1)
    }

    private fun advance(): Char {
        require(next >= 0 && remaining-- > 0)
        val c = next.toChar()
        next = input.read()
        return c
    }

    private fun whitespace() {
        while (next >= 0 && next.toChar() in " \t\r\n") advance()
    }

    private fun take(c: Char): Boolean {
        whitespace()
        if (next != c.code) return false
        advance()
        return true
    }

    private fun expect(c: Char) = require(take(c))

    private fun value(depth: Int): Any {
        require(depth <= 16 && ++nodes <= 512)
        if (take('{')) {
            val fields = mutableMapOf<String, Any>()
            if (!take('}')) {
                do {
                    val key = string()
                    require(key !in fields)
                    expect(':')
                    fields[key] = value(depth + 1)
                } while (take(','))
                expect('}')
            }
            return fields
        }
        if (take('[')) {
            val items = mutableListOf<Any>()
            if (!take(']')) {
                do { items.add(value(depth + 1)) } while (take(','))
                expect(']')
            }
            return items
        }
        if (next == '"'.code) return string()
        val token = buildString {
            while (next >= 0 && next.toChar() !in " \t\r\n,]}") {
                require(length < 128)
                append(advance())
            }
        }
        require(literal.matches(token))
        return Unit // Non-string primitives never supply music evidence.
    }

    private fun string(): String = buildString {
        expect('"')
        while (next != '"'.code) {
            require(length < 4096 && next >= 32)
            val c = advance()
            if (c != '\\') append(c) else when (val escaped = advance()) {
                '"', '\\', '/' -> append(escaped)
                'b' -> append('\b')
                'f' -> append('\u000c')
                'n' -> append('\n')
                'r' -> append('\r')
                't' -> append('\t')
                'u' -> {
                    var code = 0
                    repeat(4) {
                        val hex = advance()
                        require(hex.code < 128)
                        code = code * 16 + hex.digitToInt(16)
                    }
                    append(code.toChar())
                }
                else -> throw IllegalArgumentException()
            }
        }
        advance()
    }
}
