plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

val sdkDirPath: String = System.getenv("ANDROID_HOME")
    ?: file("../local.properties").takeIf { it.exists() }
        ?.readLines()
        ?.firstOrNull { it.startsWith("sdk.dir=") }
        ?.substringAfter("sdk.dir=")
        ?.replace("\\:", ":")
        ?.replace("\\\\", "\\")
    ?: ""

val hasNdkAndCmake = sdkDirPath.isNotBlank() &&
    file("$sdkDirPath/ndk").listFiles()?.isNotEmpty() == true &&
    file("$sdkDirPath/cmake").listFiles()?.isNotEmpty() == true

android {
    namespace = "com.offline.interpreter"
    compileSdk = 37

    defaultConfig {
        applicationId = "com.offline.interpreter"
        minSdk = 31
        targetSdk = 36
        versionCode = 1
        versionName = "1.0.0-iq2m"

        ndk {
            abiFilters += listOf("arm64-v8a", "x86_64")
        }

        if (hasNdkAndCmake) {
            externalNativeBuild {
                cmake {
                    cppFlags += listOf("-std=c++17", "-O3")
                    arguments += listOf("-DANDROID_STL=c++_shared")
                }
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    buildFeatures {
        compose = true
    }

    if (hasNdkAndCmake) {
        externalNativeBuild {
            cmake {
                path = file("src/main/cpp/CMakeLists.txt")
            }
        }
    }
}

dependencies {
    // 放入 sherpa-onnx-*.aar 到 app/libs/ 后自动启用真实 VAD/ASR/CAM++/MeloTTS 引擎
    implementation(fileTree(mapOf("dir" to "libs", "include" to listOf("*.aar", "*.jar"))))

    val composeBom = platform("androidx.compose:compose-bom:2025.02.00")
    implementation(composeBom)
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-graphics")
    implementation("androidx.compose.ui:ui-tooling-preview")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-extended")

    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("androidx.lifecycle:lifecycle-viewmodel-compose:2.8.7")
    implementation("androidx.activity:activity-compose:1.10.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.1")

    // 仅用于模型管理中心直连 ModelScope 断点续传下载（听译期零网络请求）
    implementation("com.squareup.okhttp3:okhttp:4.12.0")

    testImplementation("junit:junit:4.13.2")
}
