import com.android.build.api.variant.LibraryAndroidComponentsExtension

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)

    // Shift Left 兼容修复：Android SDK Platform 37 起官方包名为 platforms;android-37.0，
    // AGP 9.0.1 遇到插件仅写 compileSdk = 37（如 permission_handler_android 14.2.1）时会查找
    // 不存在的 android-37 目录导致失败。通过官方 AGP Variant API finalizeDsl 在 DSL 锁定前
    // 补齐 compileSdkMinor = 0，确保本地 Docker 与 GitHub Actions CI 稳定构建。
    plugins.withId("com.android.library") {
        if (project.name == "flutter_webrtc") {
            project.apply(from = rootProject.file("screen-capture.gradle"))
        }
        extensions.configure<LibraryAndroidComponentsExtension> {
            finalizeDsl { ext ->
                val sdk = ext.compileSdk
                if (sdk != null && sdk >= 37 && ext.compileSdkMinor == null) {
                    ext.compileSdkMinor = 0
                    logger.lifecycle(
                        "[TuoMeng] Set :${project.name} compileSdkMinor=0 for compileSdk=$sdk (android-$sdk.0)."
                    )
                }
            }
        }
    }
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
