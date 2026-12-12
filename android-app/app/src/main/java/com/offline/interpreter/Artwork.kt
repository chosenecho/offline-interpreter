package com.offline.interpreter

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.*
import androidx.compose.ui.graphics.*
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.unit.dp
import kotlin.math.*

@Composable
fun Wave(color: Color, modifier: Modifier) {
    Canvas(modifier) {
        val step = size.width / 5
        listOf(.2f, .65f, .95f, .46f, .22f).forEachIndexed { i, h ->
            val x = (i + .5f) * step
            val dy = size.height * h * .43f
            drawLine(color, Offset(x, center.y - dy), Offset(x, center.y + dy), step * .58f, StrokeCap.Round)
        }
    }
}

// Keep the dot grid and the waveform on the same baseline at every screen width.
@Composable
fun VoiceArt() {
    val grid = colors.onSurface.copy(alpha = .105f)
    Canvas(Modifier.fillMaxWidth().aspectRatio(1.86f)) {
        val pitch = size.width / 56
        val ink = Brush.horizontalGradient(listOf(
            Color(0xFFFFA05E), Color(0xFFFF532E), Color(0xFFF34228), Color(0xFFFF9161)
        ))
        for (i in -27..27) {
            val x = center.x + i * pitch
            for (j in -13..13) {
                val fade = (1f - (i / 28f).pow(4) - (j / 14f).pow(2)).coerceIn(0f, 1f)
                drawCircle(grid, pitch * .122f, Offset(x, center.y + j * pitch), alpha = fade)
            }
            val height = .95f * bell(i + 5, 4f) + .47f * bell(i + 14, 2.5f) +
                .74f * bell(i - 4, 2.8f) + .42f * bell(i - 11, 4f) + .14f * bell(i - 19, 2.4f)
            val dy = height * (.74f + .26f * cos(i * 1.31f)) * size.height * .46f
            drawLine(ink, Offset(x, center.y - dy), Offset(x, center.y + dy),
                pitch * .59f, StrokeCap.Round, alpha = (1.58f - abs(i) / 19f).coerceIn(.16f, 1f))
        }
    }
}

private fun bell(distance: Int, width: Float) = exp(-(distance / width).pow(2))

@Composable
fun Mic(color: Color) {
    Canvas(Modifier.size(32.dp)) {
        scale(size.width / 24, size.height / 24, Offset.Zero) {
            drawRoundRect(color, Offset(8.4f, 1.5f), Size(7.2f, 13f), CornerRadius(4f))
            drawArc(color, 0f, 180f, false, Offset(5f, 4f), Size(14f, 14f), style = Stroke(1.7f, cap = StrokeCap.Round))
            drawLine(color, Offset(12f, 18f), Offset(12f, 22f), 1.7f, StrokeCap.Round)
        }
    }
}
