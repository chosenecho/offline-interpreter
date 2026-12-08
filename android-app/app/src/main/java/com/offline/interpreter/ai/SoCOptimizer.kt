package com.offline.interpreter.ai

import android.os.Build
import android.util.Log
import java.io.File

data class SoCProfile(
    val socName: String,
    val totalCores: Int,
    val performanceCores: Int,
    val isHeterogeneous: Boolean,
    val llmDecodeThreads: Int,
    val llmPrefillThreads: Int,
    val asrThreads: Int,
    val ttsThreads: Int,
    val hasArmI8mm: Boolean,
    val preferredJniLib: String,
    val simdLabel: String
)

/**
 * 骁龙 / 天玑等移动 SoC 大小核拓扑与指令集优化器：
 * - 读取 /sys/devices/system/cpu/cpuN/cpufreq/cpuinfo_max_freq 区分超大核/性能大核与能效小核；
 * - 读取 /proc/cpuinfo Features 检测 ARMv8.6 i8mm 矩阵乘指令，自动按机分发 libhy_mt_jni_i8mm.so 或通用 libhy_mt_jni.so；
 * - 翻译解码（内存带宽受限）严格锁定性能大核（最高 4 线程），杜绝小核拖慢大核同步；
 * - 提示词预填（算力受限）弹性利用全部性能大核（4~6 线程），兼顾骁龙 1+5+2 与天玑全大核架构。
 */
object SoCOptimizer {

    private const val TAG = "SoCOptimizer"

    val currentProfile: SoCProfile by lazy { detectCurrentDevice() }

    fun detectCurrentDevice(): SoCProfile {
        val total = Runtime.getRuntime().availableProcessors().coerceAtLeast(1)
        val freqs = (0 until total).map { cpuIdx -> readCpuMaxFreqKHz(cpuIdx) }
        val socName = detectSocDisplayName()
        val isArm64 = Build.SUPPORTED_ABIS.firstOrNull()?.startsWith("arm64") == true
        val hasI8mm = isArm64 && detectArmCpuFeature("i8mm")
        return computeProfile(
            socName = socName,
            totalCores = total,
            maxFreqsKHz = freqs,
            isArm64 = isArm64,
            hasArmI8mm = hasI8mm
        ).also {
            Log.i(
                TAG,
                "Detected SoC=${it.socName}, cores=${it.performanceCores}/${it.totalCores} " +
                    "(hetero=${it.isHeterogeneous}), simd=${it.simdLabel}, lib=${it.preferredJniLib}, " +
                    "llmDecode=${it.llmDecodeThreads}, llmPrefill=${it.llmPrefillThreads}, " +
                    "asr=${it.asrThreads}, tts=${it.ttsThreads}"
            )
        }
    }

    /** 纯函数实现，便于 JVM 单元测试直接验证骁龙/天玑不同核心拓扑与指令集分发。 */
    fun computeProfile(
        socName: String,
        totalCores: Int,
        maxFreqsKHz: List<Long>,
        isArm64: Boolean = true,
        hasArmI8mm: Boolean = false
    ): SoCProfile {
        val preferredLib = if (isArm64 && hasArmI8mm) "hy_mt_jni_i8mm" else "hy_mt_jni"
        val simdLabel = when {
            isArm64 && hasArmI8mm -> "ARMv8.6 i8mm + dotprod + fp16 + KleidiAI"
            isArm64 -> "ARMv8.2 dotprod + fp16 + KleidiAI"
            else -> "x86_64 AVX2 + FMA + F16C + AVX-VNNI"
        }

        val validFreqs = maxFreqsKHz.filter { it > 0L }
        if (validFreqs.size < 2) {
            // 模拟器或无法读取频率节点：按对称多核处理
            val decode = totalCores.coerceIn(2, 6)
            return SoCProfile(
                socName = socName,
                totalCores = totalCores,
                performanceCores = totalCores,
                isHeterogeneous = false,
                llmDecodeThreads = decode,
                llmPrefillThreads = decode,
                asrThreads = totalCores.coerceIn(2, 4),
                ttsThreads = totalCores.coerceIn(2, 4),
                hasArmI8mm = hasArmI8mm,
                preferredJniLib = preferredLib,
                simdLabel = simdLabel
            )
        }

        val maxF = validFreqs.max()
        val minF = validFreqs.min()
        // 最大/最小频率差超过 15% 即判定为大小核架构（如骁龙 1+3+4 / 1+5+2 / 天玑 4+4）
        val isHetero = (maxF - minF) > (maxF * 0.15)
        val perfCores = if (isHetero) {
            val threshold = (maxF * 0.72).toLong()
            validFreqs.count { it >= threshold }.coerceAtLeast(2)
        } else {
            totalCores
        }

        // 解码阶段带宽受限：在手机大小核上锁定 4 个大核性价比最高、发热量最低
        val llmDecode = if (isHetero) perfCores.coerceIn(2, 4) else totalCores.coerceIn(2, 6)
        // Prefill 阶段算力受限：可吃到全部性能大核（最多 6 核）
        val llmPrefill = perfCores.coerceIn(llmDecode, 6)
        val voiceThreads = perfCores.coerceIn(2, 4)

        return SoCProfile(
            socName = socName,
            totalCores = totalCores,
            performanceCores = perfCores,
            isHeterogeneous = isHetero,
            llmDecodeThreads = llmDecode,
            llmPrefillThreads = llmPrefill,
            asrThreads = voiceThreads,
            ttsThreads = voiceThreads,
            hasArmI8mm = hasArmI8mm,
            preferredJniLib = preferredLib,
            simdLabel = simdLabel
        )
    }

    private fun readCpuMaxFreqKHz(cpuIndex: Int): Long {
        val file = File("/sys/devices/system/cpu/cpu$cpuIndex/cpufreq/cpuinfo_max_freq")
        return runCatching {
            if (file.exists() && file.canRead()) file.readText().trim().toLong() else 0L
        }.getOrDefault(0L)
    }

    private fun detectArmCpuFeature(featureToken: String): Boolean = runCatching {
        val cpuinfo = File("/proc/cpuinfo")
        if (!cpuinfo.exists() || !cpuinfo.canRead()) return false
        cpuinfo.useLines { lines ->
            lines.any { line ->
                line.startsWith("Features", ignoreCase = true) &&
                    line.substringAfter(':').split(Regex("\\s+")).any { it.equals(featureToken, ignoreCase = true) }
            }
        }
    }.getOrDefault(false)

    private fun detectSocDisplayName(): String {
        val mfg = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) Build.SOC_MANUFACTURER else ""
        val model = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) Build.SOC_MODEL else ""
        val raw = "$mfg $model".trim().ifBlank { Build.HARDWARE.orEmpty() }
        val upper = raw.uppercase()
        return when {
            upper.contains("QTI") || upper.contains("QUALCOMM") || upper.contains("SM") || upper.contains("SDM") ->
                "高通骁龙 ($raw)"
            upper.contains("MEDIATEK") || upper.contains("MT6") || upper.contains("MT8") || upper.contains("DIMENSITY") ->
                "联发科天玑 ($raw)"
            upper.contains("RANCHU") || upper.contains("GOLDFISH") ->
                "Android 模拟器 (x86_64)"
            raw.isNotBlank() -> raw
            else -> "通用 ARM64"
        }
    }
}
