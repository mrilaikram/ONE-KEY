# Development guide

## Local environment

1. Install Flutter/Dart, JDK 17, and Android SDK tools compatible with `android/app/build.gradle.kts`.
2. Clone the repository and install Dart dependencies:

   ```powershell
   git clone https://github.com/mrilaikram/ONE-KEY.git
   cd ONE-KEY
   flutter pub get
   ```

3. Configure your own Firebase project as described in [Firebase setup](FIREBASE_SETUP.md).
4. Run on a physical Android device or a configured emulator:

   ```powershell
   flutter run
   ```

   An emulator is optional. Android SDK Platform 36 is used for compilation and Android 8/API 26 is the minimum supported version.

   Android 8 support includes the attachment picker, camera intent, and FileProvider flow. Attachments use app-private storage and need no broad shared-storage permission. Verify camera and document-open behavior on the physical target phone before distributing a build.

## Useful commands

```powershell
dart format lib test
flutter analyze
flutter test
flutter build apk --release
```

`flutter test` runs the repository's local unit tests. Firebase sign-in, live sync, and biometric behavior need a configured Firebase project and an Android device; unit tests do not prove those integrations work.

The standard release command builds one universal APK at `build/app/outputs/flutter-apk/app-release.apk`. It includes ARMv7, ARM64, and x86_64 libraries, so it works across common Android CPU families at the cost of a larger download. Use `flutter build apk --release --split-per-abi` only when smaller, device-specific APKs are preferred.

Drive uploads and orphan cleanup are user-started from the Home pending-work card or Settings. Android runs the queue in a `dataSync` foreground service and displays an ongoing progress notification. Android 13+ notification permission is requested when the user starts the queue, not on app launch. On Android 15+, this service type has a six-hour-per-day system limit; the app saves unfinished work so the user can resume from One Key after it stops.

## Firebase and local files

Keep the following files local and untracked:

- `android/app/google-services.json`
- `android/local.properties`
- `.firebaserc`
- `android/key.properties` and signing keystores
- `.env` and `.env.*` files

Git ignores these paths. Before staging, review `git status --short` and `git diff --cached --name-only`. Do not use `git add -f` on ignored configuration, credential, or signing files.

## Release signing

The checked-in Gradle script uses the developer's local Android debug signing key for a local release build. This enables installable test APKs but is not an app-store release signing setup. Create and protect a release keystore outside the repository, configure Gradle locally to use it, and store signing passwords in a local ignored file or CI secret store. Do not upload the keystore, its password, or a signed release artifact to source control.

## Code organization

- Put durable vault behavior in `VaultRepository`, not in a screen callback.
- Use `VaultController` for application state and sync lifecycle.
- Keep persisted field type names backward-compatible or provide a migration.
- Make changes to encrypted record schemas and associated data versioned and migration-aware.
- Keep file bytes out of Firebase vault records; store only attachment metadata/Drive IDs there. File bytes in local storage and Drive are intentionally unencrypted.
- Avoid logging record contents, password values, recovery secrets, tokens, or decrypted keys.
