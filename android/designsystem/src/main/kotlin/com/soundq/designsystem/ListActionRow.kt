package com.soundq.designsystem

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsFocusedAsState
import androidx.compose.foundation.layout.*
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp

/** List continuation/navigation with the same artwork lane as a media row. */
@Composable fun SoundQListActionRow(label:String,onClick:()->Unit,enabled:Boolean=true,description:String=label,
    icon:SoundQIcon=SoundQIcon.List,supporting:String?=null,maxLines:Int=2,vector:SoundQPlayerIcon?=null) {
    val interactions=remember {MutableInteractionSource()}
    val focused by interactions.collectIsFocusedAsState()
    val ink=if(enabled)SoundQ.colors.primary else SoundQ.colors.disabled
    Row(Modifier.fillMaxWidth().heightIn(min=SoundQ.sizes.mediaRow)
        .background(SoundQ.colors.background).mediaRowBottomRule().soundQCellFocus(focused)
        .semantics(mergeDescendants=true) {contentDescription=description}
        .clickable(interactionSource=interactions,indication=androidx.compose.foundation.LocalIndication.current,
            enabled=enabled,role=Role.Button,onClick=onClick),verticalAlignment=Alignment.CenterVertically) {
        SoundQArtworkSlot(size=SoundQ.sizes.mediaRow,artwork={
            if(vector!=null)SoundQIcon(vector,null,tint=ink) else SoundQIcon(icon,null,tint=ink)
        })
        Column(Modifier.weight(1f).padding(horizontal=8.dp,vertical=SoundQ.spacing.small)) {
            Text(label,style=SoundQ.typography.title,color=ink,maxLines=maxLines)
            supporting?.let {Text(it,style=SoundQ.typography.caption,color=SoundQ.colors.muted)}
        }
    }
}

/** A short statement in a list, with its one way forward beside it. Announced when it appears. */
@Composable fun SoundQNoticeRow(text:String,modifier:Modifier=Modifier,action:String?=null,actionDescription:String?=action,onAction:(()->Unit)?=null) {
    Row(modifier.fillMaxWidth().heightIn(min=56.dp).background(SoundQ.colors.background).mediaRowBottomRule()
        .padding(start=SoundQ.spacing.gutter),verticalAlignment=Alignment.CenterVertically) {
        Text(text,Modifier.weight(1f).padding(vertical=SoundQ.spacing.medium).semantics {liveRegion=LiveRegionMode.Polite},
            style=SoundQ.typography.body,color=SoundQ.colors.text)
        if(action!=null&&onAction!=null)Box(Modifier.sizeIn(minWidth=SoundQ.sizes.target,minHeight=56.dp)
            .semantics {actionDescription?.let {contentDescription=it}}
            .clickable(role=Role.Button,onClick=onAction).padding(horizontal=SoundQ.spacing.gutter),contentAlignment=Alignment.Center) {
            Text(action,style=SoundQ.typography.title,color=SoundQ.colors.primary)
        } else Spacer(Modifier.width(SoundQ.spacing.gutter))
    }
}
