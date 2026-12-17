# Flutter
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.**  { *; }
-keep class io.flutter.util.**  { *; }
-keep class io.flutter.view.**  { *; }
-keep class io.flutter.**  { *; }
-keep class io.flutter.plugins.**  { *; }
-keep class com.media_kit.** { *; }
-keep class com.open_filex.** { *; }

# xCrash — local native crash tombstone capture
-keep public class xcrash.** { *; }
-dontwarn xcrash.**
-keep class com.receive_sharing_intent.** { *; }
-dontwarn io.flutter.embedding.**
-dontwarn com.media_kit.**

# audio_service — keep all classes needed for MediaBrowserService and notification
-keep class com.ryanheise.audioservice.** { *; }
-keep class com.ryanheise.** { *; }
-dontwarn com.ryanheise.**

# audio_session — keep audio focus classes
-keep class com.ryanheise.audiosession.** { *; }
-dontwarn com.ryanheise.audiosession.**

# device_info_plus
-keep class dev.fluttercommunity.plus.device_info.** { *; }
-dontwarn dev.fluttercommunity.plus.device_info.**

# AndroidX Media / MediaBrowserServiceCompat — must not be obfuscated
-keep class androidx.media.** { *; }
-keep class android.support.v4.media.** { *; }
-dontwarn androidx.media.**

# smbj SMB client
-keep class com.hierynomus.smbj.** { *; }
-keep class com.hierynomus.mssmb2.** { *; }
-keep class com.hierynomus.mstype.** { *; }
-keep class com.hierynomus.protocol.** { *; }
-keep class com.hierynomus.security.** { *; }
-dontwarn com.hierynomus.**

# BouncyCastle
-keep class org.bouncycastle.** { *; }
-dontwarn org.bouncycastle.**

# smbj transitive dependency mbassy event bus references javax.el.* classes that do not
# exist on Android. These classes are only used by the EL expression parsing feature and
# are never exercised by SMB operations, so they can be safely ignored.
-dontwarn javax.el.**
-dontwarn net.engio.mbassy.**
-keep class net.engio.mbassy.** { *; }

# JSch SSH/SFTP client — keep everything (its ciphers are loaded via Class.forName reflection;
# obfuscation would break them)
-keep class com.jcraft.jsch.** { *; }
-dontwarn com.jcraft.jsch.**

# Pdfium (barteksc pdfium-android) — JNI native methods must be kept under R8, otherwise the
# release APK crashes at runtime with UnsatisfiedLinkError. Also keep the native package
# name com.shockwave.pdfium.
-keep class com.github.barteksc.pdfium.** { *; }
-keep class com.shockwave.pdfium.** { *; }
-keep class com.shockwave.pdfium.util.** { *; }
-keepclasseswithmembernames class * { native <methods>; }
-dontwarn com.github.barteksc.pdfium.**
-dontwarn com.shockwave.pdfium.**
