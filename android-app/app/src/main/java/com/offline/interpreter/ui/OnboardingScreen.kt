package com.offline.interpreter.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Bluetooth
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.CloudDownload
import androidx.compose.material.icons.filled.ExpandLess
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.Notifications
import androidx.compose.material.icons.filled.RecordVoiceOver
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.offline.interpreter.model.ModelDownloadState

@Composable
fun OnboardingScreen(
    viewModel: InterpreterViewModel,
    onRequestAllPermissions: () -> Unit,
    onOpenAppSettings: () -> Unit,
    onFinish: () -> Unit
) {
    var step by rememberSaveable { mutableIntStateOf(0) }
    var permissionRequested by rememberSaveable { mutableStateOf(false) }

    val permState by viewModel.permissionStatus.collectAsState()
    val aggDownload by viewModel.aggregateRequiredDownload.collectAsState()

    // 若 Step 1 授权后已拿到最核心的麦克风权限，自动丝滑进入 Step 2（通知/蓝牙拒绝也分层容错放行）
    LaunchedEffect(permState.hasMic, permissionRequested, step) {
        if (step == 0 && permissionRequested && permState.hasMic) {
            step = 1
        }
    }

    Scaffold(
        containerColor = MaterialTheme.colorScheme.background
    ) { innerPadding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding)
                .padding(horizontal = 24.dp, vertical = 16.dp)
        ) {
            // 顶部步骤条 + 跳过/先逛逛
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    repeat(3) { idx ->
                        val active = idx <= step
                        Box(
                            modifier = Modifier
                                .height(5.dp)
                                .width(if (idx == step) 28.dp else 14.dp)
                                .clip(CircleShape)
                                .background(
                                    if (active) MaterialTheme.colorScheme.primary
                                    else MaterialTheme.colorScheme.outlineVariant
                                )
                        )
                    }
                    Spacer(Modifier.width(6.dp))
                    Text(
                        text = "${step + 1} / 3",
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }

                TextButton(onClick = onFinish) {
                    Text(
                        text = when (step) {
                            0 -> "先逛逛"
                            1 -> "稍后再说"
                            else -> "跳过"
                        }
                    )
                }
            }

            Spacer(Modifier.height(20.dp))

            Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
                when (step) {
                    0 -> OnboardingPermissionsStep(
                        permState = permState,
                        permissionRequested = permissionRequested,
                        onRequest = {
                            permissionRequested = true
                            onRequestAllPermissions()
                        },
                        onOpenSettings = onOpenAppSettings,
                        onNext = { step = 1 }
                    )
                    1 -> OnboardingDownloadStep(
                        viewModel = viewModel,
                        agg = aggDownload,
                        onNext = { step = 2 }
                    )
                    else -> OnboardingVoiceprintStep(
                        viewModel = viewModel,
                        hasMicPermission = permState.hasMic,
                        onRequestMic = onRequestAllPermissions,
                        onDone = onFinish
                    )
                }
            }
        }
    }
}

@Composable
private fun OnboardingPermissionsStep(
    permState: PermissionStatus,
    permissionRequested: Boolean,
    onRequest: () -> Unit,
    onOpenSettings: () -> Unit,
    onNext: () -> Unit
) {
    Column(
        modifier = Modifier.fillMaxSize(),
        verticalArrangement = Arrangement.SpaceBetween
    ) {
        Column(
            modifier = Modifier
                .weight(1f)
                .verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(16.dp)
        ) {
            Text(
                text = "开启离线同传前\n需要几项基础权限",
                style = MaterialTheme.typography.headlineSmall,
                fontWeight = FontWeight.Bold,
                lineHeight = 34.sp
            )
            Text(
                text = "全程本地运算、绝不上传录音。所有权限仅用于收音、息屏控制与显示耳机名称。",
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )

            Spacer(Modifier.height(4.dp))

            PermissionExplainRow(
                icon = Icons.Default.Mic,
                title = "麦克风（必需）",
                desc = "通过手机内置麦克风收音，在本地完成识别与翻译",
                granted = permState.hasMic
            )
            PermissionExplainRow(
                icon = Icons.Default.Notifications,
                title = "通知权限（推荐）",
                desc = "息屏或切后台时保持听译，并在通知栏一键暂停/恢复",
                granted = permState.hasNotification
            )
            PermissionExplainRow(
                icon = Icons.Default.Bluetooth,
                title = "蓝牙设备名称（可选）",
                desc = "识别你连接的蓝牙耳机型号；拒绝仍支持任意耳机播报",
                granted = permState.hasBluetoothConnect
            )

            // 分层容错：仅当麦克风被拒时给出温和引导，不卡死流程
            if (permissionRequested && !permState.hasMic) {
                Surface(
                    shape = RoundedCornerShape(14.dp),
                    color = MaterialTheme.colorScheme.errorContainer.copy(alpha = 0.7f),
                    modifier = Modifier.fillMaxWidth()
                ) {
                    Column(
                        modifier = Modifier.padding(14.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Text(
                            text = "尚未获得麦克风权限，无法开始听译。你可以重新授权，或前往系统设置开启。",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onErrorContainer
                        )
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            OutlinedButton(onClick = onOpenSettings) {
                                Text("去系统设置")
                            }
                            TextButton(onClick = onNext) {
                                Text("先去准备离线包")
                            }
                        }
                    }
                }
            }
        }

        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            if (permState.hasMic) {
                Button(
                    onClick = onNext,
                    modifier = Modifier.fillMaxWidth().height(52.dp),
                    shape = RoundedCornerShape(26.dp)
                ) {
                    Text("下一步", style = MaterialTheme.typography.titleMedium)
                }
            } else {
                Button(
                    onClick = onRequest,
                    modifier = Modifier.fillMaxWidth().height(52.dp),
                    shape = RoundedCornerShape(26.dp)
                ) {
                    Text(
                        if (permissionRequested) "重新授权" else "一键授权并继续",
                        style = MaterialTheme.typography.titleMedium
                    )
                }
            }
        }
    }
}

@Composable
private fun PermissionExplainRow(
    icon: ImageVector,
    title: String,
    desc: String,
    granted: Boolean
) {
    Card(
        shape = RoundedCornerShape(16.dp),
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow),
        modifier = Modifier.fillMaxWidth()
    ) {
        Row(
            modifier = Modifier.padding(16.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(14.dp)
        ) {
            Box(
                modifier = Modifier
                    .size(42.dp)
                    .clip(CircleShape)
                    .background(MaterialTheme.colorScheme.primaryContainer),
                contentAlignment = Alignment.Center
            ) {
                Icon(
                    imageVector = icon,
                    contentDescription = null,
                    tint = MaterialTheme.colorScheme.onPrimaryContainer
                )
            }
            Column(modifier = Modifier.weight(1f)) {
                Text(title, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.SemiBold)
                Spacer(Modifier.height(2.dp))
                Text(desc, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            if (granted) {
                Icon(
                    imageVector = Icons.Default.CheckCircle,
                    contentDescription = "已授权",
                    tint = MaterialTheme.colorScheme.tertiary
                )
            }
        }
    }
}

@Composable
private fun OnboardingDownloadStep(
    viewModel: InterpreterViewModel,
    agg: AggregateDownloadProgress,
    onNext: () -> Unit
) {
    val modelStates by viewModel.modelStates.collectAsState()
    var showDetails by remember { mutableStateOf(false) }
    var showCellularDialog by remember { mutableStateOf(false) }

    if (showCellularDialog) {
        AlertDialog(
            onDismissRequest = { showCellularDialog = false },
            title = { Text("当前非 Wi-Fi 网络") },
            text = { Text("离线听译包共约 ${agg.totalMb} MB，使用移动流量下载可能产生额外费用，确定继续吗？") },
            confirmButton = {
                Button(onClick = {
                    showCellularDialog = false
                    viewModel.downloadAllRequiredModels()
                }) { Text("继续下载") }
            },
            dismissButton = {
                TextButton(onClick = { showCellularDialog = false }) { Text("稍后再下") }
            }
        )
    }

    Column(
        modifier = Modifier.fillMaxSize(),
        verticalArrangement = Arrangement.SpaceBetween
    ) {
        Column(
            modifier = Modifier
                .weight(1f)
                .verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(16.dp)
        ) {
            Text(
                text = "准备离线听译包\n全程断网可用",
                style = MaterialTheme.typography.headlineSmall,
                fontWeight = FontWeight.Bold,
                lineHeight = 34.sp
            )
            Text(
                text = "只需下载一次（约 1.1 GB），下载完成后飞机上、国外无网环境都能秒速同传。",
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )

            Card(
                shape = RoundedCornerShape(18.dp),
                colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow),
                modifier = Modifier.fillMaxWidth()
            ) {
                Column(
                    modifier = Modifier.padding(18.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(12.dp)
                    ) {
                        Box(
                            modifier = Modifier
                                .size(44.dp)
                                .clip(CircleShape)
                                .background(MaterialTheme.colorScheme.primaryContainer),
                            contentAlignment = Alignment.Center
                        ) {
                            Icon(
                                imageVector = if (agg.isAllReady) Icons.Default.CheckCircle else Icons.Default.CloudDownload,
                                contentDescription = null,
                                tint = if (agg.isAllReady) MaterialTheme.colorScheme.tertiary else MaterialTheme.colorScheme.onPrimaryContainer
                            )
                        }
                        Column(modifier = Modifier.weight(1f)) {
                            Text(
                                text = when {
                                    agg.isAllReady -> "离线听译包已就绪"
                                    agg.isDownloading -> "正在准备离线听译包 · ${(agg.progress * 100).toInt()}%"
                                    else -> "核心离线听译包"
                                },
                                style = MaterialTheme.typography.titleMedium,
                                fontWeight = FontWeight.SemiBold
                            )
                            Text(
                                text = "${agg.completedMb} MB / ${agg.totalMb} MB · 支持断点续传",
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                    }

                    if (agg.isDownloading || agg.completedMb > 0) {
                        val animProgress by animateFloatAsState(targetValue = agg.progress, label = "dl")
                        LinearProgressIndicator(
                            progress = { animProgress },
                            modifier = Modifier
                                .fillMaxWidth()
                                .height(8.dp)
                                .clip(CircleShape)
                        )
                    }

                    agg.errorMessage?.let { err ->
                        Text(
                            text = "下载遇到波动：$err（点击下方按钮可断点续传）",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.error
                        )
                    }

                    // 折叠的 5 组件明细（默认隐藏工程名称）
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clip(RoundedCornerShape(10.dp))
                            .clickable { showDetails = !showDetails }
                            .padding(vertical = 6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween
                    ) {
                        Text(
                            text = "查看包含的 5 个离线组件",
                            style = MaterialTheme.typography.labelLarge,
                            color = MaterialTheme.colorScheme.primary
                        )
                        Icon(
                            imageVector = if (showDetails) Icons.Default.ExpandLess else Icons.Default.ExpandMore,
                            contentDescription = null,
                            tint = MaterialTheme.colorScheme.primary
                        )
                    }

                    AnimatedVisibility(visible = showDetails) {
                        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            viewModel.modelManager.catalog.filter { it.kind.required }.forEach { spec ->
                                val st = modelStates[spec.id] ?: ModelDownloadState.NotDownloaded
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.SpaceBetween,
                                    verticalAlignment = Alignment.CenterVertically
                                ) {
                                    Text(
                                        text = "${spec.name} (${spec.sizeMb} MB)",
                                        style = MaterialTheme.typography.bodySmall,
                                        modifier = Modifier.weight(1f)
                                    )
                                    Text(
                                        text = when (st) {
                                            ModelDownloadState.Ready -> "就绪"
                                            is ModelDownloadState.Downloading -> "${(st.progress * 100).toInt()}%"
                                            ModelDownloadState.Verifying -> "校验中"
                                            is ModelDownloadState.Error -> "待重试"
                                            ModelDownloadState.NotDownloaded -> "未下载"
                                        },
                                        style = MaterialTheme.typography.labelSmall,
                                        color = if (st == ModelDownloadState.Ready)
                                            MaterialTheme.colorScheme.tertiary
                                        else MaterialTheme.colorScheme.onSurfaceVariant
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }

        Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
            if (agg.isAllReady) {
                Button(
                    onClick = onNext,
                    modifier = Modifier.fillMaxWidth().height(52.dp),
                    shape = RoundedCornerShape(26.dp)
                ) {
                    Text("继续下一步", style = MaterialTheme.typography.titleMedium)
                }
            } else {
                Button(
                    onClick = {
                        if (viewModel.isMeteredNetwork()) {
                            showCellularDialog = true
                        } else {
                            viewModel.downloadAllRequiredModels()
                        }
                    },
                    enabled = !agg.isDownloading,
                    modifier = Modifier.fillMaxWidth().height(52.dp),
                    shape = RoundedCornerShape(26.dp)
                ) {
                    Text(
                        if (agg.isDownloading) "后台下载中，可继续下一步..." else "立即下载离线包",
                        style = MaterialTheme.typography.titleMedium
                    )
                }
                if (agg.isDownloading) {
                    FilledTonalButton(
                        onClick = onNext,
                        modifier = Modifier.fillMaxWidth().height(48.dp),
                        shape = RoundedCornerShape(24.dp)
                    ) {
                        Text("边下边去录我的声音")
                    }
                }
            }
        }
    }
}

@Composable
private fun OnboardingVoiceprintStep(
    viewModel: InterpreterViewModel,
    hasMicPermission: Boolean,
    onRequestMic: () -> Unit,
    onDone: () -> Unit
) {
    VoiceEnrollContent(
        viewModel = viewModel,
        title = "认识你的声音\n只需朗读 5 秒",
        subtitle = "录入后，你说话时自动跳过翻译，耳机里只播报对方的话。",
        hasMicPermission = hasMicPermission,
        onRequestMic = onRequestMic,
        onSuccessAutoAdvance = onDone
    )
}

@Composable
fun VoiceEnrollContent(
    viewModel: InterpreterViewModel,
    title: String,
    subtitle: String,
    hasMicPermission: Boolean,
    onRequestMic: () -> Unit,
    onSuccessAutoAdvance: () -> Unit
) {
    val enrolling by viewModel.enrolling.collectAsState()
    val progress by viewModel.enrollProgress.collectAsState()
    val level by viewModel.enrollLevel.collectAsState()
    val status by viewModel.enrollStatus.collectAsState()
    val hasError by viewModel.enrollError.collectAsState()
    val hasVoiceprint by viewModel.hasVoiceprint.collectAsState()

    val ringColor = MaterialTheme.colorScheme.primary
    val trackColor = MaterialTheme.colorScheme.outlineVariant

    Column(
        modifier = Modifier.fillMaxSize(),
        verticalArrangement = Arrangement.SpaceBetween,
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        Column(
            modifier = Modifier.fillMaxWidth(),
            verticalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            Text(
                text = title,
                style = MaterialTheme.typography.headlineSmall,
                fontWeight = FontWeight.Bold,
                lineHeight = 34.sp
            )
            Text(
                text = subtitle,
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )

            Spacer(Modifier.height(6.dp))

            // 大字高亮朗读参考句
            Card(
                shape = RoundedCornerShape(18.dp),
                colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow),
                modifier = Modifier.fillMaxWidth()
            ) {
                Column(
                    modifier = Modifier.padding(20.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    Text(
                        text = "请自然朗读下面这句话：",
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.primary
                    )
                    Text(
                        text = "「你好，我正在录入我的声音特征，之后同声传译时，只翻译对方的话给我听。」",
                        style = MaterialTheme.typography.titleMedium,
                        fontWeight = FontWeight.Medium,
                        lineHeight = 28.sp
                    )
                }
            }
        }

        // 中央 5 秒倒计时环 + 实时音量波形
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(16.dp)
        ) {
            // 实时声波条
            Row(
                modifier = Modifier.height(34.dp),
                horizontalArrangement = Arrangement.spacedBy(5.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                val multipliers = listOf(0.45f, 0.75f, 1.0f, 0.85f, 0.6f, 0.95f, 0.7f, 0.45f)
                multipliers.forEach { mul ->
                    val h = if (enrolling) (8f + 26f * (level * mul)).dp else 6.dp
                    Box(
                        modifier = Modifier
                            .width(5.dp)
                            .height(h)
                            .clip(CircleShape)
                            .background(
                                if (enrolling) MaterialTheme.colorScheme.primary
                                else MaterialTheme.colorScheme.outlineVariant
                            )
                    )
                }
            }

            // 5 秒环形倒计时大按钮
            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .size(120.dp)
                    .clip(CircleShape)
                    .clickable(enabled = !enrolling) {
                        if (!hasMicPermission) {
                            onRequestMic()
                        } else {
                            viewModel.enrollVoiceprintFiveSeconds(onSuccess = onSuccessAutoAdvance)
                        }
                    }
            ) {
                val animatedSweep by animateFloatAsState(targetValue = progress * 360f, label = "ring")
                Canvas(modifier = Modifier.fillMaxSize()) {
                    drawArc(
                        color = trackColor,
                        startAngle = -90f,
                        sweepAngle = 360f,
                        useCenter = false,
                        style = Stroke(width = 7.dp.toPx(), cap = StrokeCap.Round)
                    )
                    if (enrolling || progress > 0f) {
                        drawArc(
                            color = ringColor,
                            startAngle = -90f,
                            sweepAngle = animatedSweep,
                            useCenter = false,
                            style = Stroke(width = 7.dp.toPx(), cap = StrokeCap.Round)
                        )
                    }
                }
                Box(
                    modifier = Modifier
                        .size(92.dp)
                        .clip(CircleShape)
                        .background(
                            if (enrolling) MaterialTheme.colorScheme.primaryContainer
                            else MaterialTheme.colorScheme.primary
                        ),
                    contentAlignment = Alignment.Center
                ) {
                    if (enrolling) {
                        val remain = ((1f - progress) * 5f).toInt().coerceAtLeast(1)
                        Text(
                            text = "${remain}s",
                            style = MaterialTheme.typography.headlineMedium,
                            fontWeight = FontWeight.Bold,
                            color = MaterialTheme.colorScheme.onPrimaryContainer
                        )
                    } else {
                        Icon(
                            imageVector = Icons.Default.RecordVoiceOver,
                            contentDescription = "开始录入",
                            tint = MaterialTheme.colorScheme.onPrimary,
                            modifier = Modifier.size(36.dp)
                        )
                    }
                }
            }

            Text(
                text = status,
                style = MaterialTheme.typography.bodyMedium,
                textAlign = TextAlign.Center,
                color = if (hasError) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant
            )
        }

        Column(modifier = Modifier.fillMaxWidth()) {
            if (hasVoiceprint && !enrolling) {
                Button(
                    onClick = onSuccessAutoAdvance,
                    modifier = Modifier.fillMaxWidth().height(50.dp),
                    shape = RoundedCornerShape(25.dp)
                ) {
                    Text("完成并开始使用")
                }
            } else {
                Spacer(Modifier.height(50.dp))
            }
        }
    }
}
