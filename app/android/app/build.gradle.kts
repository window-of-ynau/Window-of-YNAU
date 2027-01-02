import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// release 签名：keystore 与口令由 CI 从 GitHub Secrets 还原到 app/android/key.properties（不进仓库）。
// 本地没有该文件时自动退回 debug 签名，`flutter run --release` 仍然可用。
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties().apply {
    if (keystorePropertiesFile.exists()) {
        FileInputStream(keystorePropertiesFile).use { load(it) }
    }
}
val hasReleaseKeystore = keystorePropertiesFile.exists()

android {
    namespace = "cn.ynau.yunong"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    // 兼容插件原生库（如 sqlite3）按传统方式解压加载，并收敛 APK 仅保留 arm64-v8a。
    packaging {
        jniLibs {
            useLegacyPackaging = true
            // ABI 收敛（#82）：只保留 arm64-v8a，剔除依赖 AAR 中附带的其它 ABI 原生库
            // （如 path_provider_android 传递依赖的 jni 包自带的多 ABI libdartjni.so）。
            excludes += listOf("lib/armeabi-v7a/**", "lib/x86/**", "lib/x86_64/**")
        }
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "cn.ynau.yunong"
        // 只打包 arm64-v8a：体积可控，且 2018 年后的真机基本都是 arm64。
        // 需要模拟器联调时可将 x86_64 加回 abiFilters。
        ndk {
            abiFilters += listOf("arm64-v8a")
        }
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                storeFile = file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            // 有 key.properties 就真签名；没有则退回 debug（本地可用，CI 会用 Secrets 覆盖）
            signingConfig = if (hasReleaseKeystore) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
            // Flutter 默认给 release 打开 shrinkResources；它与 minify 必须同时开/关，
            // 否则 Gradle 直接报 "Removing unused resources requires unused code shrinking"。
            // 这里两个都关（我们的体积主要来自 Flutter 引擎与 .so，资源收缩收益有限）。
            isMinifyEnabled = false
            isShrinkResources = false
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
