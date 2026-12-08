package com.offline.interpreter.ai

import android.content.Context
import android.os.PowerManager
import android.util.Log
import com.offline.interpreter.audio.AudioCaptureEngine
import com.offline.interpreter.audio.AudioRouteManager
import com.offline.interpreter.model.Language
import com.offline.interpreter.model.PipelinePerfSummary
import com.offline.interpreter.model.SensitivityLevel
import com.offline.interpreter.model.SessionSpeakerProfile
import com.offline.interpreter.model.SpeakerRole
import com.offline.interpreter.model.SpeechSpeed
import com.offline.interpreter.model.StageLatencyBreakdown
import com.offline.interpreter.model.SubtitleItem
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import java.util.concurrent.atomic.AtomicLong

/**
 * 全离线单向听译主调度器（PRD 4.1 & 4.2 节）：
 * - AudioCapture (内置麦) -> Silero-VAD (整句 >=800ms / <=15s)
 * - 并行：SenseVoice-Small (ASR+LID) + CAM++ (本人声纹过滤)
 * - 串行保序：Hy-MT3-1.8B 翻译 -> MeloTTS/Matcha 合成 -> A2DP 耳机顺序播报
 * - 内置全链路分阶段耗时打点（VAD/队列/ASR/声纹/翻译 Prefill+Decode+tok/s/TTS首字/端到端TTFA）
 */
class InterpretationPipeline(
    context: Context,
    private val routeManager: AudioRouteManager,
    private val captureEngine: AudioCaptureEngine,
    @Volatile private var vadEngine: VadEngine,
    @Volatile private var asrEngine: AsrEngine,
    @Volatile private var speakerEngine: SpeakerEmbeddingEngine,
    @Volatile private var translatorEngine: TranslatorEngine,
    @Volatile private var ttsEngine: TtsEngine
) {
    fun replaceEngines(
        vad: VadEngine,
        asr: AsrEngine,
        speaker: SpeakerEmbeddingEngine,
        translator: TranslatorEngine,
        tts: TtsEngine
    ) {
        vadEngine = vad
        asrEngine = asr
        speakerEngine = speaker
        translatorEngine = translator
        ttsEngine = tts
    }

    companion object {
        private const val TAG = "InterpretationPipeline"
        private const val PERF_TAG = "PerfMetrics"
        private const val BACKPRESSURE_DROP_AUDIO_AGE_MS = 10_000L
        private const val MAX_PERF_SAMPLES = 50
        const val VAD_TAIL_SILENCE_MS = 800L
    }

    data class SessionClearSnapshot(
        val subtitles: List<SubtitleItem>,
        val clusterSnapshot: OnlineSpeakerClusterer.Snapshot
    )

    private data class QueuedSegment(
        val samples: FloatArray,
        val enqueuedAtMs: Long
    )

    private data class PlaybackTask(
        val itemId: Long,
        val text: String,
        val lang: Language,
        val enqueuedAtMs: Long
    )

    private data class PerfRecord(
        val itemId: Long,
        val breakdown: StageLatencyBreakdown
    )

    private val powerManager = context.getSystemService(Context.POWER_SERVICE) as PowerManager
    private val idGen = AtomicLong(1L)

    private val _subtitles = MutableStateFlow<List<SubtitleItem>>(emptyList())
    val subtitles: StateFlow<List<SubtitleItem>> = _subtitles.asStateFlow()

    private val _isRunning = MutableStateFlow(false)
    val isRunning: StateFlow<Boolean> = _isRunning.asStateFlow()

    private val _isThermalDegraded = MutableStateFlow(false)
    val isThermalDegraded: StateFlow<Boolean> = _isThermalDegraded.asStateFlow()

    private val _backpressureWarning = MutableStateFlow(false)
    val backpressureWarning: StateFlow<Boolean> = _backpressureWarning.asStateFlow()

    private val perfLock = Any()
    private val perfHistory = ArrayDeque<PerfRecord>()
    private val _perfSummary = MutableStateFlow(PipelinePerfSummary())
    val perfSummary: StateFlow<PipelinePerfSummary> = _perfSummary.asStateFlow()

    private val speakerClusterer = OnlineSpeakerClusterer()
    private val _speakerProfiles = MutableStateFlow<Map<String, SessionSpeakerProfile>>(emptyMap())
    val speakerProfiles: StateFlow<Map<String, SessionSpeakerProfile>> = _speakerProfiles.asStateFlow()

    @Volatile var targetLang: Language = Language.ZH
    @Volatile var voiceprintEnabled: Boolean = true
    @Volatile var multiSpeakerEnabled: Boolean = true
    @Volatile var sensitivity: SensitivityLevel = SensitivityLevel.STANDARD
    @Volatile var userVoiceprint: FloatArray? = null
    @Volatile var isMuted: Boolean = false
    @Volatile var speechSpeed: Float = SpeechSpeed.NORMAL.rate

    private var pipelineJob: Job? = null
    private val segmentChannel = Channel<QueuedSegment>(capacity = 4)
    private val playbackChannel = Channel<PlaybackTask>(capacity = 6)

    private val thermalListener = PowerManager.OnThermalStatusChangedListener { status ->
        val hot = status >= PowerManager.THERMAL_STATUS_MODERATE
        _isThermalDegraded.value = hot
        if (hot) Log.w(TAG, "机身温度升高(status=$status)，自动降级 TTS 至轻量 VITS")
    }

    fun start(scope: CoroutineScope) {
        if (_isRunning.value) return
        _isRunning.value = true
        powerManager.addThermalStatusListener(thermalListener)

        pipelineJob = scope.launch(Dispatchers.Default) {
            // 1. 采集 + VAD 协程
            launch {
                captureEngine.captureFrames().collect { frame ->
                    val segments = vadEngine.acceptFrame(frame)
                    for (seg in segments) {
                        val sent = segmentChannel.trySend(
                            QueuedSegment(samples = seg, enqueuedAtMs = System.currentTimeMillis())
                        )
                        _backpressureWarning.value = !sent.isSuccess
                    }
                }
            }

            // 2. 识别 + 声纹裁决 + 翻译协程（严格保序 + 全阶段打点）
            launch {
                for (queued in segmentChannel) {
                    val segment = queued.samples
                    val tStart = System.currentTimeMillis()
                    val queueWaitMs = (tStart - queued.enqueuedAtMs).coerceAtLeast(0L)
                    val durationS = segment.size / 16000f

                    val asrDeferred = async {
                        val t0 = System.currentTimeMillis()
                        val res = asrEngine.recognize(segment, 16000)
                        res to (System.currentTimeMillis() - t0)
                    }
                    val simDeferred = async {
                        val vp = userVoiceprint
                        if (voiceprintEnabled && vp != null) {
                            val t0 = System.currentTimeMillis()
                            val emb = speakerEngine.extract(segment, 16000)
                            val sim = emb?.let { SpeakerDecisionEngine.cosineSimilarity(it, vp) }
                            Triple(emb, sim, System.currentTimeMillis() - t0)
                        } else {
                            Triple<FloatArray?, Float?, Long>(null, null, 0L)
                        }
                    }

                    val (asr, asrMs) = asrDeferred.await()
                    val (emb, sim, speakerMs) = simDeferred.await()
                    val parallelVoiceMs = System.currentTimeMillis() - tStart
                    if (asr.text.isBlank()) continue

                    val decision = SpeakerDecisionEngine.decide(
                        detectedLang = asr.detectedLang,
                        targetLangCode = targetLang.code,
                        durationSeconds = durationS,
                        similarity = sim,
                        voiceprintEnabled = voiceprintEnabled,
                        sensitivity = sensitivity
                    )

                    // Q5B + Q10A：仅在已录本人声纹且开启过滤时运行多人聚类；非本人（含同母语同行者）统一纳入说话人色标库
                    val assignedSpeakerId = if (
                        decision.role == SpeakerRole.OTHER &&
                        multiSpeakerEnabled &&
                        voiceprintEnabled &&
                        userVoiceprint != null
                    ) {
                        speakerClusterer.assignSpeaker(emb, durationS).also {
                            _speakerProfiles.value = speakerClusterer.profiles()
                        }
                    } else {
                        null
                    }

                    val itemId = idGen.getAndIncrement()
                    val initialItem = SubtitleItem(
                        id = itemId,
                        role = decision.role,
                        detectedLang = asr.detectedLang,
                        originalText = asr.text,
                        isTranslating = decision.shouldTranslate,
                        speakerId = assignedSpeakerId
                    )
                    _subtitles.update { it + initialItem }

                    // 本人发言或同母语同行者：不翻译不播报，但写入短期背景上下文以辅助后续多人指代（Q10A + Q12A）
                    if (!decision.shouldTranslate) {
                        val ctxLabel = if (decision.role == SpeakerRole.SELF) {
                            "我"
                        } else {
                            speakerClusterer.displayNameFor(assignedSpeakerId)
                        }
                        translatorEngine.recordContextOnly(asr.text, ctxLabel)
                        Log.i(
                            PERF_TAG,
                            "${decision.role}(skip MT/TTS) spkId=${assignedSpeakerId ?: "-"} " +
                                "audio=${"%.1f".format(durationS)}s queue=${queueWaitMs}ms " +
                                "asr=${asrMs}ms spk=${speakerMs}ms"
                        )
                        continue
                    }

                    val langSnapshot = targetLang
                    val speakerLabelForPrompt = if (speakerClusterer.speakerCount() >= 2) {
                        speakerClusterer.displayNameFor(assignedSpeakerId)
                    } else {
                        null
                    }
                    val tMtStart = System.currentTimeMillis()
                    val translated = translatorEngine.translate(asr.text, langSnapshot, speakerLabelForPrompt)
                    val tMtEnd = System.currentTimeMillis()
                    val translateMs = tMtEnd - tMtStart
                    val mtStats = translatorEngine.lastTranslationStats
                    val totalSubtitleMs = (tMtEnd - queued.enqueuedAtMs).coerceAtLeast(0L)

                    val breakdown = StageLatencyBreakdown(
                        vadTailSilenceMs = VAD_TAIL_SILENCE_MS,
                        queueWaitMs = queueWaitMs,
                        asrMs = asrMs,
                        speakerMs = speakerMs,
                        parallelVoiceMs = parallelVoiceMs,
                        translateMs = translateMs,
                        translatePrefillMs = mtStats?.prefillMs,
                        translateDecodeMs = mtStats?.decodeMs,
                        translateGenTokens = mtStats?.genTokens,
                        translateTokensPerSec = mtStats?.tokensPerSec,
                        ttsFirstClauseMs = null,
                        totalSubtitleMs = totalSubtitleMs,
                        totalAudioTtfaMs = null
                    )

                    recordPerf(itemId, breakdown)

                    Log.i(
                        PERF_TAG,
                        "SUBTITLE_READY id=$itemId audio=${"%.1f".format(durationS)}s " +
                            "queue=${queueWaitMs}ms asr=${asrMs}ms spk=${speakerMs}ms " +
                            "mt=${translateMs}ms(pf=${mtStats?.prefillMs ?: "-"}ms,dec=${mtStats?.decodeMs ?: "-"}ms," +
                            "${mtStats?.tokensPerSec?.let { "%.1f".format(it) } ?: "-"}tok/s) " +
                            "subtitleTotal=${totalSubtitleMs}ms"
                    )

                    _subtitles.update { list ->
                        list.map { item ->
                            if (item.id == itemId) {
                                item.copy(
                                    translatedText = translated,
                                    isTranslating = false,
                                    latencyMs = totalSubtitleMs,
                                    stageLatency = breakdown
                                )
                            } else item
                        }
                    }

                    if (translated.isNotBlank()) {
                        playbackChannel.trySend(
                            PlaybackTask(
                                itemId = itemId,
                                text = translated,
                                lang = langSnapshot,
                                enqueuedAtMs = queued.enqueuedAtMs
                            )
                        )
                    }
                }
            }

            // 3. MeloTTS 子句流式合成 + A2DP 顺序播报协程（首子句出音即播，打点真实 TTFA）
            launch(Dispatchers.IO) {
                for (task in playbackChannel) {
                    if (System.currentTimeMillis() - task.enqueuedAtMs > BACKPRESSURE_DROP_AUDIO_AGE_MS) {
                        Log.w(TAG, "队列积压超过 10s，跳过过期语音播报以追赶实时进度")
                        continue
                    }
                    if (isMuted || !routeManager.routeStatus.value.isHeadphoneConnected) {
                        Log.i(TAG, "当前处于静音或未连耳机（仅字幕模式），跳过播报")
                        continue
                    }
                    val clauses = ClauseSplitter.splitForStreaming(task.text)
                    clauses.forEachIndexed { idx, clause ->
                        if (!_isRunning.value || isMuted || !routeManager.routeStatus.value.isHeadphoneConnected) {
                            return@forEachIndexed
                        }
                        val tTtsStart = System.currentTimeMillis()
                        val audio = ttsEngine.synthesize(
                            text = clause,
                            targetLang = task.lang,
                            preferFallback = _isThermalDegraded.value,
                            speed = speechSpeed
                        ) ?: return@forEachIndexed
                        val tTtsEnd = System.currentTimeMillis()

                        if (idx == 0) {
                            val firstTtsMs = tTtsEnd - tTtsStart
                            val ttfaMs = (tTtsEnd - task.enqueuedAtMs).coerceAtLeast(0L)
                            updateTtsMetrics(task.itemId, firstTtsMs, ttfaMs)
                            Log.i(
                                PERF_TAG,
                                "AUDIO_TTFA id=${task.itemId} firstClauseTts=${firstTtsMs}ms " +
                                    "ttfa(afterVAD)=${ttfaMs}ms perceived(+800msVAD)=${ttfaMs + VAD_TAIL_SILENCE_MS}ms"
                            )
                        }
                        playToHeadphone(audio.samples, audio.sampleRate)
                    }
                }
            }
        }
    }

    private fun recordPerf(itemId: Long, breakdown: StageLatencyBreakdown) {
        synchronized(perfLock) {
            perfHistory.addLast(PerfRecord(itemId, breakdown))
            while (perfHistory.size > MAX_PERF_SAMPLES) {
                perfHistory.removeFirst()
            }
            _perfSummary.value = computeSummaryLocked()
        }
    }

    private fun updateTtsMetrics(itemId: Long, ttsFirstClauseMs: Long, totalAudioTtfaMs: Long) {
        var updatedBreakdown: StageLatencyBreakdown? = null
        synchronized(perfLock) {
            val iter = perfHistory.toList()
            perfHistory.clear()
            for (rec in iter) {
                if (rec.itemId == itemId) {
                    val nb = rec.breakdown.copy(
                        ttsFirstClauseMs = ttsFirstClauseMs,
                        totalAudioTtfaMs = totalAudioTtfaMs
                    )
                    updatedBreakdown = nb
                    perfHistory.addLast(PerfRecord(itemId, nb))
                } else {
                    perfHistory.addLast(rec)
                }
            }
            _perfSummary.value = computeSummaryLocked()
        }
        updatedBreakdown?.let { nb ->
            _subtitles.update { list ->
                list.map { item ->
                    if (item.id == itemId) item.copy(stageLatency = nb) else item
                }
            }
        }
    }

    private fun computeSummaryLocked(): PipelinePerfSummary {
        if (perfHistory.isEmpty()) return PipelinePerfSummary()
        val items = perfHistory.map { it.breakdown }
        val n = items.size
        val tpsList = items.mapNotNull { it.translateTokensPerSec?.takeIf { v -> v > 0f } }
        val ttsList = items.mapNotNull { it.ttsFirstClauseMs }
        val ttfaList = items.mapNotNull { it.totalAudioTtfaMs }
        return PipelinePerfSummary(
            sampleCount = n,
            latest = items.last(),
            avgQueueWaitMs = items.sumOf { it.queueWaitMs } / n,
            avgAsrMs = items.sumOf { it.asrMs } / n,
            avgSpeakerMs = items.sumOf { it.speakerMs } / n,
            avgTranslateMs = items.sumOf { it.translateMs } / n,
            avgTokensPerSec = if (tpsList.isNotEmpty()) tpsList.sum() / tpsList.size else 0f,
            avgTtsFirstClauseMs = if (ttsList.isNotEmpty()) ttsList.sum() / ttsList.size else null,
            avgSubtitleTotalMs = items.sumOf { it.totalSubtitleMs } / n,
            avgAudioTtfaMs = if (ttfaList.isNotEmpty()) ttfaList.sum() / ttfaList.size else null
        )
    }

    fun resetPerfStats() {
        synchronized(perfLock) {
            perfHistory.clear()
            _perfSummary.value = PipelinePerfSummary()
        }
    }

    private fun playToHeadphone(samples: FloatArray, sampleRate: Int) {
        if (samples.isEmpty()) return
        val track = routeManager.createHeadphoneAudioTrack(sampleRate)
        try {
            track.play()
            track.write(samples, 0, samples.size, android.media.AudioTrack.WRITE_BLOCKING)
            track.stop()
        } finally {
            track.release()
        }
    }

    fun stop() {
        _isRunning.value = false
        pipelineJob?.cancel()
        pipelineJob = null
        runCatching { powerManager.removeThermalStatusListener(thermalListener) }
    }

    fun replayText(scope: CoroutineScope, text: String, lang: Language): Boolean {
        if (text.isBlank()) return false
        if (!routeManager.routeStatus.value.isHeadphoneConnected) return false
        scope.launch(Dispatchers.IO) {
            val clauses = ClauseSplitter.splitForStreaming(text)
            for (clause in clauses) {
                if (!routeManager.routeStatus.value.isHeadphoneConnected) break
                val audio = ttsEngine.synthesize(
                    text = clause,
                    targetLang = lang,
                    preferFallback = _isThermalDegraded.value,
                    speed = speechSpeed
                ) ?: continue
                playToHeadphone(audio.samples, audio.sampleRate)
            }
        }
        return true
    }

    fun renameSpeaker(speakerId: String, newName: String) {
        if (speakerClusterer.renameSpeaker(speakerId, newName)) {
            _speakerProfiles.value = speakerClusterer.profiles()
        }
    }

    fun mergeSpeaker(fromId: String, intoId: String): Boolean {
        if (!speakerClusterer.mergeSpeaker(fromId, intoId)) return false
        _speakerProfiles.value = speakerClusterer.profiles()
        _subtitles.update { list ->
            list.map { item ->
                if (item.speakerId == fromId) item.copy(speakerId = intoId) else item
            }
        }
        return true
    }

    fun clearSubtitles(): SessionClearSnapshot {
        val snapshot = SessionClearSnapshot(
            subtitles = _subtitles.value,
            clusterSnapshot = speakerClusterer.snapshot()
        )
        _subtitles.value = emptyList()
        speakerClusterer.reset()
        _speakerProfiles.value = emptyMap()
        translatorEngine.clearContext()
        return snapshot
    }

    fun restoreSubtitles(snapshot: SessionClearSnapshot) {
        if (snapshot.subtitles.isNotEmpty()) {
            _subtitles.value = snapshot.subtitles
            speakerClusterer.restore(snapshot.clusterSnapshot)
            _speakerProfiles.value = speakerClusterer.profiles()
        }
    }

    fun injectPreviewSubtitles() {
        val now = System.currentTimeMillis()
        val (idA, idB) = speakerClusterer.seedPreviewSpeakers()
        _speakerProfiles.value = speakerClusterer.profiles()
        val sample = listOf(
            SubtitleItem(
                id = idGen.getAndIncrement(),
                role = SpeakerRole.OTHER,
                detectedLang = "en",
                originalText = "Can we finish the API integration before next Wednesday's review?",
                translatedText = "我们能在下周三评审之前完成接口联调吗？",
                isTranslating = false,
                speakerId = idA,
                latencyMs = 1120L,
                stageLatency = StageLatencyBreakdown(
                    asrMs = 190L,
                    speakerMs = 68L,
                    parallelVoiceMs = 195L,
                    translateMs = 925L,
                    translatePrefillMs = 240L,
                    translateDecodeMs = 685L,
                    translateGenTokens = 16,
                    translateTokensPerSec = 23.4f,
                    ttsFirstClauseMs = 260L,
                    totalSubtitleMs = 1120L,
                    totalAudioTtfaMs = 1380L
                ),
                timestampMs = now - 30_000L
            ),
            SubtitleItem(
                id = idGen.getAndIncrement(),
                role = SpeakerRole.SELF,
                detectedLang = "zh",
                originalText = "没问题，明天上午我把最新文档和联调环境发给大家。",
                translatedText = null,
                isTranslating = false,
                speakerId = null,
                latencyMs = null,
                timestampMs = now - 20_000L
            ),
            SubtitleItem(
                id = idGen.getAndIncrement(),
                role = SpeakerRole.OTHER,
                detectedLang = "ja",
                originalText = "ありがとうございます。明日の午前中に確認して返信します。",
                translatedText = "非常感谢，明天上午我确认后再回复您。",
                isTranslating = false,
                speakerId = idB,
                latencyMs = 980L,
                stageLatency = StageLatencyBreakdown(
                    asrMs = 175L,
                    speakerMs = 62L,
                    parallelVoiceMs = 180L,
                    translateMs = 800L,
                    translatePrefillMs = 210L,
                    translateDecodeMs = 590L,
                    translateGenTokens = 14,
                    translateTokensPerSec = 23.7f,
                    ttsFirstClauseMs = 230L,
                    totalSubtitleMs = 980L,
                    totalAudioTtfaMs = 1210L
                ),
                timestampMs = now - 10_000L
            ),
            SubtitleItem(
                id = idGen.getAndIncrement(),
                role = SpeakerRole.OTHER,
                detectedLang = "zh",
                originalText = "那我们周二下午先内部对齐一版测试数据吧。",
                translatedText = null,
                isTranslating = false,
                speakerId = idB,
                latencyMs = null,
                timestampMs = now - 4_000L
            )
        )
        _subtitles.update { it + sample }
    }
}
