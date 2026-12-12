package com.offline.interpreter

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.*
import androidx.compose.foundation.shape.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Delete
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.*
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import java.util.Locale

private fun time(seconds: Int) = String.format(Locale.ROOT, "%02d:%02d", seconds / 60, seconds % 60)

@Composable
fun Transcript(session: Session, target: Language, large: Boolean, bilingual: Boolean, modifier: Modifier) {
    val captions = session.visible
    val state = rememberLazyListState()
    var follow by remember { mutableStateOf(true) }
    LaunchedEffect(state) {
        snapshotFlow { state.isScrollInProgress to state.canScrollForward }.collect { (moving, below) ->
            if (moving) follow = !below
            if (!below) follow = true
        }
    }
    LaunchedEffect(captions.size, follow, target, large, bilingual) {
        if (follow && captions.isNotEmpty()) state.scrollToItem(captions.lastIndex)
    }
    Box(modifier.fillMaxWidth()) {
        LazyColumn(Modifier.fillMaxSize(), state, contentPadding = PaddingValues(vertical = 16.dp),
            verticalArrangement = Arrangement.spacedBy(27.dp)) {
            items(captions, key = { it.second }) { caption ->
                Row(Modifier.fillMaxWidth(), horizontalArrangement = if (caption.self) Arrangement.End else Arrangement.Start) {
                    CaptionCard(caption, target, large, bilingual)
                }
            }
        }
        if (captions.isEmpty()) {
            Text(if (session.finished) "示例已结束" else "等待下一句…", Modifier.align(Alignment.Center),
                color = colors.onSurfaceVariant)
        } else if (!follow && state.canScrollForward) {
            FilledTonalButton({ follow = true }, Modifier.align(Alignment.BottomCenter)) {
                Text("回到最新")
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun CaptionCard(caption: Caption, target: Language, large: Boolean, bilingual: Boolean) {
    val clipboard = LocalClipboardManager.current
    var menu by remember { mutableStateOf(false) }
    val translated = caption.translations[target]
    val self = caption.self
    val shape = RoundedCornerShape(18.dp)
    Box {
        val block = if (self) Modifier.widthIn(max = 320.dp).clip(shape).background(colors.surfaceVariant)
            else Modifier.fillMaxWidth().clip(RoundedCornerShape(6.dp))
        Column(block.combinedClickable(onClickLabel = "复制字幕", onClick = { menu = true },
                onLongClickLabel = "复制字幕", onLongClick = { menu = true })
            .padding(horizontal = if (self) 16.dp else 5.dp, vertical = if (self) 13.dp else 1.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (self) {
                    Text("我", fontSize = 13.sp, fontWeight = FontWeight.Medium, color = colors.onSurfaceVariant)
                } else {
                    Wave(signal, Modifier.size(17.dp))
                    Text("对方", color = colors.onSurfaceVariant, fontSize = 13.sp, fontWeight = FontWeight.Medium)
                }
                Text(time(caption.second), color = colors.onSurfaceVariant, fontSize = 12.sp)
            }
            Spacer(Modifier.height(if (self) 4.dp else 7.dp))
            Text(translated ?: caption.source, color = colors.onSurface,
                fontSize = (if (self) 16 else 22).sp * (if (large) 1.22f else 1f),
                fontWeight = if (self) FontWeight.Normal else FontWeight.Bold,
                lineHeight = (if (large) 36 else if (self) 24 else 31).sp)
            if (bilingual && !self && target != caption.language) {
                Text(caption.source, Modifier.padding(top = 4.dp), color = colors.onSurfaceVariant,
                    fontSize = if (large) 18.sp else 15.sp, lineHeight = if (large) 26.sp else 22.sp)
            }
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            if (translated != null && target != caption.language) {
                DropdownMenuItem(text = { Text("复制译文") }, onClick = {
                    clipboard.setText(AnnotatedString(translated))
                    menu = false
                })
            }
            DropdownMenuItem(text = { Text("复制原文") }, onClick = {
                clipboard.setText(AnnotatedString(caption.source))
                menu = false
            })
        }
    }
}

@Composable
fun Controls(session: Session, bilingual: Boolean, changeDisplay: () -> Unit) {
    HorizontalDivider(color = colors.outlineVariant)
    Row(Modifier.fillMaxWidth().height(56.dp).padding(start = 5.dp), verticalAlignment = Alignment.CenterVertically) {
        if (session.canUndo) {
            Text("字幕已清空", color = colors.onSurfaceVariant, fontSize = 14.sp)
            TextButton(session::undo) { Text("撤销") }
        } else {
            val live = !session.finished && !session.paused
            Wave(if (live) signal else colors.onSurfaceVariant, Modifier.size(18.dp))
            val state = when {
                session.finished -> "示例结束"
                session.paused -> "已暂停"
                else -> "示例播放中"
            }
            Text(time(session.elapsed), Modifier.padding(start = 8.dp), fontSize = 15.sp,
                color = colors.onSurface, fontWeight = FontWeight.Medium)
            Text(state, Modifier.padding(start = 10.dp), color = colors.onSurfaceVariant, fontSize = 13.sp)
        }
        Spacer(Modifier.weight(1f))
        TextButton(session::end) { Text(if (session.finished) "返回首页" else "结束") }
    }
    Row(Modifier.fillMaxWidth().padding(bottom = 24.dp), horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.CenterVertically) {
        IconButton(onClick = session::clear, enabled = session.visible.isNotEmpty(),
            modifier = Modifier.size(56.dp).background(colors.surfaceVariant, CircleShape)) {
            Icon(Icons.Outlined.Delete, "清空字幕", tint = colors.onSurface)
        }
        Box(Modifier.weight(1f)) {
            MainButton(when {
                session.finished -> "重新体验"
                session.paused -> "继续播放"
                else -> "暂停播放"
            }, session::toggle) {
                when {
                    session.finished -> Icon(Icons.Rounded.Refresh, null)
                    session.paused -> Icon(Icons.Rounded.PlayArrow, null)
                    else -> Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                        repeat(2) { Box(Modifier.size(5.dp, 17.dp).background(colors.background, CircleShape)) }
                    }
                }
            }
        }
        IconButton(onClick = changeDisplay, modifier = Modifier.size(56.dp)
            .background(colors.surfaceVariant, CircleShape)) {
            Text(if (bilingual) "双语" else "单语", color = colors.onSurface, fontSize = 14.sp, fontWeight = FontWeight.Bold)
        }
    }
}
