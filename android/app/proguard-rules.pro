# live_activities still refers to Firebase, which build.gradle.kts leaves out.
# Its service is removed in the manifest, so nothing calls it.
-dontwarn com.google.firebase.**
