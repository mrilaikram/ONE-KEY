# Changelog

## Drive Attachments Update · December 4, 2026

One Key now keeps the documents and photos that belong with your personal details close at hand, with optional Google Drive backup for when you need them on another device.

### Add the files that complete a detail

- Add one or several photos or documents to a field.
- Select existing photos from your gallery or capture a new photo with your phone's camera.
- Choose one or several documents with Android's file picker.
- Keep the original files in One Key's app-private storage on your phone.

### Find and use attachments from the detail

- See image previews alongside the information they belong to, and open images full screen.
- Open documents with an app installed on your phone or share them directly.
- Download a Drive-only file back into One Key when you need a local copy.
- Attach multiple files to the same field, so related scans and photos stay together.

### Back up and manage files in Google Drive

- Connect the Drive account that matches your One Key sign-in account during setup.
- One Key stores attachments in a folder named `One Key` in that user's Drive.
- Files are saved locally first. If you're offline, keep working and start the pending backup when you're connected.
- See pending uploads and cleanup on the Home card. Start the queue when you're ready and follow item-by-item percentage progress in an Android notification, including while One Key is in the background.
- Replacing or removing an attachment queues its old Drive copy for cleanup; pending cleanup can run with the same Home action.

### Built for everyday Android use

- Supports Android 8.0 (API 26) and newer.
- The standard release build is one universal APK for ARMv7, ARM64, and x86_64 devices. See the [development guide](docs/DEVELOPMENT.md) to build it locally.

### File privacy

Attachment bytes are not encrypted by One Key, either on the phone or in Google Drive. Drive access and sharing follow the user's Google account settings. The attachment metadata and Drive file IDs are stored inside the encrypted vault record. Read the [security model](docs/SECURITY_MODEL.md) before using real personal files.

### Developer notes

The Android host now includes a foreground `dataSync` service for user-started Drive uploads and cleanup. It keeps queue state and results in app-private storage, encrypts the temporarily persisted Drive access token with Android Keystore, and reconciles task results with the vault when the app is open or resumes. Android 15+ applies a six-hour-per-day limit to this service type; One Key preserves unfinished tasks for a user-triggered retry. See [Architecture and data flow](docs/ARCHITECTURE.md).
