package com.soundq.designsystem

import androidx.compose.animation.core.*
import androidx.compose.foundation.*
import androidx.compose.foundation.interaction.collectIsFocusedAsState
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.ui.input.pointer.*
import kotlinx.coroutines.launch
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.autofill.ContentType
import androidx.compose.ui.input.key.*
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.input.*
import kotlin.math.roundToInt

/** Selection/composition are native values, never reset by incoming feature state. */
@Composable fun SoundQEntryField(value:TextFieldValue,onValueChange:(TextFieldValue)->Unit,label:String,modifier:Modifier=Modifier,enabled:Boolean=true,
    secure:Boolean=false,revealed:Boolean=false,onReveal:(()->Unit)?=null,error:String?=null,keyboardOptions:KeyboardOptions=KeyboardOptions.Default,keyboardActions:KeyboardActions=KeyboardActions.Default,contentType:ContentType?=null) {
    Column(modifier.fillMaxWidth(),verticalArrangement=Arrangement.spacedBy(SoundQ.spacing.small)) {
        Text(label,style=SoundQ.typography.caption)
        OutlinedTextField(value,onValueChange,Modifier.fillMaxWidth().semantics {contentDescription=label;contentType?.let {this.contentType=it}},enabled=enabled,singleLine=true,
            textStyle=SoundQ.typography.body,shape=RectangleShape,isError=error!=null,
            visualTransformation=if(secure&&!revealed)PasswordVisualTransformation() else VisualTransformation.None,
            keyboardOptions=keyboardOptions,keyboardActions=keyboardActions,
            trailingIcon=if(secure&&onReveal!=null) {{SoundQIconButton(if(revealed)SoundQIcon.EyeOff else SoundQIcon.Eye,if(revealed)"Hide $label" else "Show $label",onReveal,enabled=enabled)}} else null,
            supportingText=if(error!=null) {{Text(error)}} else null,
            colors=OutlinedTextFieldDefaults.colors(focusedBorderColor=SoundQ.colors.focus,unfocusedBorderColor=SoundQ.colors.inputBorder,cursorColor=SoundQ.colors.focus,errorBorderColor=SoundQ.colors.error))
    }
}
enum class FeedbackKind {Loading,Empty,Error,Notice}
@Composable fun SoundQFeedback(title:String,kind:FeedbackKind,detail:String?=null,action:String?=null,onAction:(()->Unit)?=null) {
    Column(Modifier.fillMaxWidth().padding(vertical=SoundQ.spacing.large),verticalArrangement=Arrangement.spacedBy(SoundQ.spacing.medium)) {
        Text(title,style=SoundQ.typography.title,color=if(kind==FeedbackKind.Error)SoundQ.colors.error else SoundQ.colors.text,
            modifier=Modifier.semantics {liveRegion=LiveRegionMode.Polite})
        detail?.let {Text(it,color=SoundQ.colors.muted)}
        if(action!=null&&onAction!=null)SoundQButton(action,onAction,variant=SoundQButtonVariant.Secondary)
    }
}
/** App resources and feature state remain caller-owned. */
@Composable fun SoundQMainPageHeader(title:String,brand:@Composable ()->Unit,modifier:Modifier=Modifier,
    navigation:(@Composable ()->Unit)?=null,actions:@Composable RowScope.()->Unit={}) {
    Column(modifier.fillMaxWidth()) {
        Row(Modifier.fillMaxWidth().heightIn(min=56.dp),verticalAlignment=Alignment.CenterVertically) {
            navigation?.invoke()
            Row(Modifier.weight(1f).padding(horizontal=SoundQ.spacing.gutter),verticalAlignment=Alignment.CenterVertically,
                horizontalArrangement=Arrangement.spacedBy(SoundQ.spacing.medium)) {
                Box(Modifier.size(24.dp)){brand()}
                Text(title,Modifier.weight(1f).semantics {heading()},style=SoundQ.typography.title,color=SoundQ.colors.text)
            }
            actions()
        }
        SoundQDivider()
    }
}

/** One editor lane; no draft synchronization, focus changes or network policy. */
@Composable fun SoundQSearchStrip(value:TextFieldValue,onValueChange:(TextFieldValue)->Unit,placeholder:String,
    queryLabel:String,searchLabel:String,clearLabel:String,onSubmit:(()->Unit)?,onClear:()->Unit,
    modifier:Modifier=Modifier,editorModifier:Modifier=Modifier,enabled:Boolean=true,submitEnabled:Boolean=enabled,
    clearEnabled:Boolean=enabled&&value.text.isNotEmpty(),compact:Boolean=false,
    /** Off where an empty field should offer nothing to clear. */
    clearWhenEmpty:Boolean=true,trailing:(@Composable RowScope.()->Unit)?=null) {
    val colors=SoundQ.colors
    val minimumHeight = if (compact) 48.dp else 64.dp
    Column(modifier.fillMaxWidth()) {
        Row(Modifier.fillMaxWidth().heightIn(min=minimumHeight),verticalAlignment=Alignment.CenterVertically) {
            if(onSubmit!=null)SoundQIconButton(SoundQIcon.Search,searchLabel,onSubmit,Modifier.heightIn(min=minimumHeight),enabled=submitEnabled,outlined=false)
            else Box(Modifier.size(48.dp),contentAlignment=Alignment.Center) {SoundQIcon(SoundQIcon.Search,null,tint=colors.muted)}
            BasicTextField(value,onValueChange,
                editorModifier.weight(1f).heightIn(min=minimumHeight).semantics {contentDescription=queryLabel},
                enabled=enabled,singleLine=true,textStyle=SoundQ.typography.body.copy(color=colors.text),
                cursorBrush=androidx.compose.ui.graphics.SolidColor(colors.focus),
                keyboardOptions=KeyboardOptions(imeAction=if(onSubmit==null)ImeAction.Done else ImeAction.Search),
                keyboardActions=KeyboardActions(onSearch={if(submitEnabled)onSubmit?.invoke()}),
                decorationBox={editor->Box(Modifier.fillMaxWidth().heightIn(min=minimumHeight)
                    .padding(horizontal=SoundQ.spacing.gutter,vertical=SoundQ.spacing.small),contentAlignment=Alignment.CenterStart) {
                    if(value.text.isEmpty())Text(placeholder,Modifier.clearAndSetSemantics {testTag="search-placeholder:$queryLabel"},style=SoundQ.typography.body,color=colors.muted)
                    editor()
                }})
            if(clearWhenEmpty||value.text.isNotEmpty())SoundQIconButton(SoundQIcon.Close,clearLabel,onClear,Modifier.heightIn(min=minimumHeight),enabled=clearEnabled,outlined=false)
            trailing?.invoke(this)
        }
        SoundQDivider()
    }
}

enum class SoundQTabsTreatment { Existing, MainPageCells }
/** Retain the original source-compatible call/trailing-lambda API for unrelated callers. */
@Composable fun SoundQTabs(labels:List<String>,selected:Int,onSelect:(Int)->Unit) =
    SoundQTabs(labels,selected,Modifier,SoundQTabsTreatment.Existing,onSelect=onSelect)

@Composable fun SoundQTabs(labels:List<String>,selected:Int,modifier:Modifier,treatment:SoundQTabsTreatment,
    bottomRule:Boolean=true,
    /** Spoken names of the tabs that carry an alert mark, by index. */
    alerts:Map<Int,String> = emptyMap(),onSelect:(Int)->Unit) {
    if(treatment==SoundQTabsTreatment.Existing) {
        Row(modifier.fillMaxWidth().horizontalScroll(rememberScrollState()).selectableGroup()) {
            labels.forEachIndexed {index,label ->
                val active=index==selected
                Column(Modifier.width(IntrinsicSize.Max).widthIn(min=96.dp).selectable(active,role=Role.Tab,onClick={onSelect(index)})) {
                    Box(Modifier.heightIn(min=48.dp).padding(horizontal=16.dp,vertical=12.dp),contentAlignment=Alignment.Center) {
                        Text(label,style=SoundQ.typography.body,color=if(active)SoundQ.colors.primary else SoundQ.colors.muted,maxLines=1,softWrap=false)
                    }
                    Box(Modifier.fillMaxWidth().height(1.dp).background(if(active)SoundQ.colors.primary else SoundQ.colors.border))
                }
            }
        }
    } else {
        Column(modifier) {
            Row(Modifier.fillMaxWidth().height(IntrinsicSize.Min).horizontalScroll(rememberScrollState()).selectableGroup()) {
                labels.forEachIndexed {index,label->
                    val active=index==selected
                    val interactions=remember {androidx.compose.foundation.interaction.MutableInteractionSource()}
                    val focused by interactions.collectIsFocusedAsState()
                    Box(Modifier.width(IntrinsicSize.Max).fillMaxHeight().sizeIn(minWidth=48.dp,minHeight=48.dp)
                        .background(if(active)SoundQ.colors.surface else SoundQ.colors.background)
                        .cellRule(start=index>0)
                        .soundQCellFocus(focused)
                        .selectable(active,interactionSource=interactions,indication=LocalIndication.current,role=Role.Tab,onClick={onSelect(index)})
                        .then(alerts[index]?.let {name->Modifier.semantics {contentDescription=name}} ?: Modifier)
                        .padding(horizontal=SoundQ.spacing.gutter,vertical=SoundQ.spacing.small),contentAlignment=Alignment.Center) {
                        val ink=if(active)SoundQ.colors.text else SoundQ.colors.muted
                        @Composable fun Label()=Text(label,style=SoundQ.typography.caption,color=ink,maxLines=1,softWrap=false)
                        if(index in alerts)Row(Modifier,horizontalArrangement=Arrangement.spacedBy(6.dp),verticalAlignment=Alignment.CenterVertically) {
                            Label()
                            SoundQIcon(SoundQIcon.Alert,null,Modifier.size(16.dp),tint=ink)
                        } else Label()
                    }
                }
            }
            if(bottomRule)SoundQDivider()
        }
    }
}
private val LocalMediaRowBottomRule=staticCompositionLocalOf {true}

/** Paint slot boundaries above all translated children, without changing list geometry. */
@Composable fun SoundQMediaListRules(listState:LazyListState,content:@Composable (Modifier)->Unit) {
    val color=SoundQ.colors.border
    val width=SoundQ.sizes.border
    CompositionLocalProvider(LocalMediaRowBottomRule provides false) {
        content(Modifier.drawWithContent {
            drawContent()
            val info=listState.layoutInfo
            val thickness=ruleThickness(width)
            clipRect(left=0f,top=0f,right=size.width,bottom=size.height) {
                info.visibleItemsInfo.forEach {item ->
                    val bottom=(item.offset+item.size-info.viewportStartOffset).toFloat()
                    drawRect(color,topLeft=Offset(0f,bottom-thickness),size=androidx.compose.ui.geometry.Size(size.width,thickness))
                }
            }
        })
    }
}

/** Whole pixels, so every separator has the same weight at fractional densities. */
private fun Density.ruleThickness(width:Dp)=width.toPx().roundToInt().coerceAtLeast(1).toFloat()

/** Paint on the complete row host unless its list owns the stationary boundaries. */
@Composable fun Modifier.mediaRowBottomRule():Modifier {
    if(!LocalMediaRowBottomRule.current)return this
    val color=SoundQ.colors.border
    val width=SoundQ.sizes.border
    return drawWithContent {
        drawContent()
        val thickness=ruleThickness(width)
        drawRect(color,topLeft=Offset(0f,size.height-thickness),size=androidx.compose.ui.geometry.Size(size.width,thickness))
    }
}
@Composable fun mediaRowBackground(current:Boolean):Color = if(current)SoundQ.colors.surface else SoundQ.colors.background

val LocalMediaRowCompactMetadata=staticCompositionLocalOf {false}

/** Placeholders pulse on the media row grid without exposing fake result controls. [mark] sits on the empty cover. */
@Composable fun SoundQMediaRowSkeleton(modifier:Modifier=Modifier,showSupporting:Boolean=true,mark:(@Composable BoxScope.()->Unit)?=null) {
    val pulse=skeletonPulse()
    val height=SoundQ.sizes.mediaRow
    val colors=SoundQ.colors
    Row(modifier.fillMaxWidth().height(height).background(mediaRowBackground(false)).mediaRowBottomRule(),
        verticalAlignment=Alignment.CenterVertically) {
        Box(Modifier.size(height)) {
            Box(Modifier.fillMaxSize().then(pulse).background(colors.surface))
            mark?.let {Box(Modifier.fillMaxSize().clearAndSetSemantics {},content=it)}
        }
        Column(Modifier.weight(1f).padding(horizontal=8.dp).then(pulse),verticalArrangement=Arrangement.spacedBy(6.dp)) {
            Box(Modifier.fillMaxWidth(.64f).height(12.dp).background(colors.raised))
            Box(Modifier.fillMaxWidth(.42f).height(8.dp).background(colors.surface))
            if(showSupporting)Box(Modifier.fillMaxWidth(.29f).height(8.dp).background(colors.surface))
        }
        Spacer(Modifier.width(48.dp))
    }
}

@Composable private fun skeletonPulse():Modifier {
    if(SoundQ.motion.reduced)return Modifier
    val alpha=rememberInfiniteTransition(label="Loading rows").animateFloat(1f,.45f,
        infiniteRepeatable(tween(900,easing=FastOutSlowInEasing),RepeatMode.Reverse),label="Pulse")
    return Modifier.graphicsLayer {this.alpha=alpha.value}
}

/** Names the rows beneath it. With [onClick] it also opens the full list and shows an arrow in the row action column. */
@Composable fun SoundQSectionHeading(label:String,modifier:Modifier=Modifier,detail:String?=null,onClick:(()->Unit)?=null,
    trailing:(@Composable ()->Unit)?=null) {
    val interactions=remember {androidx.compose.foundation.interaction.MutableInteractionSource()}
    val focused by interactions.collectIsFocusedAsState()
    Row(modifier.fillMaxWidth().heightIn(min=SoundQ.sizes.target).background(SoundQ.colors.surface).mediaRowBottomRule()
        .then(if(onClick==null)Modifier else Modifier.soundQCellFocus(focused)
            .clickable(interactions,LocalIndication.current,role=Role.Button,onClick=onClick)),
        verticalAlignment=Alignment.CenterVertically) {
        Text(label,Modifier.weight(1f).padding(start=SoundQ.spacing.gutter,end=SoundQ.spacing.medium,top=SoundQ.spacing.small,bottom=SoundQ.spacing.small)
            .semantics {heading()},style=SoundQ.typography.section,color=SoundQ.colors.muted)
        detail?.let {Text(it,Modifier.padding(end=if(onClick==null&&trailing==null)SoundQ.spacing.gutter else 0.dp),
            style=SoundQ.typography.caption,color=SoundQ.colors.muted)}
        if(onClick!=null)Box(Modifier.size(SoundQ.sizes.target),contentAlignment=Alignment.Center) {
            SoundQIcon(SoundQIcon.Arrow,null,mirrored(),tint=SoundQ.colors.primary)
        }
        trailing?.invoke()
    }
}

/** One tappable line of plain text, such as a past search. Rows touch; the rule belongs to the target. */
@Composable fun SoundQTextRow(text:String,onClick:()->Unit,modifier:Modifier=Modifier) {
    val interactions=remember {androidx.compose.foundation.interaction.MutableInteractionSource()}
    val focused by interactions.collectIsFocusedAsState()
    Box(modifier.fillMaxWidth().heightIn(min=56.dp).background(SoundQ.colors.background).mediaRowBottomRule().soundQCellFocus(focused)
        .clickable(interactions,LocalIndication.current,role=Role.Button,onClick=onClick)
        .padding(horizontal=SoundQ.spacing.gutter,vertical=SoundQ.spacing.medium),contentAlignment=Alignment.CenterStart) {
        Text(text,style=SoundQ.typography.body,color=SoundQ.colors.text)
    }
}

/** The import this row started. Idle and Failed offer Add; Unknown offers the caller's check. */
enum class SoundQRowImport(val label:String?) {
    Idle(null),Active("Adding to Library"),Complete("In Library"),Failed("Couldn’t add"),Unknown("Import status unknown")
}
/** Add, then one more cell: the song's menu, or the upload itself when [onOpen] is given. A tap on the row plays. */
class SoundQMediaPreviewActions(val pending:Boolean,val addEnabled:Boolean,val importing:SoundQRowImport=SoundQRowImport.Idle,
    val onCheckImport:()->Unit={},
    /** The title with whatever separates it from another row of the same name, such as its version. */
    val spoken:String?=null,val onOpen:(()->Unit)?=null,val openLabel:String="",val onAdd:()->Unit)

/** compactSupporting retains dense facts; supportingMaxLines > 1 opts into natural-height event facts. */
@Composable fun SoundQMediaRow(title:String,subtitle:String,current:Boolean,onActivate:()->Unit,onMore:(()->Unit)?,modifier:Modifier=Modifier,artwork:(@Composable ()->Unit)?=null,supporting:String?=null,metadata:(@Composable ()->Unit)?=null,enabled:Boolean=true,compactSupporting:String?=supporting,supportingMaxLines:Int=1,preview:SoundQMediaPreviewActions?=null,activateLabel:String?=null,
    /** Keeps three separate lines at any text size. The row and its cover grow with the text. */
    stacked:Boolean=false,description:String?=null,opens:Boolean=false) {
    require(supportingMaxLines>0)
    val colors=SoundQ.colors
    val multiline=supportingMaxLines>1
    val largeText=LocalDensity.current.fontScale>=1.3f
    val enlarged=largeText&&!stacked
    // Normal geometry stays fixed; enlarged text reserves title, artist/duration, then analysis.
    val rowHeight=if(enlarged&&metadata!=null)106.dp else if(stacked&&largeText)mediaRowStackedHeight() else SoundQ.sizes.mediaRow
    val compactFact=compactSupporting?.takeIf {it.isNotBlank()} ?: supporting
    val density=LocalDensity.current
    val titleStyle=if(enlarged&&!multiline)SoundQ.typography.title.copy(lineHeight=with(density){38.dp.toSp()}) else SoundQ.typography.title
    val artistStyle=if(enlarged&&!multiline)SoundQ.typography.caption.copy(lineHeight=with(density){34.dp.toSp()}) else SoundQ.typography.caption
    val identity=listOf(LocalMediaMarqueeIdentity.current,title,subtitle)
    Box(modifier.fillMaxWidth().then(if(multiline)Modifier.heightIn(min=rowHeight)else Modifier.height(rowHeight))
        .background(mediaRowBackground(current))
        .mediaRowBottomRule()
        .semantics(mergeDescendants=true) {
            selected=current;if(current)stateDescription="Current track"
            // A metadata content description must not eclipse the song's accessible identity.
            contentDescription=description ?: listOfNotNull(title,subtitle,supporting ?: compactFact).joinToString(", ")
        }
        .clickable(enabled=enabled&&preview?.pending!=true,role=Role.Button,onClickLabel=activateLabel ?: if(preview!=null)"Play preview" else null,onClick=onActivate)) {
        Row(if(multiline)Modifier.fillMaxWidth().height(IntrinsicSize.Min).heightIn(min=rowHeight)else Modifier.fillMaxSize(),verticalAlignment=Alignment.CenterVertically) {
            SoundQArtworkSlot(Modifier.testTag("media-artwork"),size=rowHeight,artwork=artwork)
            Column(Modifier.weight(1f).then(if(multiline)Modifier else Modifier.fillMaxHeight()).padding(horizontal=if(enlarged&&metadata!=null&&!multiline)4.dp else 8.dp),verticalArrangement=Arrangement.Center) {
                SoundQMediaIdentityText(title,current,identity,modifier=(if(multiline)Modifier.fillMaxWidth() else if(enlarged)Modifier.height(38.dp) else Modifier).testTag("media-title"),
                    style=titleStyle,color=if(current)colors.primary else colors.text)
                if(multiline) {
                    // History facts own the full lane below identity and optional real metadata.
                    SoundQMediaIdentityText(subtitle,current,identity,modifier=Modifier.fillMaxWidth().testTag("media-artist"),style=artistStyle,color=colors.muted)
                    metadata?.invoke()
                    supporting?.let {
                        Text(it,Modifier.fillMaxWidth(),color=colors.muted,style=SoundQ.typography.caption,
                            maxLines=supportingMaxLines,softWrap=true,overflow=TextOverflow.Ellipsis)
                    }
                } else if(enlarged)Box(Modifier.height(if(metadata!=null)68.dp else 34.dp).fillMaxWidth()) {
                    // The metadata slot paints duration at the right of this first line and analysis below.
                    Row(Modifier.height(34.dp).fillMaxWidth(if(metadata!=null)0.4f else 1f),verticalAlignment=Alignment.CenterVertically) {
                        SoundQMediaIdentityText(subtitle,current,identity,modifier=Modifier.weight(1f).testTag("media-artist"),style=artistStyle,color=colors.muted)
                        compactFact?.let {fact ->
                            Text(fact,Modifier.weight(1f,fill=false).padding(start=4.dp)
                                .clearAndSetSemantics {text=androidx.compose.ui.text.AnnotatedString(supporting ?: fact)},
                                style=artistStyle,color=colors.muted,maxLines=1,softWrap=false,overflow=TextOverflow.Ellipsis)
                        }
                    }
                    if(metadata!=null)CompositionLocalProvider(LocalMediaRowCompactMetadata provides true) {
                        Box(Modifier.fillMaxWidth()) {metadata()}
                    }
                } else {
                    SoundQMediaIdentityText(subtitle,current,identity,modifier=Modifier.testTag("media-artist"),style=artistStyle,color=colors.muted)
                    if(metadata!=null||supporting!=null)Row(Modifier.fillMaxWidth(),verticalAlignment=Alignment.CenterVertically) {
                        if(metadata!=null)Box(Modifier.width(IntrinsicSize.Max)) {metadata()}
                        supporting?.let {
                            Text(it,modifier=Modifier.weight(1f).padding(start=if(metadata!=null)4.dp else 0.dp),
                                color=colors.muted,style=SoundQ.typography.caption,maxLines=1,softWrap=false,overflow=TextOverflow.Ellipsis)
                        }
                    }
                }
            }
            val cell=Modifier.width(48.dp).fillMaxHeight()
            if(preview!=null)SoundQMediaRowActions(title,preview,onMore,enabled,cell)
            else if(onMore!=null)CellIcon(SoundQIcon.More,"More for $title",onMore,cell)
            else if(opens)Box(cell,contentAlignment=Alignment.Center) {SoundQIcon(SoundQIcon.Arrow,null,mirrored(),tint=colors.text)}
        }
    }
}
/** Room for a title and two caption lines at the current text size, as tall as the cover beside them. */
@Composable fun mediaRowStackedHeight():Dp {
    val text=with(LocalDensity.current) {SoundQ.typography.title.lineHeight.toDp()+SoundQ.typography.caption.lineHeight.toDp()*2}
    return (text+14.dp).coerceAtLeast(SoundQ.sizes.mediaRow)
}
/** The two cells a song or upload ends with, on covers and on numbered tracks alike. */
@Composable fun SoundQMediaRowActions(title:String,actions:SoundQMediaPreviewActions,onMore:(()->Unit)?,enabled:Boolean=true,modifier:Modifier=Modifier) {
    val open=actions.onOpen
    SoundQRowImportCell(title,actions,modifier)
    if(actions.pending)Box(modifier.sizeIn(minWidth=SoundQ.sizes.target,minHeight=SoundQ.sizes.target),contentAlignment=Alignment.Center) {
        CircularProgressIndicator(Modifier.size(20.dp).semantics {
            contentDescription="Loading $title"
            liveRegion=LiveRegionMode.Polite
        },color=SoundQ.colors.primary,strokeWidth=2.dp)
    } else if(onMore!=null)CellIcon(SoundQIcon.More,"More for ${actions.spoken ?: title}",onMore,modifier,enabled=enabled)
    else if(open!=null)Box(modifier.sizeIn(minWidth=SoundQ.sizes.target,minHeight=SoundQ.sizes.target)
        .semantics {contentDescription=actions.openLabel}.clickable(enabled=enabled,role=Role.Button,onClick=open),contentAlignment=Alignment.Center) {
        SoundQIcon(SoundQPlayerIcon.Open,null,tint=if(enabled)SoundQ.colors.text else SoundQ.colors.disabled)
    }
}
/** Shared in compact and full surfaces; no media/service types in visual module. */
@Composable fun SoundQTransport(playing:Boolean,available:Boolean,preparing:Boolean,onPrimary:()->Unit,onPrevious:(()->Unit)?=null,onNext:(()->Unit)?=null,canPrevious:Boolean=false,canNext:Boolean=false,
    shuffle:Boolean=false,repeat:Int=0,onShuffle:(()->Unit)?=null,onRepeat:(()->Unit)?=null,modifier:Modifier=Modifier,basicOnly:Boolean=false) {
    BoxWithConstraints(modifier.fillMaxWidth()) {
        Row(Modifier.fillMaxWidth(),horizontalArrangement=Arrangement.spacedBy(if(maxWidth<350.dp)0.dp else 8.dp,Alignment.CenterHorizontally),verticalAlignment=Alignment.CenterVertically) {
            if(!basicOnly)PlayerControl("Shuffle ${if(shuffle)"on" else "off"}",onShuffle,available&&onShuffle!=null,active=shuffle) {
                SoundQIcon(SoundQPlayerIcon.Shuffle,null,tint=it)
            }
            PlayerControl("Previous track",onPrevious,available&&canPrevious&&onPrevious!=null) {SoundQIcon(SoundQIcon.Previous,null,tint=it)}
            PlayerControl(if(playing||preparing)"Pause" else "Play",onPrimary,available,primary=true) {
                SoundQIcon(if(playing||preparing)SoundQIcon.Pause else SoundQIcon.Play,null,tint=it)
            }
            PlayerControl("Next track",onNext,available&&canNext&&onNext!=null) {SoundQIcon(SoundQIcon.Next,null,tint=it)}
            val repeatLabel="Repeat ${when(repeat){1->"one";2->"all";else->"off"}}"
            if(!basicOnly)PlayerControl(repeatLabel,onRepeat,available&&onRepeat!=null,active=repeat==1||repeat==2) {
                Box(contentAlignment=Alignment.Center) {
                    SoundQIcon(SoundQPlayerIcon.Repeat,null,tint=it)
                    if(repeat==1)Text("1",modifier=Modifier.clearAndSetSemantics {},style=SoundQ.typography.mono,color=it)
                }
            }
        }
    }
}
/** Optional caller-owned transport admission; owner excludes progress and includes selection incarnation. */
class CompactPlayerSwipe(val owner:Any,val canNext:Boolean,val canPrevious:Boolean,val onNext:()->Unit,val onPrevious:()->Unit)

/** Observe before child clickables; claim only after slop, never turn a drag into a button tap. */
@Composable private fun Modifier.compactPlayerSwipes(swipe:CompactPlayerSwipe?):Modifier {
    val actions by rememberUpdatedState(swipe)
    // A renewed lease permanently retires a held contact, even if capability/owner returns (ABA).
    // Keep the recognizer mounted so retirement also consumes the old contact's eventual UP.
    val lease=remember(swipe?.owner,swipe?.canNext,swipe?.canPrevious){Any()}
    val currentLease by rememberUpdatedState(lease)
    return pointerInput(Unit) {
        val threshold=maxOf(48.dp.toPx(),viewConfiguration.touchSlop*2)
        awaitEachGesture {
            val down=awaitFirstDown(requireUnconsumed=false,pass=PointerEventPass.Initial)
            if(actions==null)return@awaitEachGesture
            val captured=currentLease
            var rejected=down.isConsumed
            var dragging=false
            var displacement=Offset.Zero
            do {
                val event=awaitPointerEvent(PointerEventPass.Initial)
                val change=event.changes.firstOrNull {it.id==down.id}
                // Android CANCEL may arrive as a consumed synthetic UP, not coroutine cancellation.
                if(currentLease!==captured||actions==null||event.changes.size!=1||change==null||event.changes.any {it.isConsumed})rejected=true
                if(change!=null) {
                    displacement=change.position-down.position
                    val x=kotlin.math.abs(displacement.x)
                    val y=kotlin.math.abs(displacement.y)
                    if(y>viewConfiguration.touchSlop&&y>=x)rejected=true
                    if(x>viewConfiguration.touchSlop&&x>y)dragging=true
                }
                if(rejected||dragging)event.changes.forEach {it.consume()}
                if(event.changes.none {it.pressed}) {
                    if(!rejected&&dragging&&kotlin.math.abs(displacement.x)>=threshold&&
                        kotlin.math.abs(displacement.x)>kotlin.math.abs(displacement.y)) {
                        actions?.let {current->
                            if(displacement.x<0&&current.canNext)current.onNext()
                            else if(displacement.x>0&&current.canPrevious)current.onPrevious()
                        }
                    }
                    break
                }
            } while(true)
        }
    }
}

@Composable fun SoundQCompactPlayer(title:String,artist:String,playing:Boolean,available:Boolean,preparing:Boolean,onExpand:()->Unit,onPrimary:()->Unit,onQueue:()->Unit,artwork:(@Composable ()->Unit)?=null,timing:CompactSongTiming=CompactSongTiming(),swipe:CompactPlayerSwipe?=null) {
    val density=LocalDensity.current
    val measurer=androidx.compose.ui.text.rememberTextMeasurer()
    val titleHeight=with(density){measurer.measure("Ag",SoundQ.typography.title,maxLines=1).size.height.toDp()}
    val artistHeight=with(density){measurer.measure("Ag",SoundQ.typography.caption,maxLines=1).size.height.toDp()}
    val clockWidth=with(density){measurer.measure(timing.clockText,SoundQ.typography.mono,maxLines=1).size.width.toDp()}
    val hasClock=timing.selected
    val displayTitle=title
    val identity=listOf(timing.identity ?: LocalMediaMarqueeIdentity.current,displayTitle,artist)
    val colors=SoundQ.colors
    BoxWithConstraints(Modifier.fillMaxWidth().background(colors.player).compactPlayerSwipes(swipe)) {
        val footer=hasClock&&(density.fontScale>=1.3f||clockWidth>maxWidth-72.dp-96.dp-16.dp)
        val rowHeight=if(footer)(titleHeight+artistHeight+8.dp).coerceAtLeast(72.dp) else 72.dp
        val stackClock=clockWidth>maxWidth-16.dp
        val clock:@Composable ()->Unit={
            Text(if(footer&&stackClock)timing.clockText.replace(" / ","\n/ ") else timing.clockText,
                Modifier.fillMaxWidth().semantics {contentDescription=timing.clockDescription},
                style=SoundQ.typography.mono,color=colors.muted,softWrap=false)
        }
        Column(Modifier.fillMaxWidth()) {
            Row(Modifier.fillMaxWidth().height(rowHeight),verticalAlignment=Alignment.CenterVertically) {
                Row(Modifier.weight(1f).fillMaxHeight()
                    .semantics(mergeDescendants=true) {
                        contentDescription="$displayTitle, $artist"
                        stateDescription=when {timing.state==CompactPlaybackState.Ended->"Playback ended";playing->"Playing";timing.state==CompactPlaybackState.None->"Nothing playing";else->"Paused"}
                    }
                    .clickable(role=Role.Button,onClickLabel="Open now playing",onClick=onExpand),verticalAlignment=Alignment.CenterVertically) {
                    SoundQArtworkSlot(Modifier.testTag("compact-artwork"),size=rowHeight,artwork=artwork)
                    Column(Modifier.weight(1f).padding(horizontal=8.dp),verticalArrangement=Arrangement.Center) {
                        SoundQMediaIdentityText(displayTitle,selected=timing.selected,identity=identity,modifier=Modifier.testTag("compact-title"),style=SoundQ.typography.title)
                        if(artist.isNotEmpty())SoundQMediaIdentityText(artist,selected=timing.selected,identity=identity,modifier=Modifier.testTag("compact-artist"),style=SoundQ.typography.caption,color=colors.muted)
                        if(hasClock&&!footer)clock()
                    }
                }
                CellIcon(if(playing||preparing)SoundQIcon.Pause else SoundQIcon.Play,
                    if(playing||preparing)"Pause" else "Play",onPrimary,
                    modifier=Modifier.width(48.dp).fillMaxHeight().cellRule(start=true),enabled=available)
                CellIcon(SoundQIcon.List,"Open listening queue",onQueue,Modifier.width(48.dp).fillMaxHeight().cellRule(start=true))
            }
            if(footer)Box(Modifier.fillMaxWidth().clickable(role=Role.Button,onClickLabel="Open now playing",onClick=onExpand).padding(horizontal=8.dp,vertical=4.dp)) {clock()}
        }
        val fraction=timing.fraction
        Box(Modifier.fillMaxWidth().height(2.dp).background(colors.border)
            .then(if(fraction!=null)Modifier.semantics {progressBarRangeInfo=ProgressBarRangeInfo(fraction,0f..1f)} else Modifier)
            .drawBehind {if(fraction!=null)drawRect(colors.primary,size=androidx.compose.ui.geometry.Size(size.width*fraction,size.height))})
    }
}
/**
 * Separators for touching cells. Each shared edge has one owner: a cell draws its start edge unless it is first,
 * and a row draws its top edge only when nothing above already ends in a rule. A full border on touching cells doubles.
 */
@Composable fun Modifier.cellRule(start:Boolean=false,top:Boolean=false,bottom:Boolean=false):Modifier {
    val color=SoundQ.colors.border
    val width=SoundQ.sizes.border
    return drawBehind {
        val thickness=ruleThickness(width)
        if(start)drawRect(color,size=Size(thickness,size.height))
        if(top)drawRect(color,size=Size(size.width,thickness))
        if(bottom)drawRect(color,topLeft=Offset(0f,size.height-thickness),size=Size(size.width,thickness))
    }
}

/** Border-free target for cells whose container owns the shared boundaries. */
@Composable fun SoundQRowImportCell(title:String,actions:SoundQMediaPreviewActions,modifier:Modifier=Modifier) {
    val cell=modifier.sizeIn(minWidth=SoundQ.sizes.target,minHeight=SoundQ.sizes.target)
    when(actions.importing) {
        // After a failure Add is its own retry; the row says what happened.
        SoundQRowImport.Idle,SoundQRowImport.Failed->CellIcon(SoundQIcon.Plus,"Add to Library: ${actions.spoken ?: title}",actions.onAdd,cell,enabled=actions.addEnabled)
        SoundQRowImport.Unknown->CellIcon(SoundQIcon.Info,"Check import: $title",actions.onCheckImport,cell)
        SoundQRowImport.Active->Box(cell,contentAlignment=Alignment.Center) {
            CircularProgressIndicator(Modifier.size(20.dp).semantics {
                contentDescription="Adding to Library: $title"
                liveRegion=LiveRegionMode.Polite
            },color=SoundQ.colors.primary,strokeWidth=2.dp)
        }
        SoundQRowImport.Complete->Box(cell.semantics {
            contentDescription="In Library: $title"
            liveRegion=LiveRegionMode.Polite
        },contentAlignment=Alignment.Center) {SoundQIcon(SoundQIcon.Check,null,tint=SoundQ.colors.primary)}
    }
}
@Composable private fun CellIcon(icon:SoundQIcon,label:String,onClick:()->Unit,modifier:Modifier=Modifier,enabled:Boolean=true) {
    Box(modifier.sizeIn(minWidth=SoundQ.sizes.target,minHeight=SoundQ.sizes.target)
        .semantics {contentDescription=label}
        .clickable(enabled=enabled,role=Role.Button,onClick=onClick),contentAlignment=Alignment.Center) {
        SoundQIcon(icon,null,tint=if(enabled)SoundQ.colors.text else SoundQ.colors.disabled)
    }
}

/** The four root destinations are a fixed row, not wrapping legacy tabs. */
@Composable fun SoundQBottomNavigation(selected:String,onSelect:(String)->Unit) {
    val labels=listOf("Home","Discover","Library","Playlists")
    val icons=listOf(SoundQIcon.Home,SoundQIcon.Search,SoundQIcon.Library,SoundQIcon.List)
    val expandedText=LocalDensity.current.fontScale>1f
    Column(Modifier.fillMaxWidth()) {
        SoundQDivider()
        Row(Modifier.fillMaxWidth().height(IntrinsicSize.Min).selectableGroup()) {
            labels.forEachIndexed {index,label->
                val active=label==selected
                Column(Modifier.weight(1f).fillMaxHeight().heightIn(min=64.dp)
                    .background(if(active)SoundQ.colors.surface else SoundQ.colors.background)
                    .cellRule(start=index>0)
                    .selectable(selected=active,role=Role.Tab,onClick={onSelect(label)})
                    .padding(vertical=SoundQ.spacing.small),horizontalAlignment=Alignment.CenterHorizontally,verticalArrangement=Arrangement.Center) {
                    SoundQIcon(icons[index],null,tint=if(active)SoundQ.colors.primary else SoundQ.colors.muted)
                    Text(label,style=SoundQ.typography.caption,color=if(active)SoundQ.colors.text else SoundQ.colors.muted,maxLines=if(expandedText)Int.MAX_VALUE else 1,softWrap=expandedText)
                }
            }
        }
    }
}

/** Viewport host for Queue/editor. The caller owns exactly one weighted content region. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable fun SoundQWorkspaceSheet(title:String,onDismiss:()->Unit,queueGesture:QueueGestureState?=null,
    /** Spoken name of the whole sheet when its title alone does not say what it is for. */
    description:String?=null,closeLabel:String="Close $title",titleStyle:androidx.compose.ui.text.TextStyle=SoundQ.typography.title,
    /** False when the caller puts [SoundQWorkspaceTitle] inside its own list, to give large text more room. */
    fixedTitle:Boolean=true,container:Color=SoundQ.colors.sheet,actions:@Composable RowScope.()->Unit={},content:@Composable ColumnScope.()->Unit) {
    val dismiss by rememberUpdatedState(onDismiss)
    val requestDismiss:()->Unit={if(queueGesture?.cancel()!=true)dismiss()}
    val state=rememberModalBottomSheetState(skipPartiallyExpanded=true,confirmValueChange={value->value!=SheetValue.Hidden||queueGesture?.cancel()!=true})
    val worker=rememberCoroutineScope()
    val handleDismiss:()->Unit={worker.launch {state.hide();if(!state.isVisible)dismiss()};Unit}
    ModalBottomSheet(onDismissRequest={if(!state.isVisible)dismiss()},sheetState=state,sheetGesturesEnabled=false,
        modifier=Modifier.fillMaxHeight().then(if(description==null)Modifier else Modifier.semantics {paneTitle=description}).onPreviewKeyEvent {
            if(queueGesture?.onKey(it)==true)true
            else if(it.key==Key.Escape&&it.type==KeyEventType.KeyUp){requestDismiss();true}else false
        },dragHandle=null,shape=RectangleShape,containerColor=container,
        scrimColor=SoundQ.colors.scrim.copy(alpha=soundq.design.generated.SoundQComposeTokens.MOTION_SCRIM_OPACITY)) {
        Column(Modifier.fillMaxWidth().fillMaxHeight().imePadding()) {
            SoundQSheetDragHandle(title,handleDismiss)
            if(fixedTitle)SoundQWorkspaceTitle(title,requestDismiss,closeLabel,titleStyle,actions)
            Column(Modifier.weight(1f).fillMaxWidth(),content=content)
        }
    }
}

/** Title, caller actions and Close on one line, ruled off from the content under it. */
@Composable fun SoundQWorkspaceTitle(title:String,onClose:()->Unit,closeLabel:String="Close $title",style:androidx.compose.ui.text.TextStyle=SoundQ.typography.title,
    actions:@Composable RowScope.()->Unit={}) {
    Row(Modifier.fillMaxWidth().heightIn(min=56.dp),verticalAlignment=Alignment.CenterVertically) {
        Text(title,Modifier.weight(1f).padding(horizontal=SoundQ.spacing.gutter).semantics {heading()},style=style)
        actions()
        CellIcon(SoundQIcon.Close,closeLabel,onClose,Modifier.heightIn(min=56.dp))
    }
    SoundQDivider()
}

@Composable fun SoundQSeek(position:Long,duration:Long,identity:String?,onSeek:(Long)->Unit) {
    val known=duration>0
    var draft by remember(identity,duration) {mutableStateOf<Long?>(null)}
    val semantics=if(known)Modifier.semantics {contentDescription="Playback position"}
        else Modifier.clearAndSetSemantics {
            contentDescription="Playback position";stateDescription="Duration unavailable";disabled()
            progressBarRangeInfo=ProgressBarRangeInfo.Indeterminate
        }
    val elapsed=formatSongTime(draft ?: position)
    SoundQScrubSlider(position,duration,known,identity,{draft=it},onSeek,"$elapsed / ${if(known)formatSongTime(duration) else "—"}",
        modifier=Modifier.fillMaxWidth().heightIn(min=SoundQ.sizes.target).then(semantics),
        clockModifier=Modifier.fillMaxWidth().then(if(known)Modifier else Modifier.semantics {contentDescription="Elapsed $elapsed, Duration unavailable"}))
}

/** Only downs in this full-size target may request drag dismissal. Body/nested scroll never may. */
@Composable private fun SoundQSheetDragHandle(title:String,onDismiss:()->Unit) {
    val dismiss by rememberUpdatedState(onDismiss)
    val threshold=with(LocalDensity.current){96.dp.toPx()}
    Box(Modifier.fillMaxWidth().height(48.dp)
        .semantics {
            contentDescription="Drag to close $title"
            onClick(label="Close $title"){dismiss();true}
            dismiss {dismiss();true}
        }
        .onKeyEvent {
            if(it.type==KeyEventType.KeyUp&&(it.key==Key.Enter||it.key==Key.Spacebar)){dismiss();true}else false
        }.focusable()
        .pointerInput(title,threshold) {
            awaitEachGesture {
                val down=awaitFirstDown(pass=PointerEventPass.Initial)
                down.consume()
                var refused=false
                while(true) {
                    val event=awaitPointerEvent(PointerEventPass.Initial)
                    val change=event.changes.firstOrNull {it.id==down.id}
                    if(change==null||event.changes.any {it.isConsumed}||event.changes.count {it.pressed}>1)refused=true
                    val travel=change?.let {it.position-down.position} ?: Offset.Zero
                    if(kotlin.math.abs(travel.x)>viewConfiguration.touchSlop&&kotlin.math.abs(travel.x)>kotlin.math.abs(travel.y))refused=true
                    val released=change!=null&&!change.pressed
                    event.changes.forEach {it.consume()}
                    if(released) {
                        if(!refused&&travel.y>=threshold&&travel.y>kotlin.math.abs(travel.x)*1.5f)dismiss()
                        break
                    }
                    if(event.changes.none {it.pressed})break
                }
            }
        },contentAlignment=Alignment.Center) {
        Box(Modifier.width(40.dp).height(4.dp).background(SoundQ.colors.muted))
    }
}
/** Actions opt into a flush list; existing editors retain their form spacing and palette. */
enum class SoundQSheetPresentation { Form, Actions }
@OptIn(ExperimentalMaterial3Api::class)
@Composable fun SoundQSheet(title:String,onDismiss:()->Unit,queueGesture:QueueGestureState?=null,dismissAdmission:()->Boolean={true},scrollState:ScrollState=rememberScrollState(),onEscape:(()->Unit)?=null,presentation:SoundQSheetPresentation=SoundQSheetPresentation.Form,
    /** Replaces the title line, for a sheet about one song. It receives the sheet's own close action. */
    header:(@Composable (()->Unit)->Unit)?=null,content:@Composable ColumnScope.()->Unit) {
    val admit by rememberUpdatedState(dismissAdmission)
    val dismiss by rememberUpdatedState(onDismiss)
    val requestDismiss:()->Unit={if(queueGesture?.cancel()!=true&&admit())dismiss()}
    val sheetState=rememberModalBottomSheetState(skipPartiallyExpanded=true,confirmValueChange={value -> value!=SheetValue.Hidden||(queueGesture?.cancel()!=true&&admit())})
    val worker=rememberCoroutineScope()
    val handleDismiss:()->Unit={worker.launch {sheetState.hide();if(!sheetState.isVisible)dismiss()};Unit}
    // Material3 Back completes even when hide was vetoed. Completion is not a new dismissal intent.
    ModalBottomSheet(onDismissRequest={if(!sheetState.isVisible)dismiss()},modifier=Modifier.onPreviewKeyEvent {
            if(queueGesture?.onKey(it)==true)true
            else if(it.key==Key.Escape&&it.type==KeyEventType.KeyUp){(onEscape?:requestDismiss)();true}
            else false
        },shape=RectangleShape,containerColor=if(presentation==SoundQSheetPresentation.Actions)SoundQ.colors.background else SoundQ.colors.sheet,scrimColor=SoundQ.colors.scrim.copy(alpha=soundq.design.generated.SoundQComposeTokens.MOTION_SCRIM_OPACITY),
        sheetState=sheetState,sheetGesturesEnabled=false,dragHandle=null) {
        SoundQSheetDragHandle(title,handleDismiss)
        val actions=presentation==SoundQSheetPresentation.Actions
        Column(Modifier.fillMaxWidth().imePadding().verticalScroll(scrollState).padding(if(actions)0.dp else SoundQ.spacing.gutter),verticalArrangement=Arrangement.spacedBy(if(actions)0.dp else SoundQ.spacing.medium)) {
            if(header!=null)header(requestDismiss)
            else Row(Modifier.padding(if(actions)SoundQ.spacing.gutter else 0.dp),verticalAlignment=Alignment.CenterVertically) {Text(title,Modifier.weight(1f).semantics {heading()},style=SoundQ.typography.heading);SoundQIconButton(SoundQIcon.Close,"Close $title",requestDismiss)}
            content()
        }
    }
}
