package com.soundq.android.product.timeline

import android.app.Application
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import com.soundq.android.data.timeline.*
import com.soundq.designsystem.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk=[34],application=Application::class,qualifiers="w1200dp-h1200dp")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class TempoGridRuleTest {
    @get:Rule val compose=createAndroidComposeRule<ComponentActivity>()

    @Test fun touchingTempoCellsShareOneRulePerEdge() {
        var border=Color.Unspecified
        val state=TempoTransitionControlsState(TempoEditCapture("edit",1,"pair"),emptyList(),
            TempoTransitionPolicy.SharedRampV1,TempoTransitionPolicy.entries.toSet(),"A","B",120.0,124.0,120.0,
            TempoTarget(TempoTargetKind.Original,null),TempoCurve.LinearTime,TempoGainLaw.EqualPower,0,8,null,null,
            TempoTransitionStatus.Ready,null,60.0,200.0,true,false,false,false,null,null)
        compose.setContent {
            CompositionLocalProvider(LocalDensity provides Density(2.625f)) {
                SoundQTheme {border=SoundQ.colors.border;Box(Modifier.requiredWidth(360.dp).testTag("tempo")) {TempoTransitionControls(state,{_,_->})}}
            }
        }
        val image=compose.onNodeWithTag("tempo").captureToImage().asAndroidBitmap()
        val root=compose.onNodeWithTag("tempo").fetchSemanticsNode().boundsInRoot
        fun runs(from:Int,until:Int,pixel:(Int)->Int):List<Int> {
            val found=mutableListOf<Int>();var run=0
            for(i in from..until) {
                if(i<until&&pixel(i)==border.toArgb())run++ else if(run>0){found.add(run);run=0}
            }
            return found
        }
        fun bounds(label:String)=compose.onNode(hasText(label,substring=true) and hasClickAction()).fetchSemanticsNode().boundsInRoot
        val policy=bounds("Volume");val start=bounds("outgoing effective");val range=bounds("Beat 0");val gain=bounds("Gain")
        fun across(y:Float)=runs(0,image.width){image.getPixel(it,(y-root.top).toInt())}
        assertEquals("Policy cells",listOf(3,3),across(policy.top+12))
        assertEquals("Endpoint cells",listOf(3),across(start.top+12))
        assertEquals("Range cells",listOf(3),across(range.top+12))
        assertEquals("Gain cells",listOf(3),across(gain.top+12))
        fun down(top:Float,bottom:Float)=runs((top-root.top).toInt(),(bottom-root.top).toInt()){image.getPixel(12,it)}
        assertEquals("Policy top and bottom",listOf(3,3),down(policy.top,policy.bottom))
        assertEquals("Endpoint top and bottom",listOf(3,3),down(start.top,start.bottom))
        assertEquals("Stacked rows share the middle rule",listOf(3,3,3),down(range.top,gain.bottom))
    }
}
