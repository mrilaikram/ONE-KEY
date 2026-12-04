# One Key

One Key is an Android vault for everyday personal information and protected credentials. It is built with Flutter and is designed for offline-first use: ordinary details are available quickly after account restore, while sensitive credential fields require the device-specific One Key password or an enrolled biometric before they are shown.

## New: photos and documents with your details

Add multiple photos or documents to any detail field. Choose files from your phone or take a photo, then preview, open, share, or download them when needed. Optional Google Drive backup stores files in your own `One Key` folder. Start pending uploads or cleanup from the Home card and follow progress in an Android notification. See [What's New](CHANGELOG.md) for the full feature update.

> **Project status:** active development. This repository is a public development project, not a security-audited password manager. Read the [security model](docs/SECURITY_MODEL.md) before storing real secrets or deploying your own Firebase project.

## What it does

- Stores regular information such as addresses, identity numbers, contact details, and notes.
- Stores protected values such as passwords and other credentials; protected fields are masked and gated before reveal or copy.
- Uses Google sign-in with Firebase Authentication to identify the account.
- Encrypts vault records locally and before Realtime Database backup.
- Supports offline local reads and writes, with visible pending-backup state and retrying cloud sync.
- Uses a high-entropy recovery key to restore the encrypted vault on a new device.
- Supports dark and light themes, categories, search, copy actions, and expandable long details.
- Saves multiple image and document attachments on each matching field in One Key's private app storage. The Android picker supports multi-select for gallery photos and documents; camera capture adds one photo at a time. Files can be previewed, opened, shared, downloaded, and queued for upload to the user's `One Key` Google Drive folder.
- Shows pending Drive uploads and cleanup on the Home card. The user starts queued work explicitly; an Android foreground notification displays progress while the app is in the background or the screen is off.
- Offers a one-confirmation Settings action to upload the original recovery key and account email to Firebase without encryption; this backup is off unless the user chooses it.
- Targets Android 8.0 (API 26) and newer.

The One Key device password is separate from Google and the phone unlock PIN. It gates protected-field access in the app. Biometrics are an alternate access method where enrolled and supported. The password is not a cloud account password.

Attachment bytes are not encrypted. One Key keeps on-device copies in app-private storage and uploads them to a `One Key` Drive folder after Drive access is granted during setup. One Key requires the Drive email to match the sign-in email and silently restores that selection on later launches. When an attachment is removed, Drive deletion is queued until the vault sync succeeds; offline operations are retried later. The record metadata and Drive file ID remain part of the encrypted vault record. A plaintext recovery-key backup is optional and requires one confirmation in Settings; Firebase project administrators can read it if enabled. See the [security model](docs/SECURITY_MODEL.md).

## Quick start

### Requirements

- Flutter and Dart versions allowed by [`pubspec.yaml`](pubspec.yaml)
- Android SDK Platform 36 and Android build tools
- JDK 17
- A Firebase project configured for the Android application ID `com.onekey.vault` (required for sign-in and cloud sync)

### Configure Firebase first

Create a Firebase project and follow [Firebase setup](docs/FIREBASE_SETUP.md). The Firebase Android client configuration is intentionally not in this repository. Put your own `google-services.json` at `android/app/google-services.json`; Git ignores this file. Never add a Firebase Admin SDK service-account key or a signing key to the project.

### Build and run

```powershell
flutter pub get
flutter run
```

If your Firebase project needs an explicit Google web OAuth client ID, pass it at build time instead of editing the source:

```powershell
flutter run --dart-define=GOOGLE_WEB_CLIENT_ID=your-web-client-id.apps.googleusercontent.com
```

For a local release APK:

```powershell
flutter build apk --release
```

The APK is created at `build/app/outputs/flutter-apk/app-release.apk`. The current Gradle setup uses the machine's debug signing key for local release builds. Configure a private release key before publishing; never commit a keystore or `android/key.properties`.

The standard command creates a universal APK with ARMv7, ARM64, and x86_64 libraries. It is larger than an ABI-specific package. See [What's New](CHANGELOG.md) for attachment and background Drive details.

## Project guide

- [Architecture and data flow](docs/ARCHITECTURE.md)
- [Firebase project setup and rules](docs/FIREBASE_SETUP.md)
- [Security model and known limits](docs/SECURITY_MODEL.md)
- [Development guide](docs/DEVELOPMENT.md)
- [Contribution guide](CONTRIBUTING.md)
- [Security reporting](SECURITY.md)
- [License](LICENSE)

## Repository layout

```text
lib/
  app/                 Application state and vault workflows
  core/crypto/         AES-GCM envelope helpers
  data/                SQLite, secure storage, Firebase, and sync repository
  domain/              Vault records and typed fields
  main.dart            Flutter screens, routing, and theme setup
android/               Android host, manifest, launcher resources, Gradle config
assets/branding/       Logo and product-flow assets
docs/                  Architecture, Firebase, security, and development docs
test/                  Unit tests
database.rules.json    Owner-scoped Realtime Database rules
```

## Security and configuration hygiene

The repository excludes Firebase client configuration, local SDK paths, release keys, local environment files, and build artifacts. Firebase client IDs and API keys are project-specific configuration, not server credentials, but they are still supplied locally so each developer uses their own Firebase project. Firebase rules and client-side encryption must both be configured correctly; neither replaces the other.

Please report vulnerabilities privately as described in [SECURITY.md](SECURITY.md). Do not include real recovery keys, vault exports, credentials, Firebase service-account files, or private keystores in issues or pull requests.
