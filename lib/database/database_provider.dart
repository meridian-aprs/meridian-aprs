/// Opens the app's database. The browser has its own version, since the native
/// one needs `dart:ffi`, which stops the web app from compiling (#214).
library;

export 'database_provider_native.dart'
    if (dart.library.js_interop) 'database_provider_web.dart';
