pluginManagement {
    val flutterSdkPath =
        run {
            val properties = java.util.Properties()
            file("local.properties").inputStream().use { properties.load(it) }
            val flutterSdkPath = properties.getProperty("flutter.sdk")
            require(flutterSdkPath != null) { "flutter.sdk not set in local.properties" }
            flutterSdkPath
        }

    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")

    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "9.3.1" apply false
    id("org.jetbrains.kotlin.android") version "2.4.20" apply false
}

include(":app")

// Serial is desktop-only, but Flutter still builds flutter_libserialport for Android, and its
// build script calls jcenter(), which Gradle 9 removed. Build a no-op stub instead. Remove this
// (and android/stubs/) once upstream supports Gradle 9:
// https://github.com/jpnurmi/flutter_libserialport/issues/142
project(":flutter_libserialport").projectDir = file("stubs/flutter_libserialport")
