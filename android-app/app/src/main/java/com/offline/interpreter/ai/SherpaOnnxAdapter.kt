package com.offline.interpreter.ai

import android.util.Log
import com.k2fsa.sherpa.onnx.FeatureConfig
import com.k2fsa.sherpa.onnx.OfflineModelConfig
import com.k2fsa.sherpa.onnx.OfflineRecognizer
import com.k2fsa.sherpa.onnx.OfflineRecognizerConfig
import com.k2fsa.sherpa.onnx.OfflineSenseVoiceModelConfig
import com.k2fsa.sherpa.onnx.OfflineTts
import com.k2fsa.sherpa.onnx.OfflineTtsConfig
import com.k2fsa.sherpa.onnx.OfflineTtsMatchaModelConfig
import com.k2fsa.sherpa.onnx.OfflineTtsModelConfig
import com.k2fsa.sherpa.onnx.OfflineTtsVitsModelConfig
import com.k2fsa.sherpa.onnx.SileroVadModelConfig
import com.k2fsa.sherpa.onnx.SpeakerEmbeddingExtractor
import com.k2fsa.sherpa.onnx.SpeakerEmbeddingExtractorConfig
import com.k2fsa.sherpa.onnx.Vad
import com.k2fsa.sherpa.onnx.VadModelConfig
import com.offline.interpreter.download.ModelManager
import com.offline.interpreter.model.AsrResult
import com.offline.interpreter.model.Language
import com.offline.interpreter.model.ModelKind
import java.io.File

/**
 * 端侧引擎工厂（直连 sherpa-onnx-2.0.3.aar 与 libhy_mt_jni.so）：
 * 当本地已下载对应模型权重时，直接装配强类型原生推理引擎；模型未就绪时平滑回退占位实现。
 */
object EngineFactory {

    private const val TAG = "EngineFactory"

    fun hasSherpaOnnxAar(): Boolean = runCatching {
        Class.forName("com.k2fsa.sherpa.onnx.OfflineRecognizer")
        true
    }.getOrDefault(false)

    fun createVad(modelManager: ModelManager): VadEngine {
        val modelFile = modelManager.primaryModelFile(ModelKind.SILERO_VAD)
        if (modelFile.exists()) {
            runCatching { return SherpaVadEngine(modelFile.absolutePath) }
                .onFailure { Log.e(TAG, "Silero-VAD 初始化失败，回退能量检测", it) }
        }
        return EnergyFallbackVadEngine()
    }

    fun createAsr(modelManager: ModelManager): AsrEngine {
        val modelFile = modelManager.fileFor("sensevoice-small/model.int8.onnx")
        val tokensFile = modelManager.fileFor("sensevoice-small/tokens.txt")
        if (modelFile.exists() && tokensFile.exists()) {
            val profile = SoCOptimizer.currentProfile
            runCatching {
                return SherpaSenseVoiceEngine(
                    modelPath = modelFile.absolutePath,
                    tokensPath = tokensFile.absolutePath,
                    numThreads = profile.asrThreads
                )
            }.onFailure { Log.e(TAG, "SenseVoice 初始化失败，回退占位引擎", it) }
        }
        return StubAsrEngine()
    }

    fun createSpeaker(modelManager: ModelManager): SpeakerEmbeddingEngine {
        val modelFile = modelManager.primaryModelFile(ModelKind.CAMPP_SPEAKER)
        if (modelFile.exists()) {
            runCatching { return SherpaCamppEngine(modelFile.absolutePath) }
                .onFailure { Log.e(TAG, "CAM++ 初始化失败，回退占位引擎", it) }
        }
        return StubSpeakerEngine()
    }

    fun createTranslator(modelManager: ModelManager): TranslatorEngine {
        val gguf = modelManager.primaryModelFile(ModelKind.HY_MT3_TRANSLATOR)
        val profile = SoCOptimizer.currentProfile
        return HyMtJniTranslator(
            modelPath = gguf.absolutePath,
            decodeThreads = profile.llmDecodeThreads,
            prefillThreads = profile.llmPrefillThreads,
            contextLen = 512,
            temperature = 0.2f,
            maxNewTokens = 160
        )
    }

    fun createTts(modelManager: ModelManager): TtsEngine {
        val meloDir = File(modelManager.modelsRoot, "melotts")
        val matchaDir = File(modelManager.modelsRoot, "matcha")
        if (File(meloDir, "model.onnx").exists()) {
            val profile = SoCOptimizer.currentProfile
            runCatching { return SherpaTtsEngine(meloDir, matchaDir, numThreads = profile.ttsThreads) }
                .onFailure { Log.e(TAG, "MeloTTS/Matcha 初始化失败，回退占位引擎", it) }
        }
        return StubTtsEngine()
    }
}

/**
 * SenseVoice 输出标签解析器（与 PC 端 parse_sensevoice_output 保持一致）。
 */
object SenseVoiceTagParser {
    private val langTagRegex = Regex("<\\|(zh|en|ja|ko|yue)\\|>", RegexOption.IGNORE_CASE)
    private val anyTagRegex = Regex("<\\|[^|]+\\|>")

    fun parse(rawText: String, langHint: String = ""): AsrResult {
        var lang = langHint.trim().lowercase().removePrefix("<|").removeSuffix("|>")
        if (lang.isEmpty()) {
            lang = langTagRegex.find(rawText)?.groupValues?.getOrNull(1)?.lowercase().orEmpty()
        }
        val cleaned = anyTagRegex.replace(rawText, "").trim()
        if (lang.isEmpty()) {
            lang = heuristicLang(cleaned)
        }
        return AsrResult(text = cleaned, detectedLang = lang)
    }

    private fun heuristicLang(text: String): String = when {
        text.isEmpty() -> "unknown"
        Regex("[\\u3040-\\u30ff]").containsMatchIn(text) -> "ja"
        Regex("[\\uac00-\\ud7af]").containsMatchIn(text) -> "ko"
        Regex("[\\u4e00-\\u9fff]").containsMatchIn(text) -> "zh"
        else -> "en"
    }
}

private class SherpaVadEngine(modelPath: String) : VadEngine {
    private val vad: Vad

    init {
        val config = VadModelConfig(
            sileroVadModelConfig = SileroVadModelConfig(
                model = modelPath,
                threshold = 0.5f,
                minSilenceDuration = 0.8f,
                minSpeechDuration = 0.25f,
                windowSize = 512,
                maxSpeechDuration = 15.0f
            ),
            sampleRate = 16000,
            numThreads = 1,
            provider = "cpu",
            debug = false
        )
        vad = Vad(assetManager = null, config = config)
        Log.i("SherpaVad", "Silero-VAD v5 loaded: $modelPath")
    }

    override fun acceptFrame(samples: FloatArray): List<FloatArray> {
        vad.acceptWaveform(samples)
        val segments = mutableListOf<FloatArray>()
        while (!vad.empty()) {
            val seg = vad.front()
            vad.pop()
            if (seg.samples.isNotEmpty()) {
                segments += seg.samples
            }
        }
        return segments
    }

    override fun flush(): List<FloatArray> {
        vad.flush()
        val segments = mutableListOf<FloatArray>()
        while (!vad.empty()) {
            val seg = vad.front()
            vad.pop()
            if (seg.samples.isNotEmpty()) {
                segments += seg.samples
            }
        }
        return segments
    }

    override fun close() {
        runCatching { vad.release() }
    }
}

private class SherpaSenseVoiceEngine(
    modelPath: String,
    tokensPath: String,
    numThreads: Int
) : AsrEngine {
    private val recognizer: OfflineRecognizer

    init {
        val config = OfflineRecognizerConfig(
            featConfig = FeatureConfig(sampleRate = 16000, featureDim = 80),
            modelConfig = OfflineModelConfig(
                senseVoice = OfflineSenseVoiceModelConfig(
                    model = modelPath,
                    language = "",
                    useInverseTextNormalization = true
                ),
                tokens = tokensPath,
                numThreads = numThreads,
                debug = false,
                provider = "cpu"
            )
        )
        recognizer = OfflineRecognizer(assetManager = null, config = config)
        Log.i("SherpaAsr", "SenseVoice-Small loaded: $modelPath (threads=$numThreads)")
    }

    override fun recognize(samples: FloatArray, sampleRate: Int): AsrResult {
        val stream = recognizer.createStream()
        return try {
            stream.acceptWaveform(samples, sampleRate)
            recognizer.decode(stream)
            val res = recognizer.getResult(stream)
            SenseVoiceTagParser.parse(res.text, res.lang)
        } finally {
            stream.release()
        }
    }

    override fun close() {
        runCatching { recognizer.release() }
    }
}

private class SherpaCamppEngine(modelPath: String) : SpeakerEmbeddingEngine {
    private val extractor: SpeakerEmbeddingExtractor

    init {
        val config = SpeakerEmbeddingExtractorConfig(
            model = modelPath,
            numThreads = 2,
            debug = false,
            provider = "cpu"
        )
        extractor = SpeakerEmbeddingExtractor(assetManager = null, config = config)
        Log.i("SherpaCampp", "3D-Speaker CAM++ loaded: $modelPath")
    }

    override fun extract(samples: FloatArray, sampleRate: Int): FloatArray? {
        val stream = extractor.createStream()
        return try {
            stream.acceptWaveform(samples, sampleRate)
            stream.inputFinished()
            if (!extractor.isReady(stream)) return null
            val emb = extractor.compute(stream)
            if (emb.isEmpty()) null else emb
        } finally {
            stream.release()
        }
    }

    override fun close() {
        runCatching { extractor.release() }
    }
}

private class SherpaTtsEngine(
    meloDir: File,
    matchaDir: File,
    private val numThreads: Int
) : TtsEngine {
    private val meloTts: OfflineTts = buildMeloTts(meloDir)
    private val matchaTts: OfflineTts? =
        if (File(matchaDir, "model-steps-3.onnx").exists() &&
            File(matchaDir, "vocos-22khz-univ.onnx").exists()
        ) {
            runCatching { buildMatchaTts(matchaDir) }.getOrNull()
        } else null

    private fun buildMeloTts(dir: File): OfflineTts {
        val fsts = listOf("phone.fst", "date.fst", "number.fst", "new_heteronym.fst")
            .map { File(dir, it) }
            .filter { it.exists() }
            .joinToString(",") { it.absolutePath }

        val config = OfflineTtsConfig(
            model = OfflineTtsModelConfig(
                vits = OfflineTtsVitsModelConfig(
                    model = File(dir, "model.onnx").absolutePath,
                    lexicon = File(dir, "lexicon.txt").absolutePath,
                    tokens = File(dir, "tokens.txt").absolutePath
                ),
                numThreads = numThreads,
                debug = false,
                provider = "cpu"
            ),
            ruleFsts = fsts,
            maxNumSentences = 1
        )
        return OfflineTts(assetManager = null, config = config).also {
            Log.i("SherpaTts", "MeloTTS loaded: ${dir.absolutePath}, sr=${it.sampleRate()}, threads=$numThreads")
        }
    }

    private fun buildMatchaTts(dir: File): OfflineTts {
        val fsts = listOf("phone.fst", "date.fst", "number.fst")
            .map { File(dir, it) }
            .filter { it.exists() }
            .joinToString(",") { it.absolutePath }

        val config = OfflineTtsConfig(
            model = OfflineTtsModelConfig(
                matcha = OfflineTtsMatchaModelConfig(
                    acousticModel = File(dir, "model-steps-3.onnx").absolutePath,
                    vocoder = File(dir, "vocos-22khz-univ.onnx").absolutePath,
                    lexicon = File(dir, "lexicon.txt").absolutePath,
                    tokens = File(dir, "tokens.txt").absolutePath
                ),
                numThreads = numThreads,
                debug = false,
                provider = "cpu"
            ),
            ruleFsts = fsts,
            maxNumSentences = 1
        )
        return OfflineTts(assetManager = null, config = config).also {
            Log.i("SherpaTts", "Matcha-TTS fallback loaded: ${dir.absolutePath}, sr=${it.sampleRate()}, threads=$numThreads")
        }
    }

    override fun synthesize(
        text: String,
        targetLang: Language,
        preferFallback: Boolean,
        speed: Float
    ): SynthesizedAudio? {
        val engine = if (preferFallback && matchaTts != null) matchaTts else meloTts
        val clampedSpeed = speed.coerceIn(0.75f, 1.5f)
        val audio = engine.generate(text = text, sid = 0, speed = clampedSpeed)
        return if (audio.samples.isEmpty()) null else SynthesizedAudio(audio.samples, audio.sampleRate)
    }

    override fun close() {
        runCatching { meloTts.release() }
        runCatching { matchaTts?.release() }
    }
}
