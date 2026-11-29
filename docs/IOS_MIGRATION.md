# iOS Migration & Live Links

## Cumulative live links (one place)

| What | URL |
|---|---|
| **Web app (Lighthouse target)** | https://safesphere-backend-c4fs.onrender.com/ |
| API health | https://safesphere-backend-c4fs.onrender.com/health |
| Liveness probe | https://safesphere-backend-c4fs.onrender.com/healthz |
| Guardian live-trip page | `https://safesphere-backend-c4fs.onrender.com/?session=<id>&token=<token>` (or `/track`) |
| Privacy policy (Play Store / DPDP) | https://safesphere-backend-c4fs.onrender.com/privacy |
| API root | https://safesphere-backend-c4fs.onrender.com/api/v1 |
| WebSocket | `wss://safesphere-backend-c4fs.onrender.com/ws/sos` |

GitHub: https://github.com/tigerkun/app.hackathon (branch `main`)

## iOS status

The codebase is ~95% portable already — Flutter, all plugins
(`geolocator`, `local_auth`, `flutter_secure_storage`, `image_picker`,
`sensors_plus`, `share_plus`, `url_launcher`, `flutter_map`) support iOS.

### Done in this pass

- `ios/Runner/Info.plist`: added `NSCameraUsageDescription`,
  `NSPhotoLibraryUsageDescription`, `NSMicrophoneUsageDescription`,
  `UIBackgroundModes` (`location`, `fetch`). Location + FaceID keys
  already existed.

### Known platform gaps (by design, degrade honestly)

- **Volume-key SOS** (`volume_controller`): Android-only. iOS cannot
  intercept hardware volume buttons — shake-to-SOS (accelerometer via
  `sensors_plus`) still works, and `gesture_service.dart` already
  degrades gracefully (`_volumeAvailable = false`).
- **Background location tracking**: works on iOS only with "Always"
  authorization + `UIBackgroundModes location`; free provisioning
  supports it but Apple review is stricter. Verify on device.
- **Fake-call screen**: pure UI, works everywhere.
- **Flutter web**: WASM build blocked by `flutter_secure_storage_web`
  legacy `dart:html` imports — JS build works fine (already deployed).

### To build on a Mac

```bash
cd frontend
flutter pub get
cd ios && pod install && cd ..
# Xcode: ios/Runner.xcworkspace → Runner → Signing & Capabilities
# → Team: your Apple ID (free "Personal Team" = 7-day expiry)
flutter run            # debug on connected iPhone
flutter build ipa --release \
  --dart-define=SAFESPHERE_API_URL=https://safesphere-backend-c4fs.onrender.com
```

Free Apple ID provisioning expires every 7 days — re-run `flutter run`
to refresh. Paid Apple Developer Program ($99/yr) needed for
TestFlight/App Store and longer-lived installs.

### iOS-specific checks before release

- [ ] `pod install` resolves all plugins (volume_controller has iOS impl? — verify; if not, guard import)
- [ ] Location "Always" permission prompt copy makes sense for a safety app
- [ ] Background tracking battery impact documented for App Store review
- [ ] `ITSAppUsesNonExemptEncryption` plist key if using HTTPS-only (usually `false`)
- [ ] App icons: `ios/Runner/Assets.xcassets/AppIcon.appiconset` — replace Flutter default
