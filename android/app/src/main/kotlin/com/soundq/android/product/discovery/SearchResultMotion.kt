package com.soundq.android.product.discovery

import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.AnimationVector1D
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.snap
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.layout.layout
import androidx.compose.ui.semantics.*
import androidx.compose.ui.unit.dp
import com.soundq.android.data.discovery.*
import com.soundq.designsystem.SoundQ
import com.soundq.designsystem.SoundQMediaRowSkeleton
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlin.math.roundToInt

/** Loading rows for each reader that has not answered. The mixed list takes at most three rows from each source. */
internal data class SearchWaiting(val youTube:Int=0,val soundCloud:Int=0,val other:Int=0)

internal fun searchWaiting(state:DiscoveryState,starting:Boolean=false):SearchWaiting {
    val first=starting||state.phase==DiscoveryPhase.Loading
    if (state.catalogFirst) return SearchWaiting(other = if (first) 6 else 0)
    val songs=state.resultType==DiscoveryResultType.All||state.resultType==DiscoveryResultType.Song
    if(state.draft.source!=null||!songs)return SearchWaiting(other=if(first)6 else 0)
    if(!first&&!(state.phase==DiscoveryPhase.Ready&&state.pendingProviders))return SearchWaiting()
    val answered=state.results?.providers.orEmpty().mapTo(mutableSetOf()) {it.provider.wire}
    fun rows(provider:SourceProvider)=if(provider.wire in answered)0 else 3
    return SearchWaiting(rows(SourceProvider.YouTube),rows(SourceProvider.SoundCloud),
        if(state.resultType==DiscoveryResultType.All)state.catalog.values.count {it==DiscoveryCatalogStatus.Loading} else 0)
}

/**
 * True from each typed letter until its search begins. The page keeps its tabs and loading rows through that
 * pause, or they would blink with every letter. A search that later stops without results is not starting again.
 */
@Composable internal fun rememberSearchStarting(view:DiscoveryView?,state:DiscoveryState):Boolean {
    val begun=remember(view,state.draft) {booleanArrayOf(false)}
    if(state.phase!=DiscoveryPhase.Idle)begun[0]=true
    return !begun[0]&&state.draft.source==null&&state.draft.text.isNotBlank()&&!state.invalidQuery
}

/**
 * Shows part of a row's height, so the rows below it move instead of jumping. It keeps one pixel, because
 * a lazy list treats an empty first row as scrolled past and would open below the new results.
 */
private fun Modifier.grown(fraction:()->Float)=clipToBounds().layout {measurable,constraints->
    val row=measurable.measure(constraints)
    val shown=fraction().coerceIn(0f,1f)
    layout(row.width,(row.height*shown).roundToInt().coerceIn(minOf(1,row.height),row.height)) {row.placeWithLayer(0,0) {alpha=shown}}
}

/**
 * Rows that arrive while their search is on screen grow into place. Rows already there when it opens,
 * as after Back, do not. Progress lives here because a lazy row forgets its own when it scrolls away.
 */
@Stable internal class SearchArrivals(shown:Collection<String>) {
    private val known=shown.toMutableSet()
    private val growing=mutableMapOf<String,Animatable<Float,AnimationVector1D>>()
    val started=Channel<Animatable<Float,AnimationVector1D>>(Channel.UNLIMITED)

    /** Safe to call on every composition. A row counts as an arrival only once. */
    fun admit(results:DiscoveryResults?,visible:List<DiscoveryResultRow>,animate:Boolean) {
        if(results==null) {known.clear();return}
        val arrived=visible.filter {it.key !in known}
        results.items.mapTo(known) {it.key}
        arrived.mapTo(known) {it.key}
        if(!animate||arrived.isEmpty())return
        val growth=Animatable(0f)
        // Later rows start below the screen. At full height they are not composed early.
        arrived.take(SCREEN_ROWS).forEach {growing[it.key]=growth}
        started.trySend(growth)
    }
    fun modifier(key:String):Modifier=growing[key]?.let {growth->Modifier.grown {growth.value}} ?: Modifier

    private companion object {const val SCREEN_ROWS=12}
}

@Composable internal fun rememberSearchArrivals(view:DiscoveryView?,state:DiscoveryState,scroll:LazyListState):SearchArrivals {
    val arrivals=remember(view,state.draft) {SearchArrivals(state.results?.items.orEmpty().map {it.key})}
    val motion=SoundQ.motion
    val hadRows=remember(arrivals) {booleanArrayOf(state.items.isNotEmpty())}
    arrivals.admit(state.results,state.items,!motion.reduced)
    SideEffect {
        // The list follows its top row. Without this it would follow a loading row and hide the results above it.
        if(!hadRows[0]&&state.items.isNotEmpty()&&scroll.firstVisibleItemIndex==0&&scroll.firstVisibleItemScrollOffset==0)scroll.requestScrollToItem(0)
        hadRows[0]=state.items.isNotEmpty()
    }
    LaunchedEffect(arrivals) {for(growth in arrivals.started)launch {growth.animateTo(1f,motion.expand)}}
    return arrivals
}

internal class SearchLoadingGroup(val key:String,val provider:SourceProvider?,val waiting:Int,val rows:Int,val shown:State<Float>)

@Composable internal fun rememberSearchLoading(state:DiscoveryState,starting:Boolean=false):List<SearchLoadingGroup> {
    val waiting=searchWaiting(state,starting)
    return listOf(loadingGroup("youtube",SourceProvider.YouTube,waiting.youTube),
        loadingGroup("soundcloud",SourceProvider.SoundCloud,waiting.soundCloud),loadingGroup("other",null,waiting.other))
}
@Composable private fun loadingGroup(key:String,provider:SourceProvider?,waiting:Int):SearchLoadingGroup {
    val last=remember {intArrayOf(0)}
    if(waiting>0)last[0]=waiting
    // Rows appear at once. Growing in would first show whatever sits below them, such as an error.
    val growth=animateFloatAsState(if(waiting>0)1f else 0f,if(waiting>0)snap() else SoundQ.motion.expand,label="$key loading rows")
    // Even a snap lands one frame late, which shows as a blank page on a slow phone.
    val here by rememberUpdatedState(waiting>0)
    val shown=remember {derivedStateOf {if(here)1f else growth.value}}
    val leaving by remember {derivedStateOf {shown.value>0f}}
    return SearchLoadingGroup(key,provider,waiting,if(waiting>0)waiting else if(leaving)last[0] else 0,shown)
}

internal fun LazyListScope.searchLoadingRows(groups:List<SearchLoadingGroup>,state:DiscoveryState) {
    val waiting=groups.filter {it.waiting>0}
    val sources=waiting.mapNotNull {it.provider?.label}
    val label=if(state.phase!=DiscoveryPhase.Ready||sources.isEmpty())"Loading search results" else "Loading ${sources.joinToString(" and ")} results"
    val supporting=state.resultType==DiscoveryResultType.All||state.resultType==DiscoveryResultType.Song
    groups.forEach {group->items(group.rows,key={"search-loading:${group.key}:$it"}) {index->
        val status=if(group===waiting.firstOrNull()&&index==0)Modifier.semantics {
            contentDescription=label
            liveRegion=LiveRegionMode.Polite
            progressBarRangeInfo=ProgressBarRangeInfo.Indeterminate
        } else Modifier
        Box(Modifier.grown {group.shown.value}) {
            SoundQMediaRowSkeleton(status,showSupporting=supporting,mark=group.provider?.let {provider->
                {DiscoveryProviderMark(provider,Modifier.align(Alignment.BottomEnd).padding(3.dp))}
            })
        }
    }}
}
