package com.offline.interpreter.ui

import android.Manifest
import android.app.Application
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.os.Build
import androidx.core.content.ContextCompat
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.offline.interpreter.ai.ClauseSplitter
import com.offline.interpreter.ai.AsrEngine
import com.offline.interpreter.ai.EnergyFallbackVadEngine
import com.offline.interpreter.ai.EngineFactory
import com.offline.interpreter.ai.HyMtJniTranslator
import com.offline.interpreter.ai.InterpretationPipeline
import com.offline.interpreter.ai.SpeakerEmbeddingEngine
import com.offline.interpreter.ai.StubAsrEngine
import com.offline.interpreter.ai.StubSpeakerEngine
import com.offline.interpreter.ai.StubTtsEngine
import com.offline.interpreter.ai.TranslatorEngine
import com.offline.interpreter.ai.TtsEngine
import com.offline.interpreter.ai.VadEngine
import com.offline.interpreter.ai.VoiceprintStore
import com.offline.interpreter.audio.AudioCaptureEngine
import com.offline.interpreter.audio.AudioRouteManager
import com.offline.interpreter.download.ModelManager
import com.offline.interpreter.model.BenchmarkReport
import com.offline.interpreter.model.Language
import com.offline.interpreter.model.ModelDownloadState
import com.offline.interpreter.model.OfflineModelSpec
import com.offline.interpreter.model.SensitivityLevel
import com.offline.interpreter.model.SpeechSpeed
import com.offline.interpreter.model.StageLatencyBreakdown
import com.offline.interpreter.model.SubtitleItem
import com.offline.interpreter.service.TranslationForegroundService
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.take
import kotlinx.coroutines.launch
import kotlin.math.sqrt

data class PermissionStatus(
    val hasMic: Boolean,
    val hasNotification: Boolean,
    val hasBluetoothConnect: Boolean
)

data class AggregateDownloadProgress(
    val completedMb: Int,
    val totalMb: Int,
    val progress: Float,
    val isDownloading: Boolean,
    val isAllReady: Boolean,
    val errorMessage: String?
)

data class BenchmarkUiState(
    val isRunning: Boolean = false,
    val statusText: String = "",
    val report: BenchmarkReport? = null,
    val errorMessage: String? = null
)

class InterpreterViewModel(application: Application) : AndroidViewModel(application) {

    companion object {
        private const val PREFS_NAME = "offline_interpreter_ui_prefs"
        private const val KEY_ONBOARDING_DONE = "onboarding_done"
        private const val KEY_LARGE_FONT = "large_subtitle_font"
        private const val KEY_SHOW_LATENCY_DEBUG = "show_latency_debug"
        private const val KEY_SPEECH_SPEED = "tts_speech_speed"
        private const val KEY_MULTI_SPEAKER = "multi_speaker_enabled"
        private const val ENROLL_MIN_RMS = 0.008f
    }

    private val prefs = application.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    val routeManager = AudioRouteManager(application)
    val modelManager = ModelManager(application)
    private val voiceprintStore = VoiceprintStore(application)
    private val captureEngine = AudioCaptureEngine(routeManager)

    private var vadEngine: VadEngine = EnergyFallbackVadEngine()
    private var asrEngine: AsrEngine = StubAsrEngine()
    private var speakerEngine: SpeakerEmbeddingEngine = StubSpeakerEngine()
    private var translatorEngine: TranslatorEngine = EngineFactory.createTranslator(modelManager)
    private var ttsEngine: TtsEngine = StubTtsEngine()

    private val _enginesReady = MutableStateFlow(false)
    val enginesReady: StateFlow<Boolean> = _enginesReady.asStateFlow()

    val llamaNativeLoaded: Boolean
        get() = HyMtJniTranslator.isNativeLibraryLoaded

    val llamaLoadedLibraryName: String
        get() = HyMtJniTranslator.loadedLibraryName?.let { "lib${it}.so" } ?: "未打包（Stub 模式）"

    val socProfile
        get() = com.offline.interpreter.ai.SoCOptimizer.currentProfile

    // 先声明所有 StateFlow，确保 buildPipeline() 初始化时安全读取
    private val _onboardingCompleted = MutableStateFlow(prefs.getBoolean(KEY_ONBOARDING_DONE, false))
    val onboardingCompleted: StateFlow<Boolean> = _onboardingCompleted.asStateFlow()

    private val _targetLang = MutableStateFlow(Language.ZH)
    val targetLang: StateFlow<Language> = _targetLang.asStateFlow()

    private val _hasVoiceprint = MutableStateFlow(voiceprintStore.hasVoiceprint())
    val hasVoiceprint: StateFlow<Boolean> = _hasVoiceprint.asStateFlow()

    private val _voiceprintEnabled = MutableStateFlow(true)
    val voiceprintEnabled: StateFlow<Boolean> = _voiceprintEnabled.asStateFlow()

    private val _multiSpeakerEnabled = MutableStateFlow(prefs.getBoolean(KEY_MULTI_SPEAKER, true))
    val multiSpeakerEnabled: StateFlow<Boolean> = _multiSpeakerEnabled.asStateFlow()

    private val _sensitivity = MutableStateFlow(SensitivityLevel.STANDARD)
    val sensitivity: StateFlow<SensitivityLevel> = _sensitivity.asStateFlow()

    private val _isMuted = MutableStateFlow(false)
    val isMuted: StateFlow<Boolean> = _isMuted.asStateFlow()

    private val _isPaused = MutableStateFlow(false)
    val isPaused: StateFlow<Boolean> = _isPaused.asStateFlow()

    private val _largeSubtitleFont = MutableStateFlow(prefs.getBoolean(KEY_LARGE_FONT, false))
    val largeSubtitleFont: StateFlow<Boolean> = _largeSubtitleFont.asStateFlow()

    private val _showLatencyDebug = MutableStateFlow(prefs.getBoolean(KEY_SHOW_LATENCY_DEBUG, false))
    val showLatencyDebug: StateFlow<Boolean> = _showLatencyDebug.asStateFlow()

    private val _speechSpeed = MutableStateFlow(SpeechSpeed.fromName(prefs.getString(KEY_SPEECH_SPEED, null)))
    val speechSpeed: StateFlow<SpeechSpeed> = _speechSpeed.asStateFlow()

    private val _enrolling = MutableStateFlow(false)
    val enrolling: StateFlow<Boolean> = _enrolling.asStateFlow()

    private val _enrollProgress = MutableStateFlow(0f)
    val enrollProgress: StateFlow<Float> = _enrollProgress.asStateFlow()

    private val _enrollLevel = MutableStateFlow(0f)
    val enrollLevel: StateFlow<Float> = _enrollLevel.asStateFlow()

    private val _enrollStatus = MutableStateFlow("点击下方按钮，用正常语速朗读 5 秒")
    val enrollStatus: StateFlow<String> = _enrollStatus.asStateFlow()

    private val _enrollError = MutableStateFlow(false)
    val enrollError: StateFlow<Boolean> = _enrollError.asStateFlow()

    private val _headphoneDisconnectedNotice = MutableStateFlow(false)
    val headphoneDisconnectedNotice: StateFlow<Boolean> = _headphoneDisconnectedNotice.asStateFlow()

    private val _permissionStatus = MutableStateFlow(queryPermissionStatus())
    val permissionStatus: StateFlow<PermissionStatus> = _permissionStatus.asStateFlow()

    private var lastClearedSnapshot: InterpretationPipeline.SessionClearSnapshot? = null
    private var wasHeadphoneConnected: Boolean = routeManager.routeStatus.value.isHeadphoneConnected

    private val pipeline = buildPipeline()

    val subtitles = pipeline.subtitles
    val speakerProfiles = pipeline.speakerProfiles
    val perfSummary = pipeline.perfSummary
    val isRunning = pipeline.isRunning

    private val _benchmarkState = MutableStateFlow(BenchmarkUiState())
    val benchmarkState: StateFlow<BenchmarkUiState> = _benchmarkState.asStateFlow()
    val isThermalDegraded = pipeline.isThermalDegraded
    val backpressureWarning = pipeline.backpressureWarning
    val routeStatus = routeManager.routeStatus
    val modelStates = modelManager.states

    val requiredModelsReady: StateFlow<Boolean> = modelManager.states
        .map { modelManager.areRequiredModelsReady() }
        .stateIn(viewModelScope, SharingStarted.Eagerly, modelManager.areRequiredModelsReady())

    val aggregateRequiredDownload: StateFlow<AggregateDownloadProgress> = modelManager.states
        .map { states -> computeAggregateProgress(states) }
        .stateIn(
            viewModelScope,
            SharingStarted.Eagerly,
            computeAggregateProgress(modelManager.states.value)
        )

    val sherpaAarLoaded: Boolean = EngineFactory.hasSherpaOnnxAar()

    init {
        routeManager.startMonitoring()

        // 后台异步装载已下载的原生端侧引擎，避免阻塞首屏冷启动
        if (modelManager.areRequiredModelsReady()) {
            reloadEnginesAfterDownload()
        }

        // 监听耳机插拔：听译中断开立即触发温和提示，重新连上自动消除
        viewModelScope.launch {
            routeStatus.collect { status ->
                if (wasHeadphoneConnected && !status.isHeadphoneConnected && isRunning.value) {
                    _headphoneDisconnectedNotice.value = true
                } else if (status.isHeadphoneConnected) {
                    _headphoneDisconnectedNotice.value = false
                }
                wasHeadphoneConnected = status.isHeadphoneConnected
                if (isRunning.value || _isPaused.value) {
                    pushNotificationStatus()
                }
            }
        }

        // 监听通知栏盲操按钮（暂停 / 恢复 / 停止）
        viewModelScope.launch {
            TranslationForegroundService.controlEvents.collect { action ->
                when (action) {
                    TranslationForegroundService.ControlAction.PAUSE -> pauseFromNotification()
                    TranslationForegroundService.ControlAction.RESUME -> resumeFromNotification()
                    TranslationForegroundService.ControlAction.STOP -> stopSession(fromService = true)
                }
            }
        }
    }

    private fun buildPipeline(): InterpretationPipeline =
        InterpretationPipeline(
            context = getApplication(),
            routeManager = routeManager,
            captureEngine = captureEngine,
            vadEngine = vadEngine,
            asrEngine = asrEngine,
            speakerEngine = speakerEngine,
            translatorEngine = translatorEngine,
            ttsEngine = ttsEngine
        ).also {
            it.targetLang = _targetLang.value
            it.voiceprintEnabled = _voiceprintEnabled.value
            it.multiSpeakerEnabled = _multiSpeakerEnabled.value && _hasVoiceprint.value && _voiceprintEnabled.value
            it.sensitivity = _sensitivity.value
            it.userVoiceprint = voiceprintStore.load()
            it.isMuted = _isMuted.value
            it.speechSpeed = _speechSpeed.value.rate
        }

    fun refreshPermissions() {
        _permissionStatus.value = queryPermissionStatus()
        routeManager.refreshStatus()
    }

    private fun queryPermissionStatus(): PermissionStatus {
        val ctx = getApplication<Application>()
        val mic = ContextCompat.checkSelfPermission(ctx, Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED
        val notif = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ContextCompat.checkSelfPermission(ctx, Manifest.permission.POST_NOTIFICATIONS) ==
                PackageManager.PERMISSION_GRANTED
        } else true
        val bt = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            ContextCompat.checkSelfPermission(ctx, Manifest.permission.BLUETOOTH_CONNECT) ==
                PackageManager.PERMISSION_GRANTED
        } else true
        return PermissionStatus(hasMic = mic, hasNotification = notif, hasBluetoothConnect = bt)
    }

    fun completeOnboarding() {
        prefs.edit().putBoolean(KEY_ONBOARDING_DONE, true).apply()
        _onboardingCompleted.value = true
    }

    fun reopenOnboarding() {
        prefs.edit().putBoolean(KEY_ONBOARDING_DONE, false).apply()
        _onboardingCompleted.value = false
    }

    fun selectTargetLanguage(lang: Language) {
        _targetLang.value = lang
        pipeline.targetLang = lang
        if (isRunning.value || _isPaused.value) {
            pushNotificationStatus()
        }
    }

    fun setVoiceprintEnabled(enabled: Boolean) {
        _voiceprintEnabled.value = enabled
        pipeline.voiceprintEnabled = enabled
        syncMultiSpeakerFlag()
    }

    fun setMultiSpeakerEnabled(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_MULTI_SPEAKER, enabled).apply()
        _multiSpeakerEnabled.value = enabled
        syncMultiSpeakerFlag()
    }

    private fun syncMultiSpeakerFlag() {
        pipeline.multiSpeakerEnabled =
            _multiSpeakerEnabled.value && _hasVoiceprint.value && _voiceprintEnabled.value
    }

    fun renameSpeaker(speakerId: String, newName: String) {
        pipeline.renameSpeaker(speakerId, newName)
    }

    fun mergeSpeaker(fromId: String, intoId: String): Boolean =
        pipeline.mergeSpeaker(fromId, intoId)

    fun setSensitivity(level: SensitivityLevel) {
        _sensitivity.value = level
        pipeline.sensitivity = level
    }

    fun setLargeSubtitleFont(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_LARGE_FONT, enabled).apply()
        _largeSubtitleFont.value = enabled
    }

    fun setShowLatencyDebug(enabled: Boolean) {
        prefs.edit().putBoolean(KEY_SHOW_LATENCY_DEBUG, enabled).apply()
        _showLatencyDebug.value = enabled
    }

    fun setSpeechSpeed(speed: SpeechSpeed) {
        prefs.edit().putString(KEY_SPEECH_SPEED, speed.name).apply()
        _speechSpeed.value = speed
        pipeline.speechSpeed = speed.rate
    }

    fun toggleMute(): Boolean {
        val next = !_isMuted.value
        _isMuted.value = next
        pipeline.isMuted = next
        if (isRunning.value || _isPaused.value) {
            pushNotificationStatus()
        }
        return next
    }

    fun startInterpretation() {
        if (isRunning.value) return
        _isPaused.value = false
        _headphoneDisconnectedNotice.value = false
        val ctx = getApplication<Application>()
        ContextCompat.startForegroundService(
            ctx,
            Intent(ctx, TranslationForegroundService::class.java).apply {
                action = TranslationForegroundService.ACTION_START
                putExtra(TranslationForegroundService.EXTRA_TARGET_LANG, _targetLang.value.displayName)
                putExtra(TranslationForegroundService.EXTRA_OUTPUT_MODE, currentOutputModeLabel())
                putExtra(TranslationForegroundService.EXTRA_IS_PAUSED, false)
            }
        )
        pipeline.start(viewModelScope)
    }

    fun stopSession(fromService: Boolean = false) {
        pipeline.stop()
        _isPaused.value = false
        _headphoneDisconnectedNotice.value = false
        if (!fromService) {
            val ctx = getApplication<Application>()
            ctx.startService(
                Intent(ctx, TranslationForegroundService::class.java).apply {
                    action = TranslationForegroundService.ACTION_STOP
                }
            )
        }
    }

    private fun pauseFromNotification() {
        if (!isRunning.value) return
        pipeline.stop()
        _isPaused.value = true
    }

    private fun resumeFromNotification() {
        if (isRunning.value) return
        if (!requiredModelsReady.value || !queryPermissionStatus().hasMic) return
        _isPaused.value = false
        pipeline.start(viewModelScope)
        pushNotificationStatus()
    }

    private fun pushNotificationStatus() {
        val ctx = getApplication<Application>()
        ctx.startService(
            Intent(ctx, TranslationForegroundService::class.java).apply {
                action = TranslationForegroundService.ACTION_UPDATE
                putExtra(TranslationForegroundService.EXTRA_TARGET_LANG, _targetLang.value.displayName)
                putExtra(TranslationForegroundService.EXTRA_OUTPUT_MODE, currentOutputModeLabel())
                putExtra(TranslationForegroundService.EXTRA_IS_PAUSED, _isPaused.value)
            }
        )
    }

    private fun currentOutputModeLabel(): String {
        val route = routeStatus.value
        return when {
            _isMuted.value -> "已静音 · 仅看字幕"
            route.isHeadphoneConnected -> route.headphoneName?.takeIf { it.isNotBlank() }
                ?: route.headphoneTypeLabel ?: "耳机播报"
            else -> "未连耳机 · 仅看字幕"
        }
    }

    fun replaySubtitle(item: SubtitleItem): Boolean {
        val text = item.translatedText ?: return false
        return pipeline.replayText(viewModelScope, text, _targetLang.value)
    }

    fun clearSubtitlesWithUndo(): Boolean {
        val previous = pipeline.clearSubtitles()
        if (previous.subtitles.isEmpty()) return false
        lastClearedSnapshot = previous
        return true
    }

    fun undoClearSubtitles() {
        lastClearedSnapshot?.let { snap ->
            pipeline.restoreSubtitles(snap)
            lastClearedSnapshot = null
        }
    }

    fun insertPreviewConversation() {
        pipeline.injectPreviewSubtitles()
    }

    fun enrollVoiceprintFiveSeconds(onSuccess: () -> Unit = {}) {
        if (_enrolling.value) return
        _enrolling.value = true
        _enrollError.value = false
        _enrollProgress.value = 0f
        _enrollLevel.value = 0f
        _enrollStatus.value = "正在采集你的声音，请保持正常语速..."

        viewModelScope.launch(Dispatchers.IO) {
            try {
                val framesNeeded = (16000 * 5) / 512
                val samples = ArrayList<Float>(16000 * 5)
                var frameCount = 0
                var peakRms = 0f

                captureEngine.captureFrames().take(framesNeeded).collect { frame ->
                    frameCount++
                    var sumSq = 0.0
                    for (v in frame) {
                        samples.add(v)
                        sumSq += v * v
                    }
                    val rms = sqrt((sumSq / frame.size.coerceAtLeast(1)).toFloat())
                    if (rms > peakRms) peakRms = rms
                    _enrollLevel.value = (rms * 14f).coerceIn(0.08f, 1f)
                    _enrollProgress.value = (frameCount.toFloat() / framesNeeded).coerceIn(0f, 1f)
                }

                if (peakRms < ENROLL_MIN_RMS) {
                    _enrollError.value = true
                    _enrollStatus.value = "没听清你的声音，请靠近手机麦克风再试一次"
                    return@launch
                }

                val emb = speakerEngine.extract(samples.toFloatArray(), 16000)
                if (emb != null) {
                    voiceprintStore.save(emb)
                    pipeline.userVoiceprint = emb
                    _hasVoiceprint.value = true
                    syncMultiSpeakerFlag()
                    _enrollError.value = false
                    _enrollStatus.value = "声音录入完成（仅保存加密声纹特征，不保留录音）"
                    launch(Dispatchers.Main) { onSuccess() }
                } else {
                    _enrollError.value = true
                    _enrollStatus.value = "有效人声不足，请靠近手机麦克风重试"
                }
            } catch (e: Exception) {
                _enrollError.value = true
                _enrollStatus.value = "未能启动麦克风：${e.message ?: "请检查麦克风权限"}"
            } finally {
                _enrolling.value = false
                _enrollLevel.value = 0f
            }
        }
    }

    fun clearVoiceprint() {
        voiceprintStore.clear()
        pipeline.userVoiceprint = null
        _hasVoiceprint.value = false
        syncMultiSpeakerFlag()
        _enrollError.value = false
        _enrollProgress.value = 0f
        _enrollStatus.value = "已清除我的声音（当前自动按目标语种过滤）"
    }

    fun isMeteredNetwork(): Boolean {
        val cm = getApplication<Application>().getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        return cm.isActiveNetworkMetered
    }

    fun downloadModel(spec: OfflineModelSpec) {
        viewModelScope.launch {
            modelManager.downloadModel(spec)
            if (modelManager.states.value[spec.id] == ModelDownloadState.Ready) {
                reloadEnginesAfterDownload()
            }
        }
    }

    fun downloadAllRequiredModels() {
        viewModelScope.launch {
            modelManager.catalog.filter { it.kind.required }.forEach { spec ->
                if (modelManager.states.value[spec.id] != ModelDownloadState.Ready) {
                    modelManager.downloadModel(spec)
                }
            }
            if (modelManager.areRequiredModelsReady()) {
                reloadEnginesAfterDownload()
            }
        }
    }

    fun deleteModel(spec: OfflineModelSpec) {
        modelManager.deleteModel(spec)
    }

    fun deleteAllModels() {
        if (isRunning.value) stopSession()
        modelManager.catalog.forEach { modelManager.deleteModel(it) }
    }

    fun totalInstalledSizeMb(): Int {
        val states = modelManager.states.value
        return modelManager.catalog.sumOf { spec ->
            if (states[spec.id] == ModelDownloadState.Ready) spec.sizeMb else 0
        }
    }

    private fun computeAggregateProgress(states: Map<String, ModelDownloadState>): AggregateDownloadProgress {
        val required = modelManager.catalog.filter { it.kind.required }
        val totalMb = required.sumOf { it.sizeMb }.coerceAtLeast(1)
        var completedMbFloat = 0f
        var anyDownloading = false
        var firstError: String? = null

        for (spec in required) {
            when (val st = states[spec.id] ?: ModelDownloadState.NotDownloaded) {
                ModelDownloadState.Ready -> completedMbFloat += spec.sizeMb
                is ModelDownloadState.Downloading -> {
                    anyDownloading = true
                    completedMbFloat += spec.sizeMb * st.progress.coerceIn(0f, 1f)
                }
                ModelDownloadState.Verifying -> {
                    anyDownloading = true
                    completedMbFloat += spec.sizeMb * 0.98f
                }
                is ModelDownloadState.Error -> {
                    if (firstError == null) firstError = st.message
                }
                ModelDownloadState.NotDownloaded -> Unit
            }
        }
        val ready = required.all { states[it.id] == ModelDownloadState.Ready }
        return AggregateDownloadProgress(
            completedMb = completedMbFloat.toInt().coerceAtMost(totalMb),
            totalMb = totalMb,
            progress = (completedMbFloat / totalMb).coerceIn(0f, 1f),
            isDownloading = anyDownloading,
            isAllReady = ready,
            errorMessage = firstError
        )
    }

    fun resetPerfStats() {
        pipeline.resetPerfStats()
    }

    /**
     * 一键离线全链路性能测速（无需麦克风、无需连耳机）：
     * 用 MeloTTS 合成标准英文人声并重采样到 16kHz -> 实测 SenseVoice ASR -> CAM++ 声纹 -> Hy-MT3 翻译 -> MeloTTS 中文首字/整句合成。
     */
    fun runOfflineBenchmark() {
        if (_benchmarkState.value.isRunning) return
        if (isRunning.value) {
            _benchmarkState.value = BenchmarkUiState(errorMessage = "请先停止主屏实时听译后再运行测速")
            return
        }
        if (!modelManager.areRequiredModelsReady()) {
            _benchmarkState.value = BenchmarkUiState(errorMessage = "请先下载完整离线听译包后再测速")
            return
        }
        viewModelScope.launch(Dispatchers.IO) {
            try {
                if (!_enginesReady.value) {
                    _benchmarkState.value = BenchmarkUiState(isRunning = true, statusText = "正在预热 5 大端侧引擎…")
                    loadRealEnginesBlocking()
                }

                val sampleEn = "Could we reschedule tomorrow's product review meeting to three o'clock in the afternoon?"

                _benchmarkState.value = BenchmarkUiState(isRunning = true, statusText = "1/4 准备标准测试人声波形…")
                val synthesizedEn = runCatching {
                    ttsEngine.synthesize(
                        text = "Hello, can we schedule a product review meeting tomorrow afternoon?",
                        targetLang = Language.EN,
                        preferFallback = false
                    )
                }.getOrNull()

                val pcm16k = if (synthesizedEn != null && synthesizedEn.samples.isNotEmpty()) {
                    resampleLinear(synthesizedEn.samples, synthesizedEn.sampleRate, 16000)
                } else {
                    // 兜底：2.5 秒 16kHz 合成波形，确保 ASR/CAM++ 始终可执行推理计时
                    FloatArray(16000 * 5 / 2) { i ->
                        (0.15 * kotlin.math.sin(2.0 * kotlin.math.PI * 220.0 * i / 16000.0)).toFloat()
                    }
                }
                val durationSec = pcm16k.size / 16000f

                _benchmarkState.value = BenchmarkUiState(isRunning = true, statusText = "2/4 测速 SenseVoice ASR + CAM++ 声纹…")
                val tAsr0 = System.currentTimeMillis()
                val asrRes = asrEngine.recognize(pcm16k, 16000)
                val asrMs = System.currentTimeMillis() - tAsr0

                val tSpk0 = System.currentTimeMillis()
                speakerEngine.extract(pcm16k, 16000)
                val speakerMs = System.currentTimeMillis() - tSpk0
                val parallelVoiceMs = maxOf(asrMs, speakerMs)

                _benchmarkState.value = BenchmarkUiState(isRunning = true, statusText = "3/4 测速 Hy-MT3-1.8B 离线翻译…")
                translatorEngine.clearContext()
                val tMt0 = System.currentTimeMillis()
                val translated = translatorEngine.translate(sampleEn, Language.ZH)
                val translateMs = System.currentTimeMillis() - tMt0
                val mtStats = translatorEngine.lastTranslationStats
                translatorEngine.clearContext()

                _benchmarkState.value = BenchmarkUiState(isRunning = true, statusText = "4/4 测速 MeloTTS 首子句与整句合成…")
                val ttsInput = translated.ifBlank { "我们可以把明天的产品评审会改到下午三点吗？" }
                val clauses = ClauseSplitter.splitForStreaming(ttsInput).ifEmpty { listOf(ttsInput) }
                var ttsFirstMs = 0L
                val tTtsAll0 = System.currentTimeMillis()
                clauses.forEachIndexed { idx, clause ->
                    val tc0 = System.currentTimeMillis()
                    ttsEngine.synthesize(clause, Language.ZH, preferFallback = false, speed = _speechSpeed.value.rate)
                    val tc = System.currentTimeMillis() - tc0
                    if (idx == 0) ttsFirstMs = tc
                }
                val ttsFullMs = System.currentTimeMillis() - tTtsAll0

                val totalSubtitleMs = parallelVoiceMs + translateMs
                val totalAudioTtfaMs = totalSubtitleMs + ttsFirstMs
                val breakdown = StageLatencyBreakdown(
                    vadTailSilenceMs = InterpretationPipeline.VAD_TAIL_SILENCE_MS,
                    queueWaitMs = 0L,
                    asrMs = asrMs,
                    speakerMs = speakerMs,
                    parallelVoiceMs = parallelVoiceMs,
                    translateMs = translateMs,
                    translatePrefillMs = mtStats?.prefillMs,
                    translateDecodeMs = mtStats?.decodeMs,
                    translateGenTokens = mtStats?.genTokens,
                    translateTokensPerSec = mtStats?.tokensPerSec,
                    ttsFirstClauseMs = ttsFirstMs,
                    totalSubtitleMs = totalSubtitleMs,
                    totalAudioTtfaMs = totalAudioTtfaMs
                )

                val report = BenchmarkReport(
                    runAtMs = System.currentTimeMillis(),
                    sampleDurationSec = durationSec,
                    asrRecognizedPreview = asrRes.text.ifBlank { "（纯波形耗时测试）" },
                    sourceText = sampleEn,
                    translatedText = translated,
                    breakdown = breakdown,
                    ttsFullSentenceMs = ttsFullMs
                )
                android.util.Log.i(
                    "PerfBenchmark",
                    "DONE soc=${socProfile.socName} lib=$llamaLoadedLibraryName " +
                        "asr=${asrMs}ms spk=${speakerMs}ms mt=${translateMs}ms" +
                        "(pf=${mtStats?.prefillMs ?: 0}ms,dec=${mtStats?.decodeMs ?: 0}ms," +
                        "${"%.1f".format(mtStats?.tokensPerSec ?: 0f)}tok/s) " +
                        "tts1st=${ttsFirstMs}ms ttsFull=${ttsFullMs}ms " +
                        "subtitle=${totalSubtitleMs}ms ttfa=${totalAudioTtfaMs}ms"
                )
                _benchmarkState.value = BenchmarkUiState(isRunning = false, report = report)
            } catch (e: Exception) {
                _benchmarkState.value = BenchmarkUiState(
                    isRunning = false,
                    errorMessage = "测速失败：${e.message ?: e.javaClass.simpleName}"
                )
            }
        }
    }

    private fun resampleLinear(input: FloatArray, srcRate: Int, dstRate: Int): FloatArray {
        if (input.isEmpty() || srcRate <= 0 || srcRate == dstRate) return input
        val outLen = ((input.size.toLong() * dstRate) / srcRate).toInt().coerceAtLeast(1)
        val out = FloatArray(outLen)
        val ratio = srcRate.toDouble() / dstRate.toDouble()
        for (i in 0 until outLen) {
            val pos = i * ratio
            val idx = pos.toInt().coerceIn(0, input.lastIndex)
            val next = (idx + 1).coerceAtMost(input.lastIndex)
            val frac = (pos - idx).toFloat()
            out[i] = input[idx] * (1f - frac) + input[next] * frac
        }
        return out
    }

    private fun loadRealEnginesBlocking() {
        runCatching { vadEngine.close() }
        runCatching { asrEngine.close() }
        runCatching { speakerEngine.close() }
        runCatching { translatorEngine.close() }
        runCatching { ttsEngine.close() }
        vadEngine = EngineFactory.createVad(modelManager)
        asrEngine = EngineFactory.createAsr(modelManager)
        speakerEngine = EngineFactory.createSpeaker(modelManager)
        translatorEngine = EngineFactory.createTranslator(modelManager)
        (translatorEngine as? HyMtJniTranslator)?.warmup()
        ttsEngine = EngineFactory.createTts(modelManager)
        pipeline.replaceEngines(
            vad = vadEngine,
            asr = asrEngine,
            speaker = speakerEngine,
            translator = translatorEngine,
            tts = ttsEngine
        )
        _enginesReady.value = true
    }

    private fun reloadEnginesAfterDownload() {
        if (isRunning.value) return
        viewModelScope.launch(Dispatchers.IO) {
            loadRealEnginesBlocking()
        }
    }

    override fun onCleared() {
        pipeline.stop()
        routeManager.stopMonitoring()
        runCatching { vadEngine.close() }
        runCatching { asrEngine.close() }
        runCatching { speakerEngine.close() }
        runCatching { translatorEngine.close() }
        runCatching { ttsEngine.close() }
        super.onCleared()
    }
}
