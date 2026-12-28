package com.soundq.android.data.preferences

import org.junit.Assert.*
import org.junit.Test
import java.nio.file.Files
import java.nio.file.Path

class EndOfQueuePreferencesTest {
    private fun fixture(test:(java.io.File)->Unit) {val dir=Files.createTempDirectory(Path.of(System.getenv("TMPDIR")),"end-queue-").toFile();try {test(dir.resolve("mode.json"))}finally {dir.deleteRecursively()}}
    @Test fun defaultAndLegacyTokensKeepTheirExactMeaningAndBytes()=fixture {file->
        val p=EndOfQueuePreferences(file);p.load();assertEquals(EndOfQueue.ShuffleLibrary,p.state.value.mode);assertFalse(file.exists())
        val legacy = listOf("off" to EndOfQueue.Off, "shuffleLibrary" to EndOfQueue.ShuffleLibrary)
        for ((token, mode) in legacy) {
            val raw = """{"version":1,"endOfQueue":"$token"}"""
            file.writeText(raw)
            val read=EndOfQueuePreferences(file).also {it.load()}
            assertEquals(mode,read.state.value.mode)
            assertTrue(read.setMode(read.capture()!!,mode){true})
            assertEquals(raw,file.readText())
        }
    }
    @Test fun radioIsAnExactExplicitOptInThatSurvivesReconstruction()=fixture {file->
        val owner=EndOfQueuePreferences(file).also {it.load()}
        assertEquals(EndOfQueue.ShuffleLibrary,owner.state.value.mode)
        val radio=EndOfQueue.SimilarTrackRadio
        val captured=owner.capture()!!
        assertFalse(owner.setMode(captured,radio){false})
        assertFalse(file.exists())
        assertTrue(owner.setMode(captured,radio){true})
        assertEquals("""{"version":1,"endOfQueue":"similarTrackRadio"}""",file.readText())
        val restored=EndOfQueuePreferences(file).also {it.load()}
        assertEquals(radio,restored.state.value.mode)
        assertTrue(restored.setMode(restored.capture()!!,EndOfQueue.Off){true})
        assertEquals(EndOfQueue.Off,EndOfQueuePreferences(file).also {it.load()}.state.value.mode)
    }
    @Test fun discoveryRadioIsSeparateFromOwnedRadioAndSurvivesReconstruction()=fixture {file->
        val owner=EndOfQueuePreferences(file).also {it.load()}
        assertTrue(owner.setMode(owner.capture()!!,EndOfQueue.SimilarTrackRadio){true})
        val choice=EndOfQueue.DiscoveryRadio
        assertTrue(owner.setMode(owner.capture()!!,choice){true})
        assertEquals("""{"version":1,"endOfQueue":"discoveryRadio"}""",file.readText())
        val restored=EndOfQueuePreferences(file).also {it.load()}
        assertEquals(choice,restored.state.value.mode)
        assertTrue(restored.setMode(restored.capture()!!,EndOfQueue.SimilarTrackRadio){true})
        assertEquals(EndOfQueue.SimilarTrackRadio,EndOfQueuePreferences(file).also {it.load()}.state.value.mode)
    }
    @Test fun strictRejectedValuesArePreservedAndUnwritable()=fixture {file->
        for(raw in listOf("{}","""{"version":1,"endOfQueue":"radio"}""","""{"version":"1","endOfQueue":"off"}""","""{"version":1,"endOfQueue":false}""","""{"version":2,"endOfQueue":"off"}""","""{"version":1,"endOfQueue":"off","keepQueued":true}""")) {
            file.writeText(raw);val p=EndOfQueuePreferences(file);p.load();assertTrue(p.state.value.error);assertNull(p.capture());assertEquals(raw,file.readText())
        }
    }
    @Test fun staleCaptureRouteExitAndChangedDiskCannotOverwriteAcceptedChoice()=fixture {file->
        val p=EndOfQueuePreferences(file);p.load();val old=p.capture()!!
        assertFalse(p.setMode(old,EndOfQueue.Off){false});assertFalse(file.exists());assertTrue(p.setMode(old,EndOfQueue.Off){true});assertFalse(p.setMode(old,EndOfQueue.ShuffleLibrary){true})
        val current=p.capture()!!;file.writeText("foreign bytes");assertFalse(p.setMode(current,EndOfQueue.ShuffleLibrary){true});assertEquals("foreign bytes",file.readText());assertEquals(EndOfQueue.Off,p.state.value.mode)
    }
    @Test fun symlinkNeverReplacesTargetOrPublishesAChoice()=fixture {file->
        val target=file.resolveSibling("target");target.writeText("secret");Files.createSymbolicLink(file.toPath(),target.toPath());val p=EndOfQueuePreferences(file);p.load();assertNull(p.capture());assertEquals("secret",target.readText())
    }
}
