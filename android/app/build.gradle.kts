import java.io.FileInputStream
import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android Gradle plugin.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties()
val hasReleaseKeystore = keystorePropertiesFile.exists()
if (hasReleaseKeystore) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}
// CI unsigned build: ORG_GRADLE_PROJECT_unsignedBuild=true makes Gradle expose the
// "unsignedBuild" project property, which suppresses signing for the release variant.
val unsignedBuild = project.hasProperty("unsignedBuild")

android {
    namespace = "com.n1g31.z3nf113"
    // compileSdk=37: permission_handler_android / receive_sharing_intent require compileSdk ≥ 37;
    // AGP 9.1.1+ officially supports API 37 (with Gradle 9.3.1).
    compileSdk = 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                keyAlias = keystoreProperties["keyAlias"] as String?
                keyPassword = keystoreProperties["keyPassword"] as String?
                storeFile = keystoreProperties["storeFile"]?.let { file(it) }
                storePassword = keystoreProperties["storePassword"] as String?
            }
        }
    }

    defaultConfig {
        // applicationId was changed from com.sequl.zenfile2 to com.n1g31.z3nf113: the old
        // version cannot be upgraded in-place and will install as a new app.
        // **This package name must be kept long-term**; changing it again would force users
        // to do a fresh install and lose their data.
        applicationId = "com.n1g31.z3nf113"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        resourceConfigurations.addAll(listOf("en"))
        // arm64-v8a only: this build targets 64-bit ARM devices exclusively.
        // CI also passes --target-platform android-arm64; abiFilters additionally
        // drops any non-arm64 native libraries pulled in by dependencies.
        ndk {
            abiFilters.clear()
            abiFilters.add("arm64-v8a")
        }
    }

    buildTypes {
        release {
            signingConfig = when {
                unsignedBuild -> null
                hasReleaseKeystore -> signingConfigs.getByName("release")
                else -> signingConfigs.getByName("debug")
            }
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }

    lint {
        // Disable lintVital checks for release: under AGP 9, lintVitalAnalyzeRelease fails
        // repeatedly on Windows because the lint cache jar is locked by real-time scanning
        // (FileSystemException "The process cannot access the file because it is being used
        // by another process"). Lint is a static check and does not affect the APK output
        // or functionality.
        checkReleaseBuilds = false
    }

    packaging {
        jniLibs.useLegacyPackaging = false
        // OSGi metadata is irrelevant to the Android runtime; exclude it when multiple
        // dependencies ship the same files. Both mwiede/jsch (2.28.7) and the project's
        // existing bcprov-jdk18on carry these files; without the excludes,
        // mergeReleaseJavaResource fails due to "multiple sources for the same path".
        resources.excludes.add("META-INF/versions/9/OSGI-INF/MANIFEST.MF")
        resources.excludes.add("META-INF/versions/11/OSGI-INF/MANIFEST.MF")
        resources.excludes.add("META-INF/versions/15/OSGI-INF/MANIFEST.MF")
        resources.excludes.add("META-INF/versions/17/OSGI-INF/MANIFEST.MF")
    }


}

kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
    }
}

flutter {
    source = "../.."
}

dependencies {
    implementation("dev.rikka.shizuku:api:13.1.5")
    implementation("dev.rikka.shizuku:provider:13.1.5")
    implementation("androidx.fragment:fragment:1.8.9")
    // SMB support (smbj pulls BouncyCastle bcprov-jdk15on transitively for NTLMSSP)
    // ≥0.14.0 fixes upstream #792: anonymous/guest sessions skip setSessionKey, and when
    // the server does not set the IS_NULL/IS_GUEST flags as specified, SMB 3.x deriveKeys()
    // calls getEncoded() on a null sessionKey and throws NPE (Key.getEncoded() on a null
    // object reference) — the symptom is "the server accepted the anonymous login but the
    // client reports a connection failure".
    implementation("com.hierynomus:smbj:0.15.0")
    // Share enumeration uses the in-house DCE/RPC implementation in SmbService
    // (see listSharesViaLegacyRpc); the rapid7 dcerpc client was removed because it
    // was the only consumer of com.google.guava and added ~3 MB to the APK.
    // xCrash: in-process native crash capture; local tombstones for analysis without USB
    // (e.g. cloud phones).
    implementation("com.iqiyi.xcrash:xcrash-android-lib:3.1.0")
    // Native SSH/SFTP (JSch): crypto goes through Android JCE/OpenSSL hardware acceleration,
    // breaking the pure-Dart encryption throughput ceiling.
    //
    // Important: the official com.jcraft:jsch stopped at 0.1.55 (2018-11) and supports neither
    // rsa-sha2-256/512 nor ED25519 / OpenSSH-v1 private key formats. OpenSSH 8.8+ disables
    // ssh-rsa (SHA-1) by default. The result is handshake failure against newer servers
    // (Algorithm negotiation fail / Auth fail / invalid privatekey); after connect() throws,
    // the code silently falls back to dartssh2 (pure-Dart crypto, ~2 MB/s ceiling) — this is
    // the root cause of "some users only get ~2 MB/s on SFTP upload".
    //
    // Switch to the community-maintained mwiede/jsch fork: it keeps the com.jcraft.jsch
    // package name and full API (drop-in replacement) and already supports the modern
    // algorithms (rsa-sha2-*, ed25519, curve25519, OpenSSH-v1 private keys). Note that this
    // fork disables ssh-rsa by default, so SshSftpService.connect explicitly lists both
    // old and new algorithms for compatibility with older servers (see comments in
    // SshSftpService).
    implementation("com.github.mwiede:jsch:2.28.9")
}
