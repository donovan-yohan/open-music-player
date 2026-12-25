package com.soundq.android.data.discovery

import com.soundq.android.data.imports.ImportSource
import org.junit.Assert.assertEquals
import org.junit.Test

class DiscoveryShortlistScriptTest {
    private fun shown(query:String,vararg rows:Pair<String,String>)=DiscoveryShortlist(query).from(rows.mapIndexed {index,(title,artist)->
        val row=SourceCandidate("$index",SourceProvider.YouTube,checkNotNull(ImportSource.parse("https://www.youtube.com/watch?v=fixture000$index")),title,artist,60_000,true)
        DiscoveryResultRow.Source(SourceResults(query,listOf(row),null,emptyList()),row)
    }).map {(it as DiscoveryResultRow.Source).row.title}

    @Test fun accentsDoNotHideAResult() {
        assertEquals(listOf("Halo","Déjà Vu"),shown("beyonce","Halo" to "Beyoncé","Déjà Vu" to "Beyoncé","Unrelated" to "Someone"))
        assertEquals(listOf("Déjà Vu"),shown("deja vu","Unrelated" to "Someone","Déjà Vu" to "Beyoncé"))
        assertEquals(listOf("Corazon"),shown("corazón","Unrelated" to "Someone","Corazon" to "Artist"))
    }

    @Test fun romajiSearchesKeepJapaneseTitles() {
        assertEquals(listOf("夏色","ゆず 夏色 ライブ","夏色 カバー"),
            shown("natsuiro yuzu","夏色" to "ゆず","ゆず 夏色 ライブ" to "Uploader","夏色 カバー" to "Uploader","もう一つ" to "Uploader"))
        assertEquals(listOf("紅蓮華","Gurenge","Lisa reaction"),shown("gurenge lisa","Lisa reaction" to "Someone","紅蓮華" to "LiSA","Gurenge" to "LiSA"))
    }

    @Test fun otherScriptsAndJapaneseSearchesGetNoSpecialPlace() {
        assertEquals(listOf("Yoru ni Kakeru"),shown("yoru ni kakeru","Я не хочу" to "Uploader","Yoru ni Kakeru" to "YOASOBI"))
        assertEquals(listOf("夏色"),shown("夏色","春泥棒" to "Uploader","夏色" to "ゆず"))
        // This kanji needs two Chars, and neither half is a letter.
        assertEquals(listOf("Live"),shown("𠮷 live","春" to "Uploader","夏" to "Uploader","冬" to "Uploader","Live" to "Uploader"))
    }
}
