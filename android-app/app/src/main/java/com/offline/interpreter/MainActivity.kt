package com.offline.interpreter

import android.content.Context
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowForward
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.ViewModel
import kotlinx.coroutines.delay

class InterpreterModel : ViewModel() {
    val session = Session()
}

class MainActivity : ComponentActivity() {
    private val model by viewModels<InterpreterModel>()
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        setContent { Interpreter(model.session) }
    }
}

private enum class Panel { Language, Settings, Prepare }

private val day = lightColorScheme(
    background = Color(0xFFFFFEFC), surface = Color(0xFFFFFEFC), onSurface = Color(0xFF191A1B),
    onSurfaceVariant = Color(0xFF707172), primary = Color(0xFFC53B1C),
    primaryContainer = Color(0xFFFFEBE4), surfaceVariant = Color(0xFFF3F3F1),
    outlineVariant = Color(0xFFE7E7E4)
)
private val night = darkColorScheme(
    background = Color(0xFF101112), surface = Color(0xFF171819), onSurface = Color(0xFFF5F4F2),
    onSurfaceVariant = Color(0xFFAAABAE), primary = Color(0xFFFF8668),
    primaryContainer = Color(0xFF442720), surfaceVariant = Color(0xFF232426),
    outlineVariant = Color(0xFF303133)
)
val colors: ColorScheme @Composable get() = MaterialTheme.colorScheme
val signal = Color(0xFFF4502B)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun Interpreter(session: Session, dark: Boolean = isSystemInDarkTheme()) {
    val prefs = LocalContext.current.getSharedPreferences("display", Context.MODE_PRIVATE)
    var target by remember { mutableStateOf(Language.entries.firstOrNull {
        it.name == prefs.getString("language", null)
    } ?: Language.Chinese) }
    var large by remember { mutableStateOf(prefs.getBoolean("large", false)) }
    var bilingual by remember { mutableStateOf(prefs.getBoolean("bilingual", true)) }
    var panel by rememberSaveable { mutableStateOf<Panel?>(null) }
    val start = {
        panel = null
        session.start()
    }
    BackHandler(enabled = session.active && panel == null) { session.end() }
    LaunchedEffect(session.active, session.paused, session.finished, panel) {
        if (panel == null && session.active && !session.paused) {
            while (!session.finished) {
                delay(1000)
                session.tick()
            }
        }
    }
    LaunchedEffect(session.undoToken, session.canUndo) {
        if (session.canUndo) {
            val token = session.undoToken
            delay(3000)
            session.expire(token)
        }
    }
    MaterialTheme(colorScheme = if (dark) night else day) {
        Box(Modifier.fillMaxSize().background(colors.background).safeDrawingPadding(),
            contentAlignment = Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 620.dp).fillMaxSize().padding(horizontal = 20.dp)) {
                LanguageBar(
                    source = if (session.active) "英语" else "自动识别", target = target,
                    changeLanguage = { panel = Panel.Language }, settings = { panel = Panel.Settings }
                )
                if (session.active) {
                    Transcript(session, target, large, bilingual, Modifier.weight(1f))
                    Controls(session, bilingual) {
                        bilingual = !bilingual
                        prefs.edit().putBoolean("bilingual", bilingual).apply()
                    }
                } else {
                    Welcome(start) { panel = Panel.Prepare }
                }
            }
        }
        if (panel != null) {
            ModalBottomSheet(onDismissRequest = { panel = null }, containerColor = colors.surface,
                sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
                Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState())
                    .padding(start = 24.dp, end = 24.dp, bottom = 28.dp)) {
                    when (panel) {
                        Panel.Language -> {
                            Heading("翻译为")
                            Language.entries.forEach { language ->
                                Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp))
                                    .background(if (target == language) colors.primaryContainer else Color.Transparent)
                                    .clickable {
                                        target = language
                                        prefs.edit().putString("language", language.name).apply()
                                        panel = null
                                    }.padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
                                    Text(language.label, color = colors.onSurface, fontWeight = FontWeight.Medium)
                                    Text(language.nativeName, Modifier.padding(start = 12.dp).weight(1f),
                                        color = colors.onSurfaceVariant, fontSize = 14.sp)
                                    if (language == target) Icon(Icons.Rounded.CheckCircle, "已选中", tint = colors.primary)
                                }
                            }
                        }
                        Panel.Settings -> {
                            Heading("听译设置")
                            Preference("双语字幕", "在译文下方保留原文", bilingual) {
                                bilingual = it
                                prefs.edit().putBoolean("bilingual", it).apply()
                            }
                            Preference("大号字幕", "放大译文和原文", large) {
                                large = it
                                prefs.edit().putBoolean("large", it).apply()
                            }
                            HorizontalDivider(Modifier.padding(vertical = 16.dp), color = colors.outlineVariant)
                            Text("示例对话仅使用本地文本，不录音、不保存会话。", color = colors.onSurfaceVariant,
                                fontSize = 14.sp, lineHeight = 22.sp)
                            TextButton(onClick = start) { Text(if (session.active) "重新体验示例对话" else "体验示例对话") }
                        }
                        Panel.Prepare -> {
                            Heading("实时听译尚未接入")
                            Text("当前是 Android 前端预览版。可以先体验机场问路的双语字幕，切换目标语言或调整字号。示例不会使用麦克风。",
                                color = colors.onSurfaceVariant, lineHeight = 24.sp)
                            Spacer(Modifier.height(24.dp))
                            MainButton("体验示例对话", start) { Icon(Icons.Rounded.PlayArrow, null) }
                        }
                        null -> Unit
                    }
                }
            }
        }
    }
}

@Composable
private fun Heading(text: String) {
    Text(text, Modifier.padding(bottom = 18.dp), fontWeight = FontWeight.Bold,
        fontSize = 22.sp, color = colors.onSurface)
}

@Composable
private fun Preference(title: String, detail: String, enabled: Boolean, change: (Boolean) -> Unit) {
    Row(Modifier.fillMaxWidth().padding(vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text(title, color = colors.onSurface, fontWeight = FontWeight.Medium)
            Text(detail, fontSize = 13.sp, color = colors.onSurfaceVariant)
        }
        Switch(checked = enabled, onCheckedChange = change)
    }
}

@Composable
private fun LanguageBar(source: String, target: Language, changeLanguage: () -> Unit, settings: () -> Unit) {
    Row(Modifier.fillMaxWidth().height(80.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween) {
        Row(Modifier.weight(1f, fill = false).clip(CircleShape).clickable(onClick = changeLanguage)
            .heightIn(min = 48.dp).padding(horizontal = 4.dp),
            verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            Text(source, fontSize = 18.sp, color = colors.onSurfaceVariant)
            Icon(Icons.AutoMirrored.Rounded.ArrowForward, "译为", Modifier.size(18.dp), tint = colors.onSurfaceVariant)
            Text(target.label, fontWeight = FontWeight.Bold, fontSize = 18.sp, color = colors.onSurface)
            Icon(Icons.Rounded.KeyboardArrowDown, "选择语言", Modifier.size(19.dp), tint = colors.onSurface)
        }
        IconButton(onClick = settings, modifier = Modifier.background(colors.surfaceVariant, CircleShape)) {
            Icon(Icons.Outlined.Settings, "设置", tint = colors.onSurface, modifier = Modifier.size(22.dp))
        }
    }
}

@Composable
private fun ColumnScope.Welcome(start: () -> Unit, prepare: () -> Unit) {
    Column(Modifier.weight(1f).fillMaxWidth().verticalScroll(rememberScrollState()),
        horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.Center) {
        Box(Modifier.widthIn(max = 410.dp)) { VoiceArt() }
        Spacer(Modifier.height(20.dp))
        Text("离线同传", color = colors.onSurface, fontWeight = FontWeight.Bold, fontSize = 34.sp,
            letterSpacing = 1.sp)
        Text("本地预览 · 无需麦克风", Modifier.padding(top = 10.dp), color = colors.onSurfaceVariant, fontSize = 15.sp)
        Surface(onClick = start, shape = CircleShape, color = colors.surfaceVariant,
            modifier = Modifier.padding(top = 26.dp)) {
            Row(Modifier.heightIn(min = 48.dp).padding(horizontal = 19.dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                Icon(Icons.Rounded.PlayArrow, null, Modifier.size(20.dp), tint = signal)
                Text("体验示例对话", fontSize = 15.sp, color = colors.onSurface, fontWeight = FontWeight.Medium)
            }
        }
        Spacer(Modifier.height(24.dp))
    }
    Column(Modifier.align(Alignment.CenterHorizontally).padding(bottom = 32.dp)
        .clip(RoundedCornerShape(55.dp)).clickable(onClick = prepare).padding(8.dp),
        horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.size(94.dp).border(1.5.dp, signal.copy(.35f), CircleShape)
            .padding(7.dp).background(signal, CircleShape), contentAlignment = Alignment.Center) {
            Mic(Color.White)
        }
        Text("开始听译", Modifier.padding(top = 12.dp), fontSize = 15.sp,
            fontWeight = FontWeight.Medium, color = colors.onSurface)
    }
}

@Composable
fun MainButton(label: String, action: () -> Unit, icon: @Composable () -> Unit) {
    Button(onClick = action, modifier = Modifier.fillMaxWidth().height(58.dp),
        colors = ButtonDefaults.buttonColors(colors.onSurface, colors.background), contentPadding = PaddingValues(8.dp)) {
        icon()
        Text(label, Modifier.padding(start = 9.dp), fontWeight = FontWeight.Bold, fontSize = 17.sp, maxLines = 1)
    }
}
