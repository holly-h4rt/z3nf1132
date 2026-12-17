allprojects {
    repositories {
        maven { url = uri("https://mirrors.tuna.tsinghua.edu.cn/flutter/download.flutter.io") }
        maven { url = uri("https://storage.googleapis.com/download.flutter.io") }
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
}
subprojects {
    project.evaluationDependsOn(":app")
}

// flutter_avif_android 3.1.0 upstream packaging defect (already the latest on pub, no upgrade path):
// The same com.teknorota.flutter_avif.FlutterAvifPlugin is packaged twice with identical
// implementations —
//   android/src/main/java/com/teknorota/flutter_avif/FlutterAvifPlugin.java
//   android/src/main/kotlin/com/teknorota/flutter_avif/FlutterAvifPlugin.kt
// Older AGP silently ignored the extra Java file; starting with AGP 8.9+ both source sets
// are compiled and the Kotlin side reports "Redeclaration: class FlutterAvifPlugin", causing
// `flutter build apk` to fail (this project on AGP 9.1.1 always hits it).
// Here we narrow the Java source set to only src/main/kotlin: keep the Kotlin implementation
// that is actually registered as pluginClass and drop the redundant Java copy. Both are the
// same getPlatformVersion stub; AVIF decoding goes through the native Rust library and does
// not pass through them, so behaviour is unchanged. Remove this block once upstream fixes it.
subprojects {
    if (project.name == "flutter_avif_android") {
        project.plugins.withId("com.android.library") {
            project.extensions.configure<com.android.build.gradle.LibraryExtension> {
                sourceSets.getByName("main") {
                    java.setSrcDirs(listOf("src/main/kotlin"))
                }
            }
        }
    }
}

subprojects {
    if (project.name != "app") {
        project.plugins.withId("com.android.library") {
            project.extensions.configure<com.android.build.gradle.LibraryExtension> {
                compileSdk = 37
                compileOptions {
                    sourceCompatibility = JavaVersion.VERSION_17
                    targetCompatibility = JavaVersion.VERSION_17
                }
            }
        }
        project.afterEvaluate {
            project.plugins.withId("com.android.library") {
                project.extensions.configure<com.android.build.gradle.LibraryExtension> {
                    // AGP 9: some plugins (e.g. flutter_avif_android hard-codes compileSdkVersion 31)
                    // overwrite compileSdk after the withId callback; force it to 37 in afterEvaluate
                    // (same as the app module, and required for the API 37 constants used by
                    // permission_handler_android).
                    compileSdk = 37
                    compileOptions {
                        sourceCompatibility = JavaVersion.VERSION_17
                        targetCompatibility = JavaVersion.VERSION_17
                    }
                }
            }
            // Double insurance: even if the source-set narrowing above is later overridden by
            // a plugin, ensure that neither javac nor kotlinc ever sees the extra
            // FlutterAvifPlugin.java, eliminating the Redeclaration at the compilation entry.
            if (project.name == "flutter_avif_android") {
                project.tasks.withType<JavaCompile>().configureEach {
                    exclude("**/FlutterAvifPlugin.java")
                }
                project.tasks.withType<org.jetbrains.kotlin.gradle.tasks.KotlinJvmCompile>().configureEach {
                    exclude("**/FlutterAvifPlugin.java")
                }
            }
            project.tasks.withType<JavaCompile>().configureEach {
                sourceCompatibility = "17"
                targetCompatibility = "17"
            }
            project.tasks.withType<org.jetbrains.kotlin.gradle.tasks.KotlinJvmCompile>().configureEach {
                compilerOptions {
                    jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
                }
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
