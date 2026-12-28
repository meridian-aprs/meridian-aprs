import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Minimum background fetch interval — supplements VoIP mode keepalive so
    // iOS delivers background fetch opportunities more frequently.
    UIApplication.shared.setMinimumBackgroundFetchInterval(
      UIApplication.backgroundFetchIntervalMinimum
    )
    excludeFromBackup()
    // The map file may not exist until the first map is shown.
    NotificationCenter.default.addObserver(
      forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
    ) { [weak self] _ in self?.excludeFromBackup() }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// Keeps map data, which can be downloaded again, out of iCloud and computer
  /// backups. `install_id` must stay behind too: see lib/services/restore_check.dart.
  private func excludeFromBackup() {
    guard
      let folder = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask
      ).first
    else { return }
    for name in ["maplibre_native.db", "install_id"] {
      var file = folder.appendingPathComponent(name)
      guard FileManager.default.fileExists(atPath: file.path) else { continue }
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      do {
        try file.setResourceValues(values)
      } catch {
        NSLog("Could not exclude \(name) from backup: \(error)")
      }
    }
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
  }
}
