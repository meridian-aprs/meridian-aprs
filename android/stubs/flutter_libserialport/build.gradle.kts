// No-op stand-in for flutter_libserialport's Android build. See settings.gradle.kts.
plugins {
    id("com.android.library")
}

android {
    namespace = "org.sigrok.flutter_libserialport"
    compileSdk = 36

    defaultConfig {
        minSdk = 24
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}
