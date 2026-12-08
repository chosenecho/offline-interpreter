package com.offline.interpreter.ui

import androidx.activity.compose.BackHandler
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue

private enum class AppRoute {
    MAIN,
    SETTINGS,
    VOICE_ENROLL,
    DIAGNOSTICS
}

@Composable
fun InterpreterApp(
    viewModel: InterpreterViewModel,
    onRequestAllPermissions: () -> Unit,
    onRequestMicPermission: () -> Unit,
    onOpenAppSettings: () -> Unit
) {
    val onboardingDone by viewModel.onboardingCompleted.collectAsState()
    var route by rememberSaveable { mutableStateOf(AppRoute.MAIN) }

    if (!onboardingDone) {
        OnboardingScreen(
            viewModel = viewModel,
            onRequestAllPermissions = onRequestAllPermissions,
            onOpenAppSettings = onOpenAppSettings,
            onFinish = {
                viewModel.completeOnboarding()
                route = AppRoute.MAIN
            }
        )
        return
    }

    BackHandler(enabled = route != AppRoute.MAIN) {
        route = when (route) {
            AppRoute.VOICE_ENROLL, AppRoute.DIAGNOSTICS -> AppRoute.SETTINGS
            AppRoute.SETTINGS -> AppRoute.MAIN
            AppRoute.MAIN -> AppRoute.MAIN
        }
    }

    when (route) {
        AppRoute.MAIN -> MainInterpreterScreen(
            viewModel = viewModel,
            onOpenSettings = { route = AppRoute.SETTINGS },
            onRequestMicPermission = onRequestMicPermission
        )
        AppRoute.SETTINGS -> SettingsScreen(
            viewModel = viewModel,
            onBack = { route = AppRoute.MAIN },
            onOpenVoiceEnroll = { route = AppRoute.VOICE_ENROLL },
            onOpenDiagnostics = { route = AppRoute.DIAGNOSTICS }
        )
        AppRoute.VOICE_ENROLL -> VoiceEnrollStandaloneScreen(
            viewModel = viewModel,
            onRequestMic = onRequestMicPermission,
            onBack = { route = AppRoute.SETTINGS }
        )
        AppRoute.DIAGNOSTICS -> DiagnosticsScreen(
            viewModel = viewModel,
            onBack = { route = AppRoute.SETTINGS },
            onPreviewInsertedGoMain = { route = AppRoute.MAIN },
            onReopenOnboarding = {
                route = AppRoute.MAIN
                viewModel.reopenOnboarding()
            }
        )
    }
}
