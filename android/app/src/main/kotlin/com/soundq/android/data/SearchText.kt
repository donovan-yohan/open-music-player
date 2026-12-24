package com.soundq.android.data

import java.text.Normalizer
import java.util.Locale

private val accents=Regex("[\\u0300-\\u036f]")
private val letters=mapOf("ø" to "o","ł" to "l","đ" to "d","ð" to "d","ı" to "i","ß" to "ss","æ" to "ae","œ" to "oe","þ" to "th")

/** Text for on-device search, without case or accents. Mirrors the server's textfold.Fold; never shown. */
internal fun foldSearchText(value:String):String {
    val bare=accents.replace(Normalizer.normalize(value.lowercase(Locale.ROOT),Normalizer.Form.NFKD),"")
    return letters.entries.fold(Normalizer.normalize(bare,Normalizer.Form.NFC)) {text,(from,to)->text.replace(from,to)}
}
