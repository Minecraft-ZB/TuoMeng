import java.io.File
import java.util.Properties
import org.gradle.api.GradleException

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

data class ResolvedSigningCredentials(
    val source: String,
    val storeFile: File,
    val storePassword: String,
    val keyAlias: String,
    val keyPassword: String,
)

fun firstNonBlankEnv(vararg names: String): String? {
    for (name in names) {
        val value = System.getenv(name)?.trim()
        if (!value.isNullOrEmpty()) {
            return value
        }
    }
    return null
}

fun resolveKeystoreFile(rawPath: String): File {
    val direct = File(rawPath)
    if (direct.isAbsolute) {
        return direct
    }
    val fromAndroidRoot = rootProject.file(rawPath)
    if (fromAndroidRoot.exists()) {
        return fromAndroidRoot
    }
    val fromAppModule = project.file(rawPath)
    if (fromAppModule.exists()) {
        return fromAppModule
    }
    return fromAndroidRoot
}

fun loadReleaseSigningCredentials(): ResolvedSigningCredentials? {
    // 优先级 1：环境变量（供 CI / 测试签名与正式朋友内测签名物理隔离注入）
    val envKeystorePath = firstNonBlankEnv("TUOMENG_ANDROID_KEYSTORE_PATH")
    if (envKeystorePath != null) {
        val storePassword = firstNonBlankEnv("TUOMENG_ANDROID_STORE_PASSWORD", "STORE_PASSWORD")
        val keyAlias = firstNonBlankEnv("TUOMENG_ANDROID_KEY_ALIAS", "KEY_ALIAS")
        val keyPassword = firstNonBlankEnv("TUOMENG_ANDROID_KEY_PASSWORD", "KEY_PASSWORD")

        val missing = mutableListOf<String>()
        if (storePassword == null) missing.add("TUOMENG_ANDROID_STORE_PASSWORD")
        if (keyAlias == null) missing.add("TUOMENG_ANDROID_KEY_ALIAS")
        if (keyPassword == null) missing.add("TUOMENG_ANDROID_KEY_PASSWORD")
        if (missing.isNotEmpty()) {
            throw GradleException(
                "TUOMENG_ANDROID_KEYSTORE_PATH is set, but required signing env vars are missing: " +
                    missing.joinToString(", ")
            )
        }

        val keystoreFile = resolveKeystoreFile(envKeystorePath)
        if (!keystoreFile.isFile) {
            throw GradleException(
                "Android release keystore file not found at TUOMENG_ANDROID_KEYSTORE_PATH=$envKeystorePath"
            )
        }

        return ResolvedSigningCredentials(
            source = "env",
            storeFile = keystoreFile,
            storePassword = storePassword!!,
            keyAlias = keyAlias!!,
            keyPassword = keyPassword!!,
        )
    }

    // 优先级 2：本地忽略的 android/key.properties（严禁提交到仓库）
    val keyPropertiesFile = rootProject.file("key.properties")
    if (keyPropertiesFile.isFile) {
        val props = Properties()
        keyPropertiesFile.inputStream().use { props.load(it) }

        val rawStorePath = (props.getProperty("storeFile") ?: props.getProperty("keystorePath"))?.trim()
        val storePassword = props.getProperty("storePassword")?.trim()
        val keyAlias = props.getProperty("keyAlias")?.trim()
        val keyPassword = props.getProperty("keyPassword")?.trim()

        val missing = mutableListOf<String>()
        if (rawStorePath.isNullOrEmpty()) missing.add("storeFile")
        if (storePassword.isNullOrEmpty()) missing.add("storePassword")
        if (keyAlias.isNullOrEmpty()) missing.add("keyAlias")
        if (keyPassword.isNullOrEmpty()) missing.add("keyPassword")
        if (missing.isNotEmpty()) {
            throw GradleException(
                "android/key.properties exists, but required fields are missing: " +
                    missing.joinToString(", ")
            )
        }

        val keystoreFile = resolveKeystoreFile(rawStorePath!!)
        if (!keystoreFile.isFile) {
            throw GradleException(
                "Keystore file referenced by android/key.properties does not exist: $rawStorePath"
            )
        }

        return ResolvedSigningCredentials(
            source = "key.properties",
            storeFile = keystoreFile,
            storePassword = storePassword!!,
            keyAlias = keyAlias!!,
            keyPassword = keyPassword!!,
        )
    }

    return null
}

val requireReleaseSigning =
    System.getenv("TUOMENG_REQUIRE_RELEASE_SIGNING")?.trim()?.equals("true", ignoreCase = true) == true
val releaseSigningCredentials = loadReleaseSigningCredentials()

if (requireReleaseSigning && releaseSigningCredentials == null) {
    throw GradleException(
        "TUOMENG_REQUIRE_RELEASE_SIGNING=true, but no Android release signing credentials were provided. " +
            "Set TUOMENG_ANDROID_KEYSTORE_PATH, TUOMENG_ANDROID_STORE_PASSWORD, " +
            "TUOMENG_ANDROID_KEY_ALIAS, and TUOMENG_ANDROID_KEY_PASSWORD (or provide ignored android/key.properties)."
    )
}

android {
    namespace = "io.github.minecraftzb.tuomeng"
    // 与 permission_handler_android 14.2.1 对齐到 android-37.0（带 minorApiLevel = 0，避免 AGP 9.0.1 找不到 android-37）。
    compileSdk = 37
    compileSdkMinor = 0
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // 固定不变的应用标识，确保后续递增版本覆盖安装时保留本地数据与配置。
        applicationId = "io.github.minecraftzb.tuomeng"
        minSdk = maxOf(flutter.minSdkVersion, 24)
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (releaseSigningCredentials != null) {
            create("release") {
                storeFile = releaseSigningCredentials.storeFile
                storePassword = releaseSigningCredentials.storePassword
                keyAlias = releaseSigningCredentials.keyAlias
                keyPassword = releaseSigningCredentials.keyPassword
                enableV1Signing = true
                enableV2Signing = true
            }
        }
    }

    buildTypes {
        release {
            if (releaseSigningCredentials != null) {
                signingConfig = signingConfigs.getByName("release")
                logger.lifecycle(
                    "[TuoMeng] Android release signing configured via ${releaseSigningCredentials.source}."
                )
            } else {
                // 开源贡献者本地未配置发布签名时平滑回退到 debug 签名。
                signingConfig = signingConfigs.getByName("debug")
                logger.lifecycle(
                    "[TuoMeng] Android release signing not configured; falling back to debug signing."
                )
            }
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    implementation("androidx.core:core-ktx:1.15.0")
    testImplementation("junit:junit:4.13.2")
}

flutter {
    source = "../.."
}
