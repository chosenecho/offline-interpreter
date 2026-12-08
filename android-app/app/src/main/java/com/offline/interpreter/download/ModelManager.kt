package com.offline.interpreter.download

import android.content.Context
import com.offline.interpreter.model.ModelDownloadState
import com.offline.interpreter.model.ModelFileItem
import com.offline.interpreter.model.ModelKind
import com.offline.interpreter.model.OfflineModelSpec
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

/**
 * PRD Story 1 正式实现：离线模型管理中心
 * - 全部权重直连国内高速 ModelScope resolve/master 单文件直链（无需解压 tar.bz2）
 * - 翻译模型默认直连已实测验证的 chosenecho/Hy-MT3-1.8B-GGUF (Hy-MT3-1.8B-imatrix-IQ2_M.gguf, 666 MB)
 * - 支持断点续传（HTTP Range）、多文件整体进度、SHA-256 校验与删除清理
 */
class ModelManager(context: Context) {

    val modelsRoot = File(context.filesDir, "models").apply { mkdirs() }

    private val httpClient = OkHttpClient.Builder()
        .connectTimeout(20, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .followRedirects(true)
        .build()

    companion object {
        private const val MS = "https://www.modelscope.cn/models"
    }

    val catalog: List<OfflineModelSpec> = listOf(
        OfflineModelSpec(
            kind = ModelKind.SILERO_VAD,
            id = "silero_vad_v5",
            name = "Silero-VAD v5（整句端点检测）",
            description = "必选 · 静音 ≥ 800ms 整句精准切分",
            sizeMb = 2,
            files = listOf(
                ModelFileItem(
                    url = "$MS/manyeyes/silero-vad-v5-onnx/resolve/master/silero_vad.onnx",
                    relativePath = "silero-vad-v5/silero_vad.onnx"
                )
            )
        ),
        OfflineModelSpec(
            kind = ModelKind.SENSE_VOICE_ASR,
            id = "sensevoice_small_int8",
            name = "阿里 SenseVoice-Small (INT8)",
            description = "必选 · 中/英/日/韩/粤 多语种识别与 LID 语种标签",
            sizeMb = 229,
            files = listOf(
                ModelFileItem(
                    url = "$MS/pengzhendong/sherpa-onnx-sense-voice-zh-en-ja-ko-yue/resolve/master/model.int8.onnx",
                    relativePath = "sensevoice-small/model.int8.onnx"
                ),
                ModelFileItem(
                    url = "$MS/pengzhendong/sherpa-onnx-sense-voice-zh-en-ja-ko-yue/resolve/master/tokens.txt",
                    relativePath = "sensevoice-small/tokens.txt"
                )
            )
        ),
        OfflineModelSpec(
            kind = ModelKind.CAMPP_SPEAKER,
            id = "campp_3dspeaker",
            name = "阿里 3D-Speaker CAM++（声纹分离）",
            description = "必选 · 5秒声纹注册，精准过滤佩戴者自声不回放",
            sizeMb = 27,
            files = listOf(
                ModelFileItem(
                    url = "$MS/fengge2024/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx/resolve/master/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx",
                    relativePath = "campp/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"
                )
            )
        ),
        OfflineModelSpec(
            kind = ModelKind.HY_MT3_TRANSLATOR,
            id = "hy_mt3_1_8b_iq2_m",
            name = "Hy-MT3-1.8B (imatrix-IQ2_M)",
            description = "必选 · 666 MB 2-bit 黄金甜蜜点，FLORES-200 多语种实测达标",
            sizeMb = 666,
            files = listOf(
                ModelFileItem(
                    url = "$MS/chosenecho/Hy-MT3-1.8B-GGUF/resolve/master/Hy-MT3-1.8B-imatrix-IQ2_M.gguf",
                    relativePath = "hy-mt3-1.8b/Hy-MT3-1.8B-imatrix-IQ2_M.gguf"
                )
            )
        ),
        OfflineModelSpec(
            kind = ModelKind.MELOTTS_PRIMARY,
            id = "melotts_zh_en_fp32",
            name = "MeloTTS (44.1kHz 主力中英 TTS)",
            description = "必选 · 温润自然音色 + 子句流式播报 + 多音字消歧",
            sizeMb = 170,
            files = listOf(
                ModelFileItem("$MS/liaowenbin/vits-melo-tts-zh_en/resolve/master/model.onnx", "melotts/model.onnx"),
                ModelFileItem("$MS/liaowenbin/vits-melo-tts-zh_en/resolve/master/lexicon.txt", "melotts/lexicon.txt"),
                ModelFileItem("$MS/liaowenbin/vits-melo-tts-zh_en/resolve/master/tokens.txt", "melotts/tokens.txt"),
                ModelFileItem("$MS/liaowenbin/vits-melo-tts-zh_en/resolve/master/phone.fst", "melotts/phone.fst"),
                ModelFileItem("$MS/liaowenbin/vits-melo-tts-zh_en/resolve/master/date.fst", "melotts/date.fst"),
                ModelFileItem("$MS/liaowenbin/vits-melo-tts-zh_en/resolve/master/number.fst", "melotts/number.fst"),
                ModelFileItem("$MS/liaowenbin/vits-melo-tts-zh_en/resolve/master/new_heteronym.fst", "melotts/new_heteronym.fst")
            )
        ),
        OfflineModelSpec(
            kind = ModelKind.MATCHA_FALLBACK_TTS,
            id = "matcha_vocos_fallback",
            name = "Matcha-TTS + Vocos (极速/高温兜底)",
            description = "可选 · 22kHz 极速合成（RTF 0.04），机身偏热时自动切换",
            sizeMb = 123,
            files = listOf(
                ModelFileItem("$MS/bujidc/matcha-icefall-zh-baker/resolve/master/model-steps-3.onnx", "matcha/model-steps-3.onnx"),
                ModelFileItem("$MS/bujidc/matcha-icefall-zh-baker/resolve/master/vocos-22khz-univ.onnx", "matcha/vocos-22khz-univ.onnx"),
                ModelFileItem("$MS/bujidc/matcha-icefall-zh-baker/resolve/master/lexicon.txt", "matcha/lexicon.txt"),
                ModelFileItem("$MS/bujidc/matcha-icefall-zh-baker/resolve/master/tokens.txt", "matcha/tokens.txt"),
                ModelFileItem("$MS/bujidc/matcha-icefall-zh-baker/resolve/master/phone.fst", "matcha/phone.fst"),
                ModelFileItem("$MS/bujidc/matcha-icefall-zh-baker/resolve/master/date.fst", "matcha/date.fst"),
                ModelFileItem("$MS/bujidc/matcha-icefall-zh-baker/resolve/master/number.fst", "matcha/number.fst")
            )
        )
    )

    private val _states = MutableStateFlow(initialStates())
    val states: StateFlow<Map<String, ModelDownloadState>> = _states.asStateFlow()

    fun fileFor(relativePath: String): File = File(modelsRoot, relativePath)

    fun primaryModelFile(kind: ModelKind): File {
        val spec = catalog.first { it.kind == kind }
        return fileFor(spec.files.first().relativePath)
    }

    fun isModelReady(kind: ModelKind): Boolean {
        val spec = catalog.first { it.kind == kind }
        return _states.value[spec.id] == ModelDownloadState.Ready
    }

    fun areRequiredModelsReady(): Boolean =
        catalog.filter { it.kind.required }.all { _states.value[it.id] == ModelDownloadState.Ready }

    suspend fun downloadModel(spec: OfflineModelSpec) = withContext(Dispatchers.IO) {
        updateState(spec.id, ModelDownloadState.Downloading(0f))
        try {
            val totalFiles = spec.files.size.coerceAtLeast(1)
            spec.files.forEachIndexed { idx, item ->
                val target = fileFor(item.relativePath)
                if (target.exists() && target.length() > 0L) {
                    updateState(spec.id, ModelDownloadState.Downloading((idx + 1f) / totalFiles))
                    return@forEachIndexed
                }
                downloadSingleFile(item, target) { fileProgress ->
                    val overall = (idx + fileProgress) / totalFiles
                    updateState(spec.id, ModelDownloadState.Downloading(overall.coerceIn(0f, 1f)))
                }
            }
            updateState(spec.id, ModelDownloadState.Verifying)
            spec.files.forEach { item ->
                if (item.sha256.isNotBlank()) {
                    val actual = sha256Hex(fileFor(item.relativePath))
                    if (!actual.equals(item.sha256, ignoreCase = true)) {
                        fileFor(item.relativePath).delete()
                        throw IllegalStateException("SHA-256 校验失败: ${item.relativePath}")
                    }
                }
            }
            updateState(spec.id, ModelDownloadState.Ready)
        } catch (e: Exception) {
            updateState(spec.id, ModelDownloadState.Error(e.message ?: "下载失败"))
        }
    }

    private fun downloadSingleFile(
        item: ModelFileItem,
        target: File,
        onProgress: (Float) -> Unit
    ) {
        target.parentFile?.mkdirs()
        val partFile = File(target.parentFile, "${target.name}.part")
        val existingBytes = if (partFile.exists()) partFile.length() else 0L

        val reqBuilder = Request.Builder().url(item.url)
        if (existingBytes > 0L) {
            reqBuilder.addHeader("Range", "bytes=$existingBytes-")
        }
        httpClient.newCall(reqBuilder.build()).execute().use { resp ->
            if (!resp.isSuccessful) {
                throw IllegalStateException("HTTP ${resp.code} (${target.name})")
            }
            val body = resp.body ?: throw IllegalStateException("Empty body")
            val isPartial = resp.code == 206
            val startOffset = if (isPartial) existingBytes else 0L
            val totalBytes = startOffset + body.contentLength().coerceAtLeast(0L)

            RandomAccessFile(partFile, "rw").use { raf ->
                raf.seek(startOffset)
                val buffer = ByteArray(64 * 1024)
                var written = startOffset
                body.byteStream().use { input ->
                    while (true) {
                        val read = input.read(buffer)
                        if (read <= 0) break
                        raf.write(buffer, 0, read)
                        written += read
                        if (totalBytes > 0) {
                            onProgress((written.toFloat() / totalBytes).coerceIn(0f, 1f))
                        }
                    }
                }
            }
        }
        if (target.exists()) target.delete()
        partFile.renameTo(target)
        onProgress(1f)
    }

    fun deleteModel(spec: OfflineModelSpec) {
        spec.files.forEach { item ->
            val f = fileFor(item.relativePath)
            f.delete()
            File(f.parentFile, "${f.name}.part").delete()
        }
        updateState(spec.id, ModelDownloadState.NotDownloaded)
    }

    private fun initialStates(): Map<String, ModelDownloadState> =
        catalog.associate { spec ->
            val ready = spec.files.all { item ->
                fileFor(item.relativePath).let { it.exists() && it.length() > 0L }
            }
            spec.id to if (ready) ModelDownloadState.Ready else ModelDownloadState.NotDownloaded
        }

    private fun updateState(id: String, state: ModelDownloadState) {
        _states.update { it + (id to state) }
    }

    private fun sha256Hex(file: File): String {
        val md = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buf = ByteArray(64 * 1024)
            while (true) {
                val read = input.read(buf)
                if (read <= 0) break
                md.update(buf, 0, read)
            }
        }
        return md.digest().joinToString("") { "%02x".format(it) }
    }
}
