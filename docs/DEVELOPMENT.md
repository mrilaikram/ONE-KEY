# Development guide

## Local environment

1. Install Flutter/Dart, JDK 17, and Android SDK tools compatible with `android/app/build.gradle.kts`.
2. Clone the repository and install Dart dependencies:

   ```powershell
   git clone https://github.com/mrilaikram/one-key-vault.git
   cd one-key-vault
   flutter pub get
   ```

3. Configure your own Firebase project as described in [Firebase setup](FIREBASE_SETUP.md).
4. Run on a physical Android device or a configured emulator:

   ```powershell
   flutter run
   ```

   An emulator is optional. Android SDK Platform 36 is used for compilation and Android 8/API 26 is the minimum supported version.

## Useful commands

```powershell
dart format lib test
flutter analyze
flutter test
flutter build apk --release
```

`flutter test` runs the repository's local unit tests. Firebase sign-in, live sync, and biometric behavior need a configured Firebase project and an Android device; unit tests do not prove those integrations work.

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
- Avoid logging record contents, password values, recovery secrets, tokens, or decrypted keys.
