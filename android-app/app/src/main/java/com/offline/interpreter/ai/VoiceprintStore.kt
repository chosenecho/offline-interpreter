package com.offline.interpreter.ai

import android.content.Context
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File

/**
 * PRD Story 2 & 4.3 隐私合规：
 * 仅在 App 私有沙盒存储不可逆的 CAM++ 声纹 Embedding 向量（<= 2 KB），绝不保存原始注册录音。
 */
class VoiceprintStore(context: Context) {

    private val file = File(context.filesDir, "user_voiceprint.bin")

    fun hasVoiceprint(): Boolean = file.exists() && file.length() > 4L

    fun save(embedding: FloatArray) {
        DataOutputStream(file.outputStream().buffered()).use { out ->
            out.writeInt(embedding.size)
            for (v in embedding) out.writeFloat(v)
        }
    }

    fun load(): FloatArray? {
        if (!hasVoiceprint()) return null
        return runCatching {
            DataInputStream(file.inputStream().buffered()).use { input ->
                val size = input.readInt()
                FloatArray(size) { input.readFloat() }
            }
        }.getOrNull()
    }

    fun clear() {
        if (file.exists()) file.delete()
    }
}
