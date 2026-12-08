package com.offline.interpreter.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.ExpandLess
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.offline.interpreter.model.ModelDownloadState
import com.offline.interpreter.model.SensitivityLevel
import com.offline.interpreter.model.SpeechSpeed
import com.offline.interpreter.model.StageLatencyBreakdown

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsScreen(
    viewModel: InterpreterViewModel,
    onBack: () -> Unit,
    onOpenVoiceEnroll: () -> Unit,
    onOpenDiagnostics: () -> Unit
) {
    val hasVoiceprint by viewModel.hasVoiceprint.collectAsState()
    val voiceprintEnabled by viewModel.voiceprintEnabled.collectAsState()
    val multiSpeakerEnabled by viewModel.multiSpeakerEnabled.collectAsState()
    val sensitivity by viewModel.sensitivity.collectAsState()
    val largeFont by viewModel.largeSubtitleFont.collectAsState()
    val showLatencyDebug by viewModel.showLatencyDebug.collectAsState()
    val speechSpeed by viewModel.speechSpeed.collectAsState()
    val agg by viewModel.aggregateRequiredDownload.collectAsState()
    val modelStates by viewModel.modelStates.collectAsState()

    var expandComponents by remember { mutableStateOf(false) }
    var showCellularDialog by remember { mutableStateOf(false) }
    var showClearModelsDialog by remember { mutableStateOf(false) }

    if (showCellularDialog) {
        AlertDialog(
            onDismissRequest = { showCellularDialog = false },
            title = { Text("当前为移动网络") },
            text = { Text("离线听译包共约 ${agg.totalMb} MB，确定使用移动流量下载吗？") },
            confirmButton = {
                Button(onClick = {
                    showCellularDialog = false
                    viewModel.downloadAllRequiredModels()
                }) { Text("继续下载") }
            },
            dismissButton = {
                TextButton(onClick = { showCellularDialog = false }) { Text("取消") }
            }
        )
    }

    if (showClearModelsDialog) {
        AlertDialog(
            onDismissRequest = { showClearModelsDialog = false },
            title = { Text("清理本地离线包？") },
            text = { Text("删除后将释放本地存储空间，下次听译前需重新下载离线包。") },
            confirmButton = {
                Button(onClick = {
                    showClearModelsDialog = false
                    viewModel.deleteAllModels()
                }) { Text("确认清理") }
            },
            dismissButton = {
                TextButton(onClick = { showClearModelsDialog = false }) { Text("取消") }
            }
        )
    }

    Scaffold(
        containerColor = MaterialTheme.colorScheme.background,
        topBar = {
            TopAppBar(
                title = { Text("设置", fontWeight = FontWeight.SemiBold) },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "返回")
                    }
                }
            )
        }
    ) { innerPadding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp, vertical = 8.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp)
        ) {
            // 分组 1：本人声纹
            SettingsSectionTitle("本人声纹过滤")
            SettingsCard {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("自动过滤我的声音", style = MaterialTheme.typography.titleSmall)
                        Text(
                            text = "关闭后将自动按目标语种进行基础过滤",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    Switch(
                        checked = voiceprintEnabled,
                        onCheckedChange = { viewModel.setVoiceprintEnabled(it) }
                    )
                }

                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f))

                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(10.dp))
                        .clickable(onClick = onOpenVoiceEnroll)
                        .padding(vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("我的声音样本", style = MaterialTheme.typography.titleSmall)
                        Text(
                            text = if (hasVoiceprint) "已录入（仅存不可逆声纹特征）" else "尚未录入 · 点此 5 秒完成",
                            style = MaterialTheme.typography.bodySmall,
                            color = if (hasVoiceprint) MaterialTheme.colorScheme.tertiary
                            else MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    Icon(
                        Icons.AutoMirrored.Filled.KeyboardArrowRight,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }

                if (hasVoiceprint) {
                    TextButton(onClick = { viewModel.clearVoiceprint() }) {
                        Text("清除已录入的声音特征", color = MaterialTheme.colorScheme.error)
                    }
                }

                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f))

                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("声纹识别灵敏度", style = MaterialTheme.typography.titleSmall)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        SensitivityLevel.entries.forEach { level ->
                            FilterChip(
                                selected = sensitivity == level,
                                onClick = { viewModel.setSensitivity(level) },
                                label = { Text(level.label) }
                            )
                        }
                    }
                }

                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f))

                // Q5B + Q11A：强依赖本人声纹；未录声纹时可见置灰并支持点击直达 5 秒录入
                val multiReady = hasVoiceprint && voiceprintEnabled
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(10.dp))
                        .then(
                            if (!hasVoiceprint) Modifier.clickable(onClick = onOpenVoiceEnroll)
                            else Modifier
                        )
                        .padding(vertical = 2.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = "多人说话人区分",
                            style = MaterialTheme.typography.titleSmall,
                            color = if (multiReady) MaterialTheme.colorScheme.onSurface
                            else MaterialTheme.colorScheme.onSurface.copy(alpha = 0.6f)
                        )
                        Text(
                            text = when {
                                !hasVoiceprint -> "需先完成 5 秒本人声纹录入并开启过滤 · 点此立即录入"
                                !voiceprintEnabled -> "请先开启上方「自动过滤我的声音」后自动启用"
                                else -> "自动色标区分 2~6 位对方（单人静默），轻点标签可改名或合并"
                            },
                            style = MaterialTheme.typography.bodySmall,
                            color = if (!hasVoiceprint) MaterialTheme.colorScheme.primary
                            else MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    Switch(
                        checked = multiReady && multiSpeakerEnabled,
                        enabled = multiReady,
                        onCheckedChange = { viewModel.setMultiSpeakerEnabled(it) }
                    )
                }
            }

            // 分组 2：离线听译包
            SettingsSectionTitle("离线听译包")
            SettingsCard {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = if (agg.isAllReady) "核心离线包已就绪" else "离线包未完整下载",
                            style = MaterialTheme.typography.titleSmall
                        )
                        Text(
                            text = "已占用约 ${viewModel.totalInstalledSizeMb()} MB / 总计约 ${agg.totalMb} MB",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                }

                if (agg.isDownloading) {
                    LinearProgressIndicator(
                        progress = { agg.progress },
                        modifier = Modifier.fillMaxWidth().height(7.dp).clip(CircleShape)
                    )
                }

                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    if (!agg.isAllReady) {
                        Button(
                            onClick = {
                                if (viewModel.isMeteredNetwork()) {
                                    showCellularDialog = true
                                } else {
                                    viewModel.downloadAllRequiredModels()
                                }
                            },
                            enabled = !agg.isDownloading,
                            modifier = Modifier.weight(1f)
                        ) {
                            Text(if (agg.isDownloading) "下载中 ${(agg.progress * 100).toInt()}%" else "一键下载 / 补全")
                        }
                    }
                    if (viewModel.totalInstalledSizeMb() > 0 && !agg.isDownloading) {
                        OutlinedButton(
                            onClick = { showClearModelsDialog = true },
                            modifier = Modifier.weight(1f)
                        ) {
                            Text("清理离线包")
                        }
                    }
                }

                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f))

                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(8.dp))
                        .clickable { expandComponents = !expandComponents }
                        .padding(vertical = 4.dp),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text(
                        text = "查看离线组件明细（含可选包）",
                        style = MaterialTheme.typography.labelLarge,
                        color = MaterialTheme.colorScheme.primary
                    )
                    Icon(
                        imageVector = if (expandComponents) Icons.Default.ExpandLess else Icons.Default.ExpandMore,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.primary
                    )
                }

                AnimatedVisibility(visible = expandComponents) {
                    Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        viewModel.modelManager.catalog.forEach { spec ->
                            val st = modelStates[spec.id] ?: ModelDownloadState.NotDownloaded
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.SpaceBetween
                            ) {
                                Column(modifier = Modifier.weight(1f)) {
                                    Text(spec.name, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
                                    Text(
                                        text = "${if (spec.kind.required) "必选" else "可选"} · ~${spec.sizeMb} MB",
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant
                                    )
                                }
                                when (st) {
                                    ModelDownloadState.Ready -> TextButton(onClick = { viewModel.deleteModel(spec) }) {
                                        Text("删除")
                                    }
                                    is ModelDownloadState.Downloading -> Text(
                                        "${(st.progress * 100).toInt()}%",
                                        style = MaterialTheme.typography.labelMedium,
                                        color = MaterialTheme.colorScheme.primary
                                    )
                                    ModelDownloadState.Verifying -> Text("校验中", style = MaterialTheme.typography.labelMedium)
                                    is ModelDownloadState.Error -> TextButton(onClick = { viewModel.downloadModel(spec) }) {
                                        Text("重试", color = MaterialTheme.colorScheme.error)
                                    }
                                    ModelDownloadState.NotDownloaded -> TextButton(onClick = { viewModel.downloadModel(spec) }) {
                                        Text("下载")
                                    }
                                }
                            }
                        }
                    }
                }
            }

            // 分组 3：听译偏好
            SettingsSectionTitle("听译偏好")
            SettingsCard {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text("耳机播报语速", style = MaterialTheme.typography.titleSmall)
                    Text(
                        text = "调节翻译后送入耳机的语音播报快慢，立即生效",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        SpeechSpeed.entries.forEach { spd ->
                            FilterChip(
                                selected = speechSpeed == spd,
                                onClick = { viewModel.setSpeechSpeed(spd) },
                                label = { Text("${spd.label} ${spd.rateLabel}") }
                            )
                        }
                    }
                }

                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f))

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("大号字幕", style = MaterialTheme.typography.titleSmall)
                        Text(
                            text = "放大译文与原文字体，方便远距离快速扫读",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    Switch(
                        checked = largeFont,
                        onCheckedChange = { viewModel.setLargeSubtitleFont(it) }
                    )
                }

                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f))

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("显示翻译耗时（调试）", style = MaterialTheme.typography.titleSmall)
                        Text(
                            text = "开启后在对方气泡右上角显示分阶段耗时（识/译/音）",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    Switch(
                        checked = showLatencyDebug,
                        onCheckedChange = { viewModel.setShowLatencyDebug(it) }
                    )
                }
            }

            // 分组 4：音频与引擎诊断（收纳全部工程信息）
            SettingsSectionTitle("高级与排错")
            SettingsCard {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(10.dp))
                        .clickable(onClick = onOpenDiagnostics)
                        .padding(vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text("音频与引擎诊断", style = MaterialTheme.typography.titleSmall)
                        Text(
                            text = "查看内置麦克风、耳机通道、端侧推理引擎与模拟对话预览",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    Icon(
                        Icons.AutoMirrored.Filled.KeyboardArrowRight,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
            }

            Spacer(Modifier.height(16.dp))
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun VoiceEnrollStandaloneScreen(
    viewModel: InterpreterViewModel,
    onRequestMic: () -> Unit,
    onBack: () -> Unit
) {
    val perm by viewModel.permissionStatus.collectAsState()

    Scaffold(
        containerColor = MaterialTheme.colorScheme.background,
        topBar = {
            TopAppBar(
                title = { Text("录入我的声音", fontWeight = FontWeight.SemiBold) },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "返回")
                    }
                }
            )
        }
    ) { innerPadding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding)
                .padding(horizontal = 24.dp, vertical = 12.dp)
        ) {
            VoiceEnrollContent(
                viewModel = viewModel,
                title = "5 秒声音录入",
                subtitle = "录入后仅保存在本地设备，用于区分你和对方的声音。",
                hasMicPermission = perm.hasMic,
                onRequestMic = onRequestMic,
                onSuccessAutoAdvance = onBack
            )
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun DiagnosticsScreen(
    viewModel: InterpreterViewModel,
    onBack: () -> Unit,
    onPreviewInsertedGoMain: () -> Unit,
    onReopenOnboarding: () -> Unit
) {
    val route by viewModel.routeStatus.collectAsState()
    val perm by viewModel.permissionStatus.collectAsState()
    val requiredReady by viewModel.requiredModelsReady.collectAsState()
    val perfSummary by viewModel.perfSummary.collectAsState()
    val benchmarkState by viewModel.benchmarkState.collectAsState()

    Scaffold(
        containerColor = MaterialTheme.colorScheme.background,
        topBar = {
            TopAppBar(
                title = { Text("音频与引擎诊断", fontWeight = FontWeight.SemiBold) },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "返回")
                    }
                }
            )
        }
    ) { innerPadding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding)
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp)
        ) {
            SettingsSectionTitle("音频通道状态")
            SettingsCard {
                DiagRow("采集输入锁死", route.builtInMicName ?: "未检测到内置麦克风")
                DiagRow(
                    "耳机输出状态",
                    if (route.isHeadphoneConnected)
                        "${route.headphoneTypeLabel ?: "耳机"} (${route.headphoneName ?: "已连接"})"
                    else "未连接（自动切仅字幕模式，防外放）"
                )
                DiagRow("麦克风权限", if (perm.hasMic) "已授权" else "未授权")
                DiagRow("通知权限", if (perm.hasNotification) "已授权" else "未授权")
                DiagRow("蓝牙设备名权限", if (perm.hasBluetoothConnect) "已授权" else "未授权")
            }

            SettingsSectionTitle("端侧推理引擎")
            SettingsCard {
                val soc = viewModel.socProfile
                DiagRow("处理器识别", soc.socName)
                DiagRow(
                    "核心拓扑与调度",
                    "${soc.performanceCores}/${soc.totalCores} 性能核 · 译码 ${soc.llmDecodeThreads}T / 预填 ${soc.llmPrefillThreads}T"
                )
                DiagRow("SIMD 加速后端", soc.simdLabel)
                DiagRow("翻译模型", "chosenecho/Hy-MT3-1.8B-GGUF (IQ2_M, 666 MB)")
                DiagRow("翻译原生库 (llama.cpp)", viewModel.llamaLoadedLibraryName)
                DiagRow("语音引擎 (sherpa-onnx)", if (viewModel.sherpaAarLoaded) "原生 AAR 已加载" else "Stub 调试模式")
                DiagRow("必选离线包", if (requiredReady) "已全部就绪" else "待下载")
            }

            SettingsSectionTitle("一键离线性能测速")
            SettingsCard {
                Text(
                    text = "无需说话、无需连耳机，直接用标准英文测试句跑完 SenseVoice 识别 → CAM++ 声纹 → Hy-MT3 翻译 → MeloTTS 合成全链路，输出本机毫秒级耗时。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
                if (benchmarkState.isRunning) {
                    LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                    Text(
                        text = benchmarkState.statusText,
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.primary
                    )
                }
                benchmarkState.errorMessage?.let { err ->
                    Text(
                        text = err,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error
                    )
                }
                Button(
                    onClick = { viewModel.runOfflineBenchmark() },
                    enabled = !benchmarkState.isRunning && requiredReady,
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Text(if (benchmarkState.isRunning) "测速运行中…" else "运行离线全链路测速")
                }
                benchmarkState.report?.let { rpt ->
                    HorizontalDivider()
                    StageBreakdownBlock(
                        title = "本机离线实测（样音 ${"%.1f".format(rpt.sampleDurationSec)}s）",
                        b = rpt.breakdown,
                        ttsFullSentenceMs = rpt.ttsFullSentenceMs
                    )
                    HorizontalDivider()
                    Text(
                        text = "测速样句：${rpt.sourceText}",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                    Text(
                        text = "实际译文：${rpt.translatedText.ifBlank { "（空）" }}",
                        style = MaterialTheme.typography.bodySmall,
                        fontWeight = FontWeight.Medium
                    )
                }
            }

            SettingsSectionTitle("全链路实时性能统计")
            SettingsCard {
                if (perfSummary.sampleCount == 0) {
                    Text(
                        text = "尚未记录真实听译耗时。开启主屏「开始听译」说几句话后，这里会自动统计每阶段耗时与会话均值。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                } else {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Text(
                            text = "已统计 ${perfSummary.sampleCount} 句（不含本人过滤句）",
                            style = MaterialTheme.typography.labelMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                        TextButton(onClick = { viewModel.resetPerfStats() }) {
                            Text("重置")
                        }
                    }
                    perfSummary.latest?.let { latest ->
                        StageBreakdownBlock(title = "上一句实时拆解", b = latest)
                    }
                    HorizontalDivider()
                    Text(
                        text = "本次会话均值",
                        style = MaterialTheme.typography.labelMedium,
                        fontWeight = FontWeight.SemiBold,
                        color = MaterialTheme.colorScheme.primary
                    )
                    DiagRow("队列等待均值", "${perfSummary.avgQueueWaitMs} ms")
                    DiagRow("ASR / CAM++ 均值", "ASR ${perfSummary.avgAsrMs} ms · 声纹 ${perfSummary.avgSpeakerMs} ms")
                    DiagRow(
                        "Hy-MT3 翻译均值",
                        "${perfSummary.avgTranslateMs} ms" +
                            if (perfSummary.avgTokensPerSec > 0f) " (${"%.1f".format(perfSummary.avgTokensPerSec)} tok/s)" else ""
                    )
                    DiagRow(
                        "TTS 首子句均值",
                        perfSummary.avgTtsFirstClauseMs?.let { "$it ms" } ?: "仅字幕模式未播报"
                    )
                    DiagRow("字幕上屏均值（VAD 后）", "${perfSummary.avgSubtitleTotalMs} ms")
                    perfSummary.avgAudioTtfaMs?.let { ttfa ->
                        DiagRow("耳机首字 TTFA 均值", "$ttfa ms（含 800ms 停顿约 ${ttfa + 800} ms）")
                    }
                }
            }

            SettingsSectionTitle("界面交互验收工具")
            SettingsCard {
                Text(
                    text = "无需下载模型或接入真机麦克风，即可往主屏插入中/英/日双语与本人过滤示例气泡，测试译文排版、轻点重播、长按复制与撤销清空。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
                Button(
                    onClick = {
                        viewModel.insertPreviewConversation()
                        onPreviewInsertedGoMain()
                    },
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Text("插入模拟对话预览并查看主屏")
                }
                FilledTonalButton(
                    onClick = onReopenOnboarding,
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Text("重新体验首次 3 步引导")
                }
            }
        }
    }
}

@Composable
private fun SettingsSectionTitle(text: String) {
    Text(
        text = text,
        style = MaterialTheme.typography.labelLarge,
        color = MaterialTheme.colorScheme.primary,
        modifier = Modifier.padding(start = 6.dp)
    )
}

@Composable
private fun SettingsCard(content: @Composable () -> Unit) {
    Card(
        shape = RoundedCornerShape(18.dp),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow),
        modifier = Modifier.fillMaxWidth()
    ) {
        Column(
            modifier = Modifier.padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            content()
        }
    }
}

@Composable
private fun StageBreakdownBlock(
    title: String,
    b: StageLatencyBreakdown,
    ttsFullSentenceMs: Long? = null
) {
    Text(
        text = title,
        style = MaterialTheme.typography.labelMedium,
        fontWeight = FontWeight.SemiBold,
        color = MaterialTheme.colorScheme.primary
    )
    DiagRow("1. VAD 尾静音判定", "${b.vadTailSilenceMs} ms（固定阈值）")
    if (b.queueWaitMs > 0L) {
        DiagRow("2. 队列排队等待", "${b.queueWaitMs} ms")
    }
    DiagRow(
        "3. ASR / CAM++（并行）",
        "ASR ${b.asrMs} ms · 声纹 ${b.speakerMs} ms（耗时 ${b.parallelVoiceMs} ms）"
    )
    val mtDetail = buildString {
        append("${b.translateMs} ms")
        if (b.translatePrefillMs != null && b.translateDecodeMs != null) {
            append(" (预填 ${b.translatePrefillMs} / 解码 ${b.translateDecodeMs}")
            if (b.translateTokensPerSec != null && b.translateTokensPerSec > 0f) {
                append(" · ${"%.1f".format(b.translateTokensPerSec)} tok/s")
            }
            append(")")
        }
    }
    DiagRow("4. Hy-MT3 离线翻译", mtDetail)
    val ttsText = when {
        b.ttsFirstClauseMs != null && ttsFullSentenceMs != null ->
            "首句 ${b.ttsFirstClauseMs} ms · 整句 $ttsFullSentenceMs ms"
        b.ttsFirstClauseMs != null -> "首子句 ${b.ttsFirstClauseMs} ms"
        else -> "未播报（仅字幕模式）"
    }
    DiagRow("5. MeloTTS 语音合成", ttsText)
    DiagRow("字幕上屏总计（VAD 后）", "${b.totalSubtitleMs} ms")
    b.totalAudioTtfaMs?.let { ttfa ->
        DiagRow("耳机出声 TTFA（VAD 后）", "$ttfa ms")
        DiagRow("端到端体感（含 800ms 停顿）", "${ttfa + b.vadTailSilenceMs} ms")
    }
}

@Composable
private fun DiagRow(label: String, value: String) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.Top
    ) {
        Text(
            text = label,
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant
        )
        Text(
            text = value,
            style = MaterialTheme.typography.bodySmall,
            fontWeight = FontWeight.Medium,
            textAlign = TextAlign.End,
            modifier = Modifier.padding(start = 12.dp)
        )
    }
}
