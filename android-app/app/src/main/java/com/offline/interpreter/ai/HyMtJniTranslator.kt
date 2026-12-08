package com.offline.interpreter.ai

import android.util.Log
import com.offline.interpreter.model.Language
import com.offline.interpreter.model.TranslationStats
import java.io.File

/**
 * Hy-MT3-1.8B-imatrix-IQ2_M JNI 翻译引擎封装：
 * - 加载 libhy_mt_jni.so 仅耗时数毫秒；
 * - 666 MB GGUF 权重在后台推理线程首次 translate() 时懒加载（绝不阻塞 UI 主线程）。
 */
class HyMtJniTranslator(
    private val modelPath: String,
    private val decodeThreads: Int = 4,
    private val prefillThreads: Int = 4,
    private val contextLen: Int = 512,
    private val temperature: Float = 0.2f,
    private val maxNewTokens: Int = 160
) : TranslatorEngine {

    companion object {
        private const val TAG = "HyMtJniTranslator"

        val loadedLibraryName: String? by lazy {
            val preferred = SoCOptimizer.currentProfile.preferredJniLib
            val candidates = linkedSetOf(preferred, "hy_mt_jni")
            for (lib in candidates) {
                try {
                    System.loadLibrary(lib)
                    Log.i(TAG, "lib${lib}.so loaded successfully")
                    return@lazy lib
                } catch (e: UnsatisfiedLinkError) {
                    Log.w(TAG, "lib${lib}.so 不可用，尝试回退: ${e.message}")
                }
            }
            null
        }

        val isNativeLibraryLoaded: Boolean
            get() = loadedLibraryName != null
    }

    private val promptBuilder = HyMtPromptBuilder()
    private val lock = Any()

    @Volatile
    private var nativeHandle: Long = 0L

    @Volatile
    private var initAttempted: Boolean = false

    @Volatile
    private var _lastStats: TranslationStats? = null

    override val lastTranslationStats: TranslationStats?
        get() = _lastStats

    fun warmup() {
        ensureInitialized()
    }

    private fun ensureInitialized(): Long {
        val current = nativeHandle
        if (current != 0L) return current
        synchronized(lock) {
            if (nativeHandle != 0L) return nativeHandle
            if (initAttempted) return 0L
            initAttempted = true
            if (!isNativeLibraryLoaded) return 0L
            if (!File(modelPath).exists()) {
                Log.w(TAG, "Hy-MT3 GGUF 不存在: $modelPath")
                return 0L
            }
            nativeHandle = nativeInit(modelPath, decodeThreads, prefillThreads, contextLen)
            Log.i(TAG, "nativeInit finished, handle=$nativeHandle (decode=$decodeThreads, prefill=$prefillThreads)")
            return nativeHandle
        }
    }

    override fun translate(sourceText: String, targetLang: Language, speakerLabel: String?): String {
        if (sourceText.isBlank()) return ""
        val prompt = promptBuilder.buildPrompt(
            sourceText = sourceText,
            targetLang = targetLang,
            currentSpeakerLabel = speakerLabel
        )
        val handle = ensureInitialized()
        var translated = if (handle != 0L) {
            nativeTranslate(handle, prompt, temperature, maxNewTokens).trim()
        } else {
            "[Hy-MT3-IQ2_M 未就绪→${targetLang.displayName}] ${sourceText.trim()}"
        }
        // 兜底：若带背景上下文触发首 token EOG（gen=0），自动用纯单句官方 Prompt 重试一次
        if (translated.isEmpty() && handle != 0L) {
            val directPrompt = promptBuilder.buildDirectPrompt(sourceText, targetLang)
            if (directPrompt != prompt) {
                Log.w(TAG, "Contextual prompt returned empty output; retrying with direct official prompt")
                translated = nativeTranslate(handle, directPrompt, temperature, maxNewTokens).trim()
            }
        }
        if (handle != 0L) {
            translated = promptBuilder.sanitizeOutput(translated, speakerLabel)
            val raw = runCatching { nativeGetLastStats(handle) }.getOrNull()
            if (raw != null && raw.size >= 5) {
                _lastStats = TranslationStats(
                    prefillMs = raw[0],
                    decodeMs = raw[1],
                    promptTokens = raw[2].toInt(),
                    genTokens = raw[3].toInt(),
                    totalMs = raw[4]
                )
            }
        }
        if (translated.isNotEmpty()) {
            promptBuilder.recordTurn(sourceText, translated, speakerLabel = speakerLabel)
        }
        return translated
    }

    override fun recordContextOnly(sourceText: String, speakerLabel: String?) {
        if (sourceText.isNotBlank()) {
            promptBuilder.recordTurn(sourceText, target = null, speakerLabel = speakerLabel)
        }
    }

    override fun clearContext() {
        promptBuilder.clear()
    }

    override fun close() {
        synchronized(lock) {
            if (isNativeLibraryLoaded && nativeHandle != 0L) {
                nativeRelease(nativeHandle)
                nativeHandle = 0L
            }
            initAttempted = false
        }
    }

    private external fun nativeInit(modelPath: String, decodeThreads: Int, prefillThreads: Int, contextLen: Int): Long
    private external fun nativeTranslate(handle: Long, prompt: String, temperature: Float, maxTokens: Int): String
    private external fun nativeGetLastStats(handle: Long): LongArray
    private external fun nativeRelease(handle: Long)
}
