package com.soundq.designsystem

import android.graphics.Bitmap
import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createComposeRule
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import kotlin.math.roundToInt

/** Counts painted border pixels, because two correct-looking 1dp borders can still touch and read as 2dp. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk=[34],qualifiers="w1200dp-h1000dp")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class SharedEdgeRuleTest {
    @get:Rule val compose=createComposeRule()
    private var border=Color.Unspecified

    private fun runs(length:Int,pixel:(Int)->Int):List<Int> {
        val found=mutableListOf<Int>()
        var run=0
        for(i in 0..length) {
            if(i<length&&pixel(i)==border.toArgb())run++
            else if(run>0) {found.add(run);run=0}
        }
        return found
    }
    private fun mount(density:Float,content:@Composable ()->Unit):Bitmap {
        compose.setContent {
            CompositionLocalProvider(LocalDensity provides Density(density)) {
                SoundQTheme {border=SoundQ.colors.border;Box(Modifier.requiredWidth(360.dp).testTag("edges")) {content()}}
            }
        }
        compose.waitForIdle()
        return compose.onNodeWithTag("edges").captureToImage().asAndroidBitmap()
    }

    private fun openTrays(density:Float) {
        val states=List(3){RowRevealState(RowRevealOwner())}
        compose.mainClock.autoAdvance=true
        val rule=density.roundToInt().coerceAtLeast(1)
        states.forEach {it.request(true)}
        val image=mount(density) {
            Column {
                // Neutral, liked and current rows share edges; none may add an outline of its own.
                states.forEachIndexed {i,state->
                    SoundQRevealMediaRow("Song $i","Artist",i==2,state,true,i==1,true,{},{},{},{})
                }
            }
        }
        val row=image.height/3
        val cell=row
        for((name,x) in listOf("Like" to image.width-cell*2+cell/6,"Queue" to image.width-cell+cell/6))
            assertEquals("$name column at density $density: one rule per row edge",List(3){rule},runs(image.height){image.getPixel(x,it)})
        for(i in 0..2) {
            val y=i*row+row/6
            val start=image.width-cell*2-rule*2
            assertEquals("Row $i at density $density: one rule before each action",List(2){rule},runs(image.width-start){image.getPixel(start+it,y)})
        }
    }
    @Test fun openTraysShareEdgesAtMdpi()=openTrays(1f)
    @Test fun openTraysShareEdgesAtFractionalPhoneDensity()=openTrays(2.625f)
    @Test fun openTraysShareEdgesAtXxhdpi()=openTrays(3f)

    /** Edges once drawn as a centred stroke smeared across an extra pixel at fractional densities. */
    @Test fun touchingControlsUseOneWholePixelRulePerEdge() {
        val image=mount(2.625f) {
            Column {
                SoundQPlayerUtilities({},{},{},speed=SoundQSpeedCell(1.0,true,false,{}),onPlayAlong={})
                SoundQTabs(listOf("All","Liked","Recent"),0,Modifier,SoundQTabsTreatment.MainPageCells) {}
                Spacer(Modifier.height(8.dp))
                SoundQBottomNavigation("Home") {}
            }
        }
        val utility=(8*2.625f).toInt()
        assertEquals("Player utilities",List(4){3},runs(image.width){image.getPixel(it,utility)})
        val tabs=(60*2.625f).toInt()
        assertEquals("Tabs",List(2){3},runs(image.width){image.getPixel(it,tabs)})
        assertEquals("Bottom navigation",List(3){3},runs(image.width){image.getPixel(it,image.height-4)})
        assertEquals("Utilities top, tabs bottom, navigation top",listOf(3,3,3),runs(image.height){image.getPixel(3,it)})
    }
}
