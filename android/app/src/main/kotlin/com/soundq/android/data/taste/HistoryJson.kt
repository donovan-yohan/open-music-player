package com.soundq.android.data.taste

import java.io.Reader

// Bound each object before allocating its values. Reject duplicate keys rather than
// letting a second header, title or products array overwrite contrary evidence.
internal class HistoryJson(private val input: Reader, private val typed: Boolean = false) {
    object JsonNull
    private var next = input.read()
    private var remaining = 16384
    private var nodes = 0
    private val literal = Regex("""true|false|null|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[Ee][+-]?[0-9]+)?""")

    fun records(consume: (Map<*, *>) -> Unit) {
        array { consume(it as Map<*, *>) }
        end()
    }

    // The library's other arrays (albums, shows, etc.) can also be large.
    // Validate and discard them one element at a time, just like history.
    fun musicRows(consume: (library: Boolean, row: Map<*, *>?) -> Unit): Boolean {
        val library = take('{')
        if (library) {
            val keys = mutableSetOf<String>()
            do {
                val key = string()
                require(keys.size < 128 && keys.add(key))
                expect(':')
                whitespace()
                when {
                    key == "tracks" -> array { consume(true, it as? Map<*, *>) }
                    next == '['.code -> array { }
                    else -> value(0)
                }
            } while (take(','))
            expect('}')
            require("tracks" in keys)
        } else array { consume(false, it as? Map<*, *>) }
        end()
        return library
    }

    private fun array(consume: (Any) -> Unit) {
        expect('[')
        if (!take(']')) {
            do {
                remaining = 16384
                nodes = 0
                consume(value(0))
            } while (take(','))
            expect(']')
        }
    }

    private fun end() {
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
        if (!typed) return Unit
        return when (token) {
            "null" -> JsonNull
            "true" -> true
            "false" -> false
            else -> token.toLongOrNull() ?: Unit
        }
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
        if (typed) {
            var i = 0
            while (i < length) {
                val c = get(i++)
                if (c.isSurrogate()) require(c.isHighSurrogate() && i < length && get(i++).isLowSurrogate())
            }
        }
    }
}
