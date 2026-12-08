package com.offline.interpreter.ui.theme

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color

private val LightColors = lightColorScheme(
    primary = Color(0xFF1F5B78),
    onPrimary = Color(0xFFFFFFFF),
    primaryContainer = Color(0xFFD6ECF8),
    onPrimaryContainer = Color(0xFF0A3245),
    secondary = Color(0xFF4C616B),
    onSecondary = Color(0xFFFFFFFF),
    secondaryContainer = Color(0xFFE3EDF2),
    onSecondaryContainer = Color(0xFF1E323B),
    tertiary = Color(0xFF2D6A4F),
    onTertiary = Color(0xFFFFFFFF),
    tertiaryContainer = Color(0xFFD7F0E3),
    onTertiaryContainer = Color(0xFF0E3726),
    background = Color(0xFFF7F9FB),
    onBackground = Color(0xFF151C20),
    surface = Color(0xFFF7F9FB),
    onSurface = Color(0xFF151C20),
    surfaceVariant = Color(0xFFE7EEF2),
    onSurfaceVariant = Color(0xFF4A5860),
    surfaceContainerLowest = Color(0xFFFFFFFF),
    surfaceContainerLow = Color(0xFFF1F5F8),
    surfaceContainer = Color(0xFFEBF0F4),
    surfaceContainerHigh = Color(0xFFE3E9EE),
    outline = Color(0xFF9EB0BA),
    outlineVariant = Color(0xFFD5DFE5),
    error = Color(0xFFB3261E),
    errorContainer = Color(0xFFF9E2E0),
    onErrorContainer = Color(0xFF410E0B)
)

private val DarkColors = darkColorScheme(
    primary = Color(0xFF8CCCEB),
    onPrimary = Color(0xFF062E41),
    primaryContainer = Color(0xFF164359),
    onPrimaryContainer = Color(0xFFD6ECF8),
    secondary = Color(0xFFB5C9D4),
    onSecondary = Color(0xFF1F333C),
    secondaryContainer = Color(0xFF2B3E48),
    onSecondaryContainer = Color(0xFFD9E7EE),
    tertiary = Color(0xFF8CD6B3),
    onTertiary = Color(0xFF0B3725),
    tertiaryContainer = Color(0xFF1D4E3A),
    onTertiaryContainer = Color(0xFFD7F0E3),
    background = Color(0xFF0F1417),
    onBackground = Color(0xFFE3E9EC),
    surface = Color(0xFF0F1417),
    onSurface = Color(0xFFE3E9EC),
    surfaceVariant = Color(0xFF202A30),
    onSurfaceVariant = Color(0xFF9FB0BA),
    surfaceContainerLowest = Color(0xFF0A0E10),
    surfaceContainerLow = Color(0xFF151C20),
    surfaceContainer = Color(0xFF1A2227),
    surfaceContainerHigh = Color(0xFF232D33),
    outline = Color(0xFF5D707A),
    outlineVariant = Color(0xFF2D3940),
    error = Color(0xFFF2B8B5),
    errorContainer = Color(0xFF5C1E1B),
    onErrorContainer = Color(0xFFF9DEDC)
)

@Composable
fun OfflineInterpreterTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    content: @Composable () -> Unit
) {
    MaterialTheme(
        colorScheme = if (darkTheme) DarkColors else LightColors,
        content = content
    )
}
