package com.offline.interpreter.ai

import com.offline.interpreter.model.SessionSpeakerProfile
import kotlin.math.sqrt

/**
 * 端侧零延迟在线说话人聚类器（复用 CAM++ 192 维声纹向量）：
 * - Q2A：纯临场免录入自动聚类，支持 snapshot/restore 以兼容 3 秒撤销清空；
 * - Q4A：面向 2~5 人会议优化，硬上限 6 位对方（说话人 A ~ F），达上限后归入最相似者；
 * - Q9A：短句（< 1.2s）禁止新建角色，优先宽松匹配（>= 0.38），否则沿用上一位开口的对方；
 * - Q7B：支持自定义改名与一键合并纠错（融合双方质心向量，越聊越准）。
 */
class OnlineSpeakerClusterer(
    private val maxSpeakers: Int = 6,
    private val minCreateDurationSec: Float = 1.2f,
    private val matchThreshold: Float = 0.50f,
    private val shortMatchThreshold: Float = 0.38f
) {
    private data class Cluster(
        val id: String,
        val defaultLabel: String,
        var customName: String?,
        val colorIndex: Int,
        var centroid: FloatArray,
        var sampleCount: Int
    ) {
        fun toProfile() = SessionSpeakerProfile(
            id = id,
            defaultLabel = defaultLabel,
            customName = customName,
            colorIndex = colorIndex,
            sampleCount = sampleCount
        )

        fun deepCopy() = Cluster(
            id = id,
            defaultLabel = defaultLabel,
            customName = customName,
            colorIndex = colorIndex,
            centroid = centroid.copyOf(),
            sampleCount = sampleCount
        )
    }

    class Snapshot internal constructor(
        internal val clusters: List<ClusterState>,
        internal val lastSpeakerId: String?,
        internal val nextSlotIndex: Int
    )

    internal data class ClusterState(
        val id: String,
        val defaultLabel: String,
        val customName: String?,
        val colorIndex: Int,
        val centroid: FloatArray,
        val sampleCount: Int
    )

    private val clusters = LinkedHashMap<String, Cluster>()
    private var lastSpeakerId: String? = null
    private var nextSlotIndex: Int = 0

    @Synchronized
    fun assignSpeaker(embedding: FloatArray?, durationSec: Float): String? {
        if (embedding == null || embedding.isEmpty()) {
            return lastSpeakerId
        }
        val normEmb = l2Normalize(embedding)

        var bestCluster: Cluster? = null
        var bestSim = -1f
        for (c in clusters.values) {
            val sim = SpeakerDecisionEngine.cosineSimilarity(normEmb, c.centroid)
            if (sim > bestSim) {
                bestSim = sim
                bestCluster = c
            }
        }

        // Q9A：极短插话（< 1.2s）禁止新建角色，防止短词把同一人误拆成多个假角色
        if (durationSec < minCreateDurationSec) {
            if (bestCluster != null && bestSim >= shortMatchThreshold) {
                lastSpeakerId = bestCluster.id
                return bestCluster.id
            }
            return lastSpeakerId
        }

        // 命中已有角色：滑动更新质心（越聊越稳）
        if (bestCluster != null && bestSim >= matchThreshold) {
            updateCentroid(bestCluster, normEmb)
            lastSpeakerId = bestCluster.id
            return bestCluster.id
        }

        // 未命中且未达硬上限：新建下一位对方角色（说话人 A ~ F）
        if (clusters.size < maxSpeakers) {
            val created = createNewCluster(normEmb)
            lastSpeakerId = created.id
            return created.id
        }

        // Q4A：已达 6 人上限，强制归入最相似的已有角色，绝不无限分裂
        val fallback = bestCluster ?: return lastSpeakerId
        lastSpeakerId = fallback.id
        return fallback.id
    }

    @Synchronized
    fun renameSpeaker(speakerId: String, newName: String): Boolean {
        val c = clusters[speakerId] ?: return false
        c.customName = newName.trim().takeIf { it.isNotEmpty() }
        return true
    }

    /**
     * Q7B：把误拆的 [fromId] 合并到 [intoId]，按样本数加权融合声纹质心并移除旧角色。
     */
    @Synchronized
    fun mergeSpeaker(fromId: String, intoId: String): Boolean {
        if (fromId == intoId) return false
        val from = clusters[fromId] ?: return false
        val into = clusters[intoId] ?: return false

        val wInto = into.sampleCount.coerceIn(1, 12).toFloat()
        val wFrom = from.sampleCount.coerceIn(1, 12).toFloat()
        if (into.centroid.size == from.centroid.size) {
            val merged = FloatArray(into.centroid.size) { i ->
                into.centroid[i] * wInto + from.centroid[i] * wFrom
            }
            into.centroid = l2Normalize(merged)
        }
        into.sampleCount += from.sampleCount
        if (into.customName.isNullOrBlank() && !from.customName.isNullOrBlank()) {
            into.customName = from.customName
        }

        clusters.remove(fromId)
        if (lastSpeakerId == fromId) {
            lastSpeakerId = intoId
        }
        return true
    }

    @Synchronized
    fun profiles(): Map<String, SessionSpeakerProfile> =
        clusters.mapValues { (_, c) -> c.toProfile() }

    @Synchronized
    fun displayNameFor(speakerId: String?): String? =
        speakerId?.let { clusters[it]?.toProfile()?.displayName }

    @Synchronized
    fun speakerCount(): Int = clusters.size

    @Synchronized
    fun snapshot(): Snapshot = Snapshot(
        clusters = clusters.values.map { c ->
            ClusterState(
                id = c.id,
                defaultLabel = c.defaultLabel,
                customName = c.customName,
                colorIndex = c.colorIndex,
                centroid = c.centroid.copyOf(),
                sampleCount = c.sampleCount
            )
        },
        lastSpeakerId = lastSpeakerId,
        nextSlotIndex = nextSlotIndex
    )

    @Synchronized
    fun restore(snapshot: Snapshot) {
        clusters.clear()
        for (st in snapshot.clusters) {
            clusters[st.id] = Cluster(
                id = st.id,
                defaultLabel = st.defaultLabel,
                customName = st.customName,
                colorIndex = st.colorIndex,
                centroid = st.centroid.copyOf(),
                sampleCount = st.sampleCount
            )
        }
        lastSpeakerId = snapshot.lastSpeakerId
        nextSlotIndex = snapshot.nextSlotIndex
    }

    @Synchronized
    fun reset() {
        clusters.clear()
        lastSpeakerId = null
        nextSlotIndex = 0
    }

    /** 供诊断页「模拟对话预览」快速注入两位示例发言人（A / B），便于验收色标、改名与合并交互。 */
    @Synchronized
    fun seedPreviewSpeakers(): Pair<String, String> {
        val embA = FloatArray(16) { if (it == 0) 1f else 0f }
        val embB = FloatArray(16) { if (it == 1) 1f else 0f }
        val idA = clusters.keys.elementAtOrNull(0) ?: createNewCluster(embA).id
        val idB = clusters.keys.elementAtOrNull(1) ?: createNewCluster(embB).id
        lastSpeakerId = idB
        return idA to idB
    }

    private fun createNewCluster(normEmb: FloatArray): Cluster {
        // 优先挑选尚未占用的字母槽位（A..F），合并后再新建也能保持编号整洁
        val letters = listOf("A", "B", "C", "D", "E", "F")
        val chosenIndex = letters.indices.firstOrNull { !clusters.containsKey(letters[it]) }
            ?: (nextSlotIndex % letters.size)
        val letter = letters[chosenIndex]
        nextSlotIndex = maxOf(nextSlotIndex + 1, chosenIndex + 1)

        val cluster = Cluster(
            id = letter,
            defaultLabel = "说话人 $letter",
            customName = null,
            colorIndex = chosenIndex,
            centroid = normEmb.copyOf(),
            sampleCount = 1
        )
        clusters[letter] = cluster
        return cluster
    }

    private fun updateCentroid(cluster: Cluster, normEmb: FloatArray) {
        if (cluster.centroid.size != normEmb.size) return
        val wOld = cluster.sampleCount.coerceIn(1, 8).toFloat()
        val updated = FloatArray(normEmb.size) { i ->
            (cluster.centroid[i] * wOld + normEmb[i]) / (wOld + 1f)
        }
        cluster.centroid = l2Normalize(updated)
        cluster.sampleCount += 1
    }

    private fun l2Normalize(vec: FloatArray): FloatArray {
        var sumSq = 0.0
        for (v in vec) sumSq += v.toDouble() * v.toDouble()
        val norm = sqrt(sumSq)
        if (norm <= 1e-8) return vec.copyOf()
        return FloatArray(vec.size) { i -> (vec[i] / norm).toFloat() }
    }
}
