package com.offline.interpreter.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.VolumeOff
import androidx.compose.material.icons.automirrored.filled.VolumeUp
import androidx.compose.material.icons.filled.ArrowDownward
import androidx.compose.material.icons.filled.ArrowDropDown
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.CloudDownload
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.DeleteOutline
import androidx.compose.material.icons.filled.Headphones
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SmallFloatingActionButton
import androidx.compose.material3.Snackbar
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarResult
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.offline.interpreter.model.Language
import com.offline.interpreter.model.SessionSpeakerProfile
import com.offline.interpreter.model.SpeakerRole
import com.offline.interpreter.model.SubtitleItem
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MainInterpreterScreen(
    viewModel: InterpreterViewModel,
    onOpenSettings: () -> Unit,
    onRequestMicPermission: () -> Unit
) {
    val subtitles by viewModel.subtitles.collectAsState()
    val speakerProfiles by viewModel.speakerProfiles.collectAsState()
    val isRunning by viewModel.isRunning.collectAsState()
    val isPaused by viewModel.isPaused.collectAsState()
    val isMuted by viewModel.isMuted.collectAsState()
    val targetLang by viewModel.targetLang.collectAsState()
    val routeStatus by viewModel.routeStatus.collectAsState()
    val isThermalDegraded by viewModel.isThermalDegraded.collectAsState()
    val backpressure by viewModel.backpressureWarning.collectAsState()
    val disconnectedNotice by viewModel.headphoneDisconnectedNotice.collectAsState()
    val requiredReady by viewModel.requiredModelsReady.collectAsState()
    val aggDownload by viewModel.aggregateRequiredDownload.collectAsState()
    val largeFont by viewModel.largeSubtitleFont.collectAsState()
    val showLatencyDebug by viewModel.showLatencyDebug.collectAsState()
    val permStatus by viewModel.permissionStatus.collectAsState()

    val listState = rememberLazyListState()
    val snackbarHostState = remember { SnackbarHostState() }
    val scope = rememberCoroutineScope()
    val clipboard = LocalClipboardManager.current
    val currentView = LocalView.current

    // 听译中保持屏幕常亮（方便随时看字幕；停止或切后台自动释放，仍支持手动按电源键息屏后台运行）
    DisposableEffect(currentView, isRunning) {
        currentView.keepScreenOn = isRunning
        onDispose {
            currentView.keepScreenOn = false
        }
    }

    var showLangSheet by remember { mutableStateOf(false) }
    var showMissingPackSheet by remember { mutableStateOf(false) }
    var showCellularConfirm by remember { mutableStateOf(false) }
    var copyTargetItem by remember { mutableStateOf<SubtitleItem?>(null) }
    var editingSpeakerId by remember { mutableStateOf<String?>(null) }

    // Q3A + Q6A：单人静默显示「对方」，出现第 2 位对方或任一说话人改名后自动显形并回溯刷新全部气泡色标
    val isMultiSpeakerVisual = speakerProfiles.size >= 2 ||
        speakerProfiles.values.any { !it.customName.isNullOrBlank() }

    // 正常连耳机听译 3 秒后自动柔和淡化状态胶囊，不抢注意力
    var softFadeStatus by remember { mutableStateOf(false) }
    LaunchedEffect(isRunning, routeStatus.isHeadphoneConnected, isMuted, disconnectedNotice, isThermalDegraded, backpressure) {
        softFadeStatus = false
        if (isRunning && routeStatus.isHeadphoneConnected && !isMuted && !disconnectedNotice && !isThermalDegraded && !backpressure) {
            delay(3000)
            softFadeStatus = true
        }
    }

    // 滚动锁定：用户在底部附近时自动跟随新字幕；上滑回翻历史时暂停跟随并浮现「回到最新」
    val isNearBottom by remember {
        derivedStateOf {
            val total = listState.layoutInfo.totalItemsCount
            if (total == 0) true
            else {
                val lastVisible = listState.layoutInfo.visibleItemsInfo.lastOrNull()?.index ?: 0
                lastVisible >= total - 2
            }
        }
    }

    LaunchedEffect(subtitles.size) {
        if (subtitles.isNotEmpty() && isNearBottom) {
            listState.animateScrollToItem(subtitles.lastIndex)
        }
    }

    // 目标语底部半屏选择器（Q5A）
    if (showLangSheet) {
        ModalBottomSheet(
            onDismissRequest = { showLangSheet = false },
            sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
        ) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 20.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                Text(
                    text = "翻译成：",
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.padding(bottom = 8.dp)
                )
                Language.entries.forEach { lang ->
                    val selected = lang == targetLang
                    Surface(
                        shape = RoundedCornerShape(14.dp),
                        color = if (selected) MaterialTheme.colorScheme.primaryContainer
                        else MaterialTheme.colorScheme.surfaceContainerLow,
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(14.dp))
                            .clickable {
                                viewModel.selectTargetLanguage(lang)
                                showLangSheet = false
                            }
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 18.dp, vertical = 14.dp),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            Text(
                                text = lang.displayName,
                                style = MaterialTheme.typography.bodyLarge,
                                fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal,
                                color = if (selected) MaterialTheme.colorScheme.onPrimaryContainer
                                else MaterialTheme.colorScheme.onSurface
                            )
                            if (selected) {
                                Icon(
                                    Icons.Default.Check,
                                    contentDescription = null,
                                    tint = MaterialTheme.colorScheme.onPrimaryContainer
                                )
                            }
                        }
                    }
                }
                Spacer(Modifier.height(20.dp))
            }
        }
    }

    // 缺离线包时点「开始听译」弹出底部半屏引导（Q18A）
    if (showMissingPackSheet) {
        ModalBottomSheet(
            onDismissRequest = { showMissingPackSheet = false },
            sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
        ) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 24.dp, vertical = 12.dp),
                verticalArrangement = Arrangement.spacedBy(14.dp)
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    Icon(
                        Icons.Default.CloudDownload,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.primary
                    )
                    Text(
                        text = if (aggDownload.isDownloading) "离线听译包正在下载中" else "离线听译包尚未就绪",
                        style = MaterialTheme.typography.titleMedium,
                        fontWeight = FontWeight.SemiBold
                    )
                }
                Text(
                    text = if (aggDownload.isDownloading)
                        "已完成 ${aggDownload.completedMb} MB / ${aggDownload.totalMb} MB（${(aggDownload.progress * 100).toInt()}%），下载完成后即可离线听译。"
                    else
                        "需先下载核心离线包（约 ${aggDownload.totalMb} MB），下载后全程断网可用。",
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
                if (aggDownload.isDownloading) {
                    LinearProgressIndicator(
                        progress = { aggDownload.progress },
                        modifier = Modifier.fillMaxWidth().height(8.dp).clip(CircleShape)
                    )
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    TextButton(
                        onClick = { showMissingPackSheet = false },
                        modifier = Modifier.weight(1f)
                    ) { Text("稍后再说") }
                    Button(
                        onClick = {
                            if (viewModel.isMeteredNetwork()) {
                                showCellularConfirm = true
                            } else {
                                viewModel.downloadAllRequiredModels()
                            }
                        },
                        enabled = !aggDownload.isDownloading,
                        modifier = Modifier.weight(1.4f),
                        shape = RoundedCornerShape(24.dp)
                    ) {
                        Text(if (aggDownload.isDownloading) "下载中..." else "立即下载")
                    }
                }
                Spacer(Modifier.height(16.dp))
            }
        }
    }

    if (showCellularConfirm) {
        AlertDialog(
            onDismissRequest = { showCellularConfirm = false },
            title = { Text("当前为移动网络") },
            text = { Text("离线听译包共约 ${aggDownload.totalMb} MB，确定使用移动流量下载吗？") },
            confirmButton = {
                Button(onClick = {
                    showCellularConfirm = false
                    viewModel.downloadAllRequiredModels()
                }) { Text("继续下载") }
            },
            dismissButton = {
                TextButton(onClick = { showCellularConfirm = false }) { Text("取消") }
            }
        )
    }

    // Q7B：轻点气泡左上角角色标签，支持自定义改名与一键合并纠错
    editingSpeakerId?.let { spkId ->
        val profile = speakerProfiles[spkId]
        if (profile != null) {
            SpeakerEditDialog(
                profile = profile,
                otherProfiles = speakerProfiles.values.filter { it.id != spkId },
                onDismiss = { editingSpeakerId = null },
                onSaveName = { newName ->
                    viewModel.renameSpeaker(spkId, newName)
                    editingSpeakerId = null
                    scope.launch {
                        snackbarHostState.currentSnackbarData?.dismiss()
                        snackbarHostState.showSnackbar(
                            if (newName.isBlank()) "已恢复默认名称 ${profile.defaultLabel}"
                            else "已重命名为 ${newName.trim()}"
                        )
                    }
                },
                onMergeInto = { target ->
                    val fromLabel = profile.displayName
                    if (viewModel.mergeSpeaker(spkId, target.id)) {
                        editingSpeakerId = null
                        scope.launch {
                            snackbarHostState.currentSnackbarData?.dismiss()
                            snackbarHostState.showSnackbar("已将 $fromLabel 合并到 ${target.displayName}")
                        }
                    }
                }
            )
        } else {
            editingSpeakerId = null
        }
    }

    // 长按气泡菜单（复制文本 + 多人模式下快捷改名/合并入口）
    copyTargetItem?.let { item ->
        ModalBottomSheet(
            onDismissRequest = { copyTargetItem = null },
            sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
        ) {
            Column(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Text("快捷操作", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
                if (!item.translatedText.isNullOrBlank()) {
                    CopyActionRow(label = "复制译文", preview = item.translatedText) {
                        clipboard.setText(AnnotatedString(item.translatedText))
                        copyTargetItem = null
                        scope.launch {
                            snackbarHostState.currentSnackbarData?.dismiss()
                            snackbarHostState.showSnackbar("已复制译文")
                        }
                    }
                }
                CopyActionRow(label = "复制原文", preview = item.originalText) {
                    clipboard.setText(AnnotatedString(item.originalText))
                    copyTargetItem = null
                    scope.launch {
                        snackbarHostState.currentSnackbarData?.dismiss()
                        snackbarHostState.showSnackbar("已复制原文")
                    }
                }
                val itemSpeakerProfile = item.speakerId?.let { speakerProfiles[it] }
                if (item.role == SpeakerRole.OTHER && itemSpeakerProfile != null && isMultiSpeakerVisual) {
                    CopyActionRow(
                        label = "编辑说话人（改名 / 合并）",
                        preview = "当前角色：${itemSpeakerProfile.displayName}"
                    ) {
                        copyTargetItem = null
                        editingSpeakerId = itemSpeakerProfile.id
                    }
                }
                Spacer(Modifier.height(16.dp))
            }
        }
    }

    Scaffold(
        containerColor = MaterialTheme.colorScheme.background,
        snackbarHost = {
            SnackbarHost(
                hostState = snackbarHostState,
                modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp)
            ) { data ->
                Snackbar(
                    snackbarData = data,
                    shape = RoundedCornerShape(14.dp)
                )
            }
        },
        topBar = {
            // 极简顶栏：左「自动识别 ➔ 目标语 ▾」，右「⚙ 设置」（Q2A + Q5A）
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .statusBarsPadding()
                    .padding(start = 16.dp, end = 8.dp, top = 8.dp, bottom = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                Surface(
                    shape = RoundedCornerShape(22.dp),
                    color = MaterialTheme.colorScheme.surfaceContainer,
                    modifier = Modifier
                        .clip(RoundedCornerShape(22.dp))
                        .clickable { showLangSheet = true }
                ) {
                    Row(
                        modifier = Modifier.padding(start = 16.dp, end = 10.dp, top = 9.dp, bottom = 9.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp)
                    ) {
                        Text(
                            text = "自动识别",
                            style = MaterialTheme.typography.labelLarge,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                        Text(
                            text = "➔",
                            style = MaterialTheme.typography.labelLarge,
                            color = MaterialTheme.colorScheme.primary
                        )
                        Text(
                            text = targetLang.displayName,
                            style = MaterialTheme.typography.titleSmall,
                            fontWeight = FontWeight.SemiBold,
                            color = MaterialTheme.colorScheme.onSurface
                        )
                        Icon(
                            imageVector = Icons.Default.ArrowDropDown,
                            contentDescription = "切换目标语种",
                            tint = MaterialTheme.colorScheme.onSurfaceVariant,
                            modifier = Modifier.size(20.dp)
                        )
                    }
                }

                IconButton(onClick = onOpenSettings) {
                    Icon(
                        imageVector = Icons.Default.Settings,
                        contentDescription = "设置",
                        tint = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
            }
        },
        bottomBar = {
            // 底部柔和单行状态胶囊 + 单手拇指主控栏（置于 Scaffold.bottomBar，Snackbar 自动浮于其正上方，零遮挡）
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .navigationBarsPadding()
                    .padding(horizontal = 16.dp, vertical = 12.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                StatusPillRow(
                    requiredReady = requiredReady,
                    aggDownload = aggDownload,
                    disconnectedNotice = disconnectedNotice,
                    isThermalDegraded = isThermalDegraded,
                    backpressure = backpressure,
                    isHeadphoneConnected = routeStatus.isHeadphoneConnected,
                    headphoneDisplay = routeStatus.headphoneName?.takeIf { it.isNotBlank() }
                        ?: routeStatus.headphoneTypeLabel ?: "耳机",
                    isMuted = isMuted,
                    isPaused = isPaused,
                    softFaded = softFadeStatus,
                    onClickDownload = { showMissingPackSheet = true }
                )

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    // 左侧：清空字幕（带 3 秒撤销 Snackbar — Q10A）
                    Box(modifier = Modifier.width(52.dp), contentAlignment = Alignment.Center) {
                        if (subtitles.isNotEmpty()) {
                            FilledTonalIconButton(
                                onClick = {
                                    if (viewModel.clearSubtitlesWithUndo()) {
                                        scope.launch {
                                            snackbarHostState.currentSnackbarData?.dismiss()
                                            val res = snackbarHostState.showSnackbar(
                                                message = "已清空当前字幕",
                                                actionLabel = "撤销",
                                                duration = SnackbarDuration.Short
                                            )
                                            if (res == SnackbarResult.ActionPerformed) {
                                                viewModel.undoClearSubtitles()
                                            }
                                        }
                                    }
                                },
                                modifier = Modifier.size(46.dp)
                            ) {
                                Icon(Icons.Default.DeleteOutline, contentDescription = "清空字幕")
                            }
                        }
                    }

                    // 中央：56dp 宽胶囊主按钮（轻点开始 / 长按 0.65s 停止防误触）
                    PrimaryListenButton(
                        isRunning = isRunning,
                        isPaused = isPaused,
                        modifier = Modifier
                            .weight(1f)
                            .padding(horizontal = 14.dp)
                            .height(56.dp),
                        onStartClick = {
                            if (!requiredReady) {
                                showMissingPackSheet = true
                            } else if (!permStatus.hasMic) {
                                onRequestMicPermission()
                                scope.launch {
                                    snackbarHostState.currentSnackbarData?.dismiss()
                                    snackbarHostState.showSnackbar("请先允许麦克风权限以开始听译")
                                }
                            } else {
                                viewModel.startInterpretation()
                            }
                        },
                        onStopLongPressConfirmed = {
                            viewModel.stopSession()
                        },
                        onShortTapWhileRunning = {
                            scope.launch {
                                snackbarHostState.currentSnackbarData?.dismiss()
                                snackbarHostState.showSnackbar("为防误触，请长按按钮停止听译")
                            }
                        }
                    )

                    // 右侧：耳机播报 / 静音仅看字幕快捷切换（Q4A + Q9A）
                    Box(modifier = Modifier.width(52.dp), contentAlignment = Alignment.Center) {
                        val effectiveSilent = isMuted || !routeStatus.isHeadphoneConnected
                        FilledTonalIconButton(
                            onClick = {
                                if (!routeStatus.isHeadphoneConnected) {
                                    scope.launch {
                                        snackbarHostState.currentSnackbarData?.dismiss()
                                        snackbarHostState.showSnackbar("未连耳机 · 连上任意耳机后自动开启播报")
                                    }
                                } else {
                                    val nowMuted = viewModel.toggleMute()
                                    scope.launch {
                                        snackbarHostState.currentSnackbarData?.dismiss()
                                        snackbarHostState.showSnackbar(
                                            if (nowMuted) "已切换为静音仅看字幕" else "已恢复耳机语音播报"
                                        )
                                    }
                                }
                            },
                            colors = IconButtonDefaults.filledTonalIconButtonColors(
                                containerColor = if (!effectiveSilent)
                                    MaterialTheme.colorScheme.primaryContainer
                                else
                                    MaterialTheme.colorScheme.surfaceContainerHigh
                            ),
                            modifier = Modifier.size(46.dp)
                        ) {
                            Icon(
                                imageVector = if (effectiveSilent) Icons.AutoMirrored.Filled.VolumeOff else Icons.Default.Headphones,
                                contentDescription = if (effectiveSilent) "静音仅字幕" else "耳机播报中",
                                tint = if (!effectiveSilent)
                                    MaterialTheme.colorScheme.onPrimaryContainer
                                else
                                    MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                    }
                }
            }
        }
    ) { innerPadding ->
        // 中部沉浸式双语字幕区
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding)
        ) {
            if (subtitles.isEmpty()) {
                EmptySubtitleState(
                    isRunning = isRunning,
                    hasHeadphone = routeStatus.isHeadphoneConnected,
                    isMuted = isMuted,
                    requiredReady = requiredReady
                )
            } else {
                LazyColumn(
                    state = listState,
                    modifier = Modifier.fillMaxSize(),
                    contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    items(subtitles, key = { it.id }) { item ->
                        val profile = item.speakerId?.let { speakerProfiles[it] }
                        SubtitleBubbleV2(
                            item = item,
                            speakerProfile = if (isMultiSpeakerVisual) profile else null,
                            largeFont = largeFont,
                            showLatencyDebug = showLatencyDebug,
                            onTapSpeakerLabel = {
                                profile?.let { editingSpeakerId = it.id }
                            },
                            onTapOther = {
                                if (item.translatedText.isNullOrBlank()) return@SubtitleBubbleV2
                                val replayed = viewModel.replaySubtitle(item)
                                if (!replayed) {
                                    scope.launch {
                                        snackbarHostState.currentSnackbarData?.dismiss()
                                        snackbarHostState.showSnackbar("连接任意耳机后即可轻点重播语音")
                                    }
                                }
                            },
                            onLongPress = { copyTargetItem = item }
                        )
                    }
                }

                // 上滑回翻历史时浮现「回到最新」小胶囊
                androidx.compose.animation.AnimatedVisibility(
                    visible = !isNearBottom,
                    enter = fadeIn(),
                    exit = fadeOut(),
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .padding(bottom = 12.dp)
                ) {
                    Surface(
                        shape = CircleShape,
                        tonalElevation = 4.dp,
                        color = MaterialTheme.colorScheme.primaryContainer,
                        modifier = Modifier
                            .clip(CircleShape)
                            .clickable {
                                scope.launch {
                                    if (subtitles.isNotEmpty()) {
                                        listState.animateScrollToItem(subtitles.lastIndex)
                                    }
                                }
                            }
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 14.dp, vertical = 7.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp)
                        ) {
                            Icon(
                                Icons.Default.ArrowDownward,
                                contentDescription = null,
                                modifier = Modifier.size(16.dp),
                                tint = MaterialTheme.colorScheme.onPrimaryContainer
                            )
                            Text(
                                text = "回到最新",
                                style = MaterialTheme.typography.labelMedium,
                                color = MaterialTheme.colorScheme.onPrimaryContainer
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun PrimaryListenButton(
    isRunning: Boolean,
    isPaused: Boolean,
    modifier: Modifier = Modifier,
    onStartClick: () -> Unit,
    onStopLongPressConfirmed: () -> Unit,
    onShortTapWhileRunning: () -> Unit
) {
    val pulseTransition = rememberInfiniteTransition(label = "pulse")
    val dotAlpha by pulseTransition.animateFloat(
        initialValue = 0.35f,
        targetValue = 1f,
        animationSpec = infiniteRepeatable(
            animation = tween(durationMillis = 750),
            repeatMode = RepeatMode.Reverse
        ),
        label = "dot"
    )

    if (!isRunning) {
        Button(
            onClick = onStartClick,
            shape = RoundedCornerShape(28.dp),
            colors = ButtonDefaults.buttonColors(
                containerColor = MaterialTheme.colorScheme.primary,
                contentColor = MaterialTheme.colorScheme.onPrimary
            ),
            modifier = modifier
        ) {
            Icon(
                imageVector = if (isPaused) Icons.Default.PlayArrow else Icons.Default.Mic,
                contentDescription = null,
                modifier = Modifier.size(20.dp)
            )
            Spacer(Modifier.width(8.dp))
            Text(
                text = if (isPaused) "恢复听译" else "开始听译",
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.SemiBold
            )
        }
        return
    }

    // 听译中：长按 650ms 填充进度条并震动停止，杜绝误触意外中断
    val holdProgress = remember { Animatable(0f) }
    val haptic = LocalHapticFeedback.current
    val scope = rememberCoroutineScope()
    val latestOnStop by rememberUpdatedState(onStopLongPressConfirmed)
    val latestOnShortTap by rememberUpdatedState(onShortTapWhileRunning)

    LaunchedEffect(isRunning) {
        holdProgress.snapTo(0f)
    }

    Surface(
        shape = RoundedCornerShape(28.dp),
        color = MaterialTheme.colorScheme.secondaryContainer,
        contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
        modifier = modifier
            .clip(RoundedCornerShape(28.dp))
            .pointerInput(Unit) {
                detectTapGestures(
                    onPress = {
                        var stopTriggered = false
                        val fillJob = scope.launch {
                            holdProgress.snapTo(0f)
                            holdProgress.animateTo(
                                targetValue = 1f,
                                animationSpec = tween(durationMillis = 650, easing = LinearEasing)
                            )
                            stopTriggered = true
                            haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                            latestOnStop()
                        }
                        val released = tryAwaitRelease()
                        if (!stopTriggered) {
                            fillJob.cancel()
                            scope.launch {
                                holdProgress.animateTo(0f, animationSpec = tween(durationMillis = 150))
                            }
                            if (released) {
                                latestOnShortTap()
                            }
                        }
                    }
                )
            }
    ) {
        Box(
            modifier = Modifier.fillMaxSize(),
            contentAlignment = Alignment.Center
        ) {
            if (holdProgress.value > 0.01f) {
                Box(
                    modifier = Modifier
                        .align(Alignment.CenterStart)
                        .fillMaxHeight()
                        .fillMaxWidth(holdProgress.value)
                        .background(MaterialTheme.colorScheme.error.copy(alpha = 0.24f))
                )
            }
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.Center
            ) {
                Box(
                    modifier = Modifier
                        .size(10.dp)
                        .alpha(dotAlpha)
                        .clip(CircleShape)
                        .background(
                            if (holdProgress.value > 0.05f) MaterialTheme.colorScheme.error
                            else MaterialTheme.colorScheme.tertiary
                        )
                )
                Spacer(Modifier.width(10.dp))
                Text(
                    text = if (holdProgress.value > 0.05f) "继续按住停止…" else "正在听译 · 长按停止",
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold
                )
            }
        }
    }
}

@Composable
private fun StatusPillRow(
    requiredReady: Boolean,
    aggDownload: AggregateDownloadProgress,
    disconnectedNotice: Boolean,
    isThermalDegraded: Boolean,
    backpressure: Boolean,
    isHeadphoneConnected: Boolean,
    headphoneDisplay: String,
    isMuted: Boolean,
    isPaused: Boolean,
    softFaded: Boolean,
    onClickDownload: () -> Unit
) {
    val (text, clickableDownload, isSoftWarn) = when {
        !requiredReady && aggDownload.isDownloading ->
            Triple("正在准备离线包 · ${(aggDownload.progress * 100).toInt()}%", true, false)
        !requiredReady ->
            Triple("离线听译包未就绪 · 点此下载", true, true)
        disconnectedNotice ->
            Triple("耳机已断开 · 已自动切为仅字幕模式", false, true)
        isThermalDegraded ->
            Triple("机身偏热 · 已切换省电语音", false, true)
        backpressure ->
            Triple("对方语速较快 · 已自动跳过旧语音", false, false)
        isPaused ->
            Triple("已在通知栏暂停听译", false, false)
        isMuted && isHeadphoneConnected ->
            Triple("已静音 · 当前仅显示字幕", false, false)
        !isHeadphoneConnected ->
            Triple("未连耳机 · 当前仅显示字幕（连耳机自动播报）", false, false)
        else ->
            Triple("已连 $headphoneDisplay · 仅播报对方", false, false)
    }

    val bg = if (isSoftWarn) MaterialTheme.colorScheme.tertiaryContainer.copy(alpha = 0.7f)
    else MaterialTheme.colorScheme.surfaceContainer

    Surface(
        shape = CircleShape,
        color = bg,
        modifier = Modifier
            .height(32.dp)
            .alpha(if (softFaded) 0.55f else 1f)
            .clip(CircleShape)
            .then(if (clickableDownload) Modifier.clickable(onClick = onClickDownload) else Modifier)
    ) {
        Box(
            contentAlignment = Alignment.Center,
            modifier = Modifier.padding(horizontal = 14.dp)
        ) {
            Text(
                text = text,
                style = MaterialTheme.typography.labelMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 1
            )
        }
    }
}

@Composable
private fun EmptySubtitleState(
    isRunning: Boolean,
    hasHeadphone: Boolean,
    isMuted: Boolean,
    requiredReady: Boolean
) {
    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(horizontal = 36.dp),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        Box(
            modifier = Modifier
                .size(64.dp)
                .clip(CircleShape)
                .background(MaterialTheme.colorScheme.surfaceContainer),
            contentAlignment = Alignment.Center
        ) {
            Icon(
                imageVector = if (hasHeadphone && !isMuted) Icons.Default.Headphones else Icons.Default.Mic,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.primary,
                modifier = Modifier.size(30.dp)
            )
        }
        Spacer(Modifier.height(16.dp))
        Text(
            text = when {
                isRunning -> "正在聆听对方说话..."
                !requiredReady -> "先下载离线包，随时断网听译"
                hasHeadphone -> "戴上耳机，点击下方开始听译"
                else -> "点击下方即可开启实时双语字幕"
            },
            style = MaterialTheme.typography.titleMedium,
            fontWeight = FontWeight.Medium,
            textAlign = TextAlign.Center
        )
        Spacer(Modifier.height(6.dp))
        Text(
            text = if (hasHeadphone) "你说话时自动跳过翻译，耳机只播报对方"
            else "连上任意蓝牙或有线耳机后，自动开启语音播报",
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            textAlign = TextAlign.Center
        )
    }
}

@Composable
private fun speakerAccentColor(colorIndex: Int): Color {
    val dark = isSystemInDarkTheme()
    val lightPalette = listOf(
        Color(0xFF1F6E8C), // A: 青蓝
        Color(0xFF6B5B95), // B: 靛紫
        Color(0xFFC06C28), // C: 暖琥珀
        Color(0xFF2E7D5B), // D: 松石绿
        Color(0xFFB44C63), // E: 珊瑚玫
        Color(0xFF7A6A2E)  // F: 橄榄金
    )
    val darkPalette = listOf(
        Color(0xFF7CC8E8),
        Color(0xFFB8A9E6),
        Color(0xFFF0AD6E),
        Color(0xFF7FD4AE),
        Color(0xFFEB94A8),
        Color(0xFFD4C57A)
    )
    val palette = if (dark) darkPalette else lightPalette
    return palette[colorIndex.mod(palette.size)]
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun SpeakerEditDialog(
    profile: SessionSpeakerProfile,
    otherProfiles: List<SessionSpeakerProfile>,
    onDismiss: () -> Unit,
    onSaveName: (String) -> Unit,
    onMergeInto: (SessionSpeakerProfile) -> Unit
) {
    var nameInput by remember(profile.id, profile.customName) {
        mutableStateOf(profile.customName.orEmpty())
    }
    val dotColor = speakerAccentColor(profile.colorIndex)

    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Box(
                    modifier = Modifier
                        .size(10.dp)
                        .clip(CircleShape)
                        .background(dotColor)
                )
                Text("编辑 ${profile.displayName}")
            }
        },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                OutlinedTextField(
                    value = nameInput,
                    onValueChange = { if (it.length <= 16) nameInput = it },
                    label = { Text("自定义备注名") },
                    placeholder = { Text("如 Alex / 客户（留空恢复默认）") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth()
                )
                if (otherProfiles.isNotEmpty()) {
                    HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.6f))
                    Text(
                        text = "认成同一个人了？一键合并到：",
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                    FlowRow(
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        otherProfiles.forEach { target ->
                            val targetColor = speakerAccentColor(target.colorIndex)
                            FilterChip(
                                selected = false,
                                onClick = { onMergeInto(target) },
                                leadingIcon = {
                                    Box(
                                        modifier = Modifier
                                            .size(8.dp)
                                            .clip(CircleShape)
                                            .background(targetColor)
                                    )
                                },
                                label = { Text(target.displayName) }
                            )
                        }
                    }
                }
            }
        },
        confirmButton = {
            Button(onClick = { onSaveName(nameInput) }) {
                Text("保存")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("取消")
            }
        }
    )
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun SubtitleBubbleV2(
    item: SubtitleItem,
    speakerProfile: SessionSpeakerProfile?,
    largeFont: Boolean,
    showLatencyDebug: Boolean,
    onTapSpeakerLabel: () -> Unit,
    onTapOther: () -> Unit,
    onLongPress: () -> Unit
) {
    val isSelf = item.role == SpeakerRole.SELF
    val translationSize = if (largeFont) 21.sp else 17.sp
    val originalSize = if (largeFont) 15.sp else 13.sp

    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = if (isSelf) Arrangement.End else Arrangement.Start
    ) {
        if (isSelf) {
            // 本人弱化气泡（Q6A）：浅灰底、右对齐、不抢视觉主角
            Surface(
                shape = RoundedCornerShape(topStart = 16.dp, topEnd = 4.dp, bottomStart = 16.dp, bottomEnd = 16.dp),
                color = MaterialTheme.colorScheme.surfaceContainerLow,
                modifier = Modifier
                    .widthIn(max = 280.dp)
                    .clip(RoundedCornerShape(topStart = 16.dp, topEnd = 4.dp, bottomStart = 16.dp, bottomEnd = 16.dp))
                    .combinedClickable(
                        onClick = {},
                        onLongClick = onLongPress
                    )
            ) {
                Column(
                    modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp),
                    verticalArrangement = Arrangement.spacedBy(3.dp)
                ) {
                    Text(
                        text = "我 · 已跳过播报",
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                    Text(
                        text = item.originalText,
                        fontSize = originalSize,
                        lineHeight = if (largeFont) 22.sp else 20.sp,
                        color = MaterialTheme.colorScheme.onSurface.copy(alpha = 0.85f)
                    )
                }
            }
        } else {
            // 对方主角气泡：支持多人色标标签（独立热区轻点改名/合并）+ 同母语同行者单行展示（Q10A）
            val langName = Language.fromCode(item.detectedLang)?.displayName ?: item.detectedLang.uppercase()
            val isSameTargetLangOther = !item.isTranslating && item.translatedText.isNullOrBlank()
            val accentColor = speakerProfile?.let { speakerAccentColor(it.colorIndex) }
                ?: MaterialTheme.colorScheme.primary

            Surface(
                shape = RoundedCornerShape(topStart = 4.dp, topEnd = 18.dp, bottomStart = 18.dp, bottomEnd = 18.dp),
                color = MaterialTheme.colorScheme.surfaceContainerLowest,
                tonalElevation = 1.dp,
                shadowElevation = 0.5.dp,
                modifier = Modifier
                    .widthIn(max = 330.dp)
                    .clip(RoundedCornerShape(topStart = 4.dp, topEnd = 18.dp, bottomStart = 18.dp, bottomEnd = 18.dp))
                    .combinedClickable(
                        onClick = onTapOther,
                        onLongClick = onLongPress
                    )
            ) {
                Column(
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 13.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        if (speakerProfile != null) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(5.dp),
                                modifier = Modifier
                                    .clip(RoundedCornerShape(8.dp))
                                    .clickable(onClick = onTapSpeakerLabel)
                                    .padding(horizontal = 4.dp, vertical = 2.dp)
                            ) {
                                Box(
                                    modifier = Modifier
                                        .size(8.dp)
                                        .clip(CircleShape)
                                        .background(accentColor)
                                )
                                Text(
                                    text = "${speakerProfile.displayName} · $langName",
                                    style = MaterialTheme.typography.labelSmall,
                                    fontWeight = FontWeight.SemiBold,
                                    color = accentColor
                                )
                            }
                        } else {
                            Text(
                                text = "对方 · $langName",
                                style = MaterialTheme.typography.labelSmall,
                                color = MaterialTheme.colorScheme.primary
                            )
                        }

                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp)
                        ) {
                            if (showLatencyDebug && item.latencyMs != null) {
                                val st = item.stageLatency
                                val debugText = if (st != null) {
                                    val ttsPart = st.ttsFirstClauseMs?.let { " / 音${it}" } ?: ""
                                    String.format(
                                        "%.1fs · 识%d/译%d%sms",
                                        item.latencyMs / 1000f,
                                        st.asrMs,
                                        st.translateMs,
                                        ttsPart
                                    )
                                } else {
                                    String.format("%.1fs", item.latencyMs / 1000f)
                                }
                                Text(
                                    text = debugText,
                                    style = MaterialTheme.typography.labelSmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant
                                )
                            }
                            if (isSameTargetLangOther) {
                                Text(
                                    text = "同语种",
                                    style = MaterialTheme.typography.labelSmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.75f)
                                )
                            } else if (!item.isTranslating && !item.translatedText.isNullOrBlank()) {
                                Icon(
                                    imageVector = Icons.AutoMirrored.Filled.VolumeUp,
                                    contentDescription = "轻点重播",
                                    modifier = Modifier.size(15.dp),
                                    tint = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.7f)
                                )
                            }
                        }
                    }

                    if (isSameTargetLangOther) {
                        // Q10A：同母语同行者仅展示一次原文，避免原文/译文重复渲染
                        Text(
                            text = item.originalText,
                            fontSize = translationSize,
                            lineHeight = if (largeFont) 28.sp else 24.sp,
                            fontWeight = FontWeight.Medium,
                            color = MaterialTheme.colorScheme.onSurface
                        )
                    } else {
                        // 译文大字置顶
                        Text(
                            text = if (item.isTranslating) "翻译中…" else item.translatedText.orEmpty(),
                            fontSize = translationSize,
                            lineHeight = if (largeFont) 28.sp else 24.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = if (item.isTranslating) MaterialTheme.colorScheme.onSurfaceVariant
                            else MaterialTheme.colorScheme.onSurface
                        )

                        // 原文小字弱化在下
                        Text(
                            text = item.originalText,
                            fontSize = originalSize,
                            lineHeight = if (largeFont) 21.sp else 19.sp,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun CopyActionRow(
    label: String,
    preview: String,
    onClick: () -> Unit
) {
    Surface(
        shape = RoundedCornerShape(12.dp),
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .clickable(onClick = onClick)
    ) {
        Row(
            modifier = Modifier.padding(14.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            Icon(Icons.Default.ContentCopy, contentDescription = null, modifier = Modifier.size(20.dp))
            Column(modifier = Modifier.weight(1f)) {
                Text(label, style = MaterialTheme.typography.titleSmall)
                Text(
                    text = preview,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1
                )
            }
        }
    }
}
