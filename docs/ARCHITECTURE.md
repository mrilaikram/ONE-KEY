# Architecture

This document describes the code in this repository today. It separates current behavior from ideas that may be useful later so that design proposals are not mistaken for implemented guarantees.

## Runtime structure

```mermaid
flowchart TD
  UI[Flutter screens in lib/main.dart] --> VC[VaultController]
  VC --> VR[VaultRepository]
  VR --> SQLite[(SQLite local encrypted records)]
  VR --> Secure[Flutter Secure Storage]
  VR --> Auth[Firebase Authentication + Google Sign-In]
  VR --> RTDB[(Firebase Realtime Database)]
  VR --> Crypto[VaultCrypto: AES-256-GCM]
  VR --> Drive[Google Drive REST API]
  UI --> Native[Android picker, camera, FileProvider]
  Native --> LocalFiles[(App-private attachment files)]
  VC --> BGPlatform[Drive background method channel]
  BGPlatform --> BGService[Android Drive foreground service]
  BGService --> Drive
  BGService --> Results[(Private local task state and results)]
  Results --> VC
```

- **Presentation:** `lib/main.dart` contains the app shell, routes, screens, dialogs, detail/editor UI, theme controller, and small shared widgets.
- **Application state:** `lib/app/vault_controller.dart` owns app phases, sign-in/restore/setup flow, local save/delete calls, sync state, and bounded retry scheduling. Widgets observe it through Riverpod's `ChangeNotifierProvider`.
- **Domain:** `lib/domain/vault_record.dart` defines `VaultRecord`, typed `VaultField` values, and JSON serialization.
- **Data:** `lib/data/vault_repository.dart` coordinates Google/Firebase auth, SQLite, secure storage, encryption, recovery, and Realtime Database sync.
- **Attachments:** `lib/platform/attachment_platform.dart` and the Android method channel copy multi-selected gallery photos and documents, plus individual camera captures, into the app's private `files/attachments` directory. A field can link to multiple files. `lib/data/drive_attachment_service.dart` uploads/downloads each raw file through Google Drive's resumable API. SQLite tracks each local path and upload status; encrypted vault records hold each attachment's name, MIME type, size, and Drive file ID. Record decoding remains compatible with older single-attachment records.
- **Background Drive work:** `lib/platform/drive_background_platform.dart` connects `VaultController` to Android's `DriveUploadService`. The service runs after the user starts pending work, handles queued uploads and Drive deletions, and posts an ongoing notification with item and percentage progress. It stores task state and results in app-private preferences; the temporary Drive access token is encrypted with Android Keystore AES-GCM before it is persisted. Dart reconciles results with SQLite and the encrypted vault record when the app is open or resumes.
- **Cryptography:** `lib/core/crypto/vault_crypto.dart` creates random values and AES-GCM envelopes. It uses 256-bit AES keys, random 96-bit nonces, and associated data to bind a record envelope to its record ID or bind a wrapped vault key to the Firebase UID.

## Main flows

### Sign-in and opening a vault

1. Firebase Authentication restores a persisted user or starts Google sign-in.
2. The repository looks for this Firebase UID's device-local vault key in secure storage and opens that UID's SQLite database.
3. Records are decrypted locally and shown without waiting for cloud sync.
4. When online, the controller starts background synchronization. Google sign-in identifies the account; it does not by itself decrypt a vault on a new device.

The Google server OAuth client ID can be supplied with the `GOOGLE_WEB_CLIENT_ID` Dart define. It is not stored in source. A valid Android Firebase configuration must also be installed locally.

### Save and reveal

1. A record is serialized to JSON and encrypted with AES-GCM using the random vault key.
2. SQLite receives the record ID, timestamp, nonce, ciphertext, authentication tag, and backup timestamp. The record content itself is not stored there in plaintext.
3. The in-memory record list updates, and the controller starts a sync attempt without blocking the page transition.
4. Standard fields can be read and copied after the account/vault session is open. Protected fields stay masked until the One Key password or an available device biometric succeeds.

The One Key password is a local UI access verifier. It does not derive the vault encryption key and does not independently encrypt records. The vault key is already available to the open app session so ordinary fields can remain quick to access. This distinction is important when evaluating the app's security limits.

### Recovery

- New vault setup creates a random 256-bit vault key and a separate random 256-bit recovery secret.
- The recovery secret wraps the vault key with AES-GCM. The wrapped-key envelope is synced to Firebase.
- Restore always asks the user to enter the recovery key; Settings never supplies the key to restore automatically. After initial setup or manual restore, Android secure storage retains the original key only so the user can opt in to a one-confirmation plaintext Firebase backup.
- The key is not uploaded automatically. Settings checks the cloud email/key fields to show backup status and offers a confirmation to save the exact recovery key with the signed-in email in plaintext under `users/{firebaseUid}/vault/accountRecovery`. Firebase project administrators can read that data. Settings does not offer a removal action.
- If the local device key is lost and the Firebase account recovery copy is unavailable, the encrypted cloud copy needs a valid recovery secret to be opened.
- The restore screen does not expose a reset/delete-vault action.

### Cloud data and synchronization

The owner-scoped Realtime Database path is:

```text
users/{firebaseUid}/vault/
  generation
  recoveryEnvelope/
  accountRecovery/                 # optional plaintext backup, user opt-in only
    email
    recoveryKey
    backupEnabled
  records/{opaqueRecordId}/
    updatedAt
    nonce
    ciphertext
    mac
  recordIndex/{opaqueRecordId}: updatedAt
```

The local SQLite table also holds an opaque record ID and an upload timestamp. A save is encrypted and stored locally first; synchronization then uploads pending records, fetches newer timestamps, and updates the pending-backup count. The controller retries failed background sync with increasing delays.

Titles, categories, labels, and values are inside the encrypted record payload. Firebase still sees the account UID, opaque record IDs, timestamps, ciphertext sizes, and recovery-envelope metadata. The current merge strategy compares update timestamps; it does not provide a user-facing conflict merge for two simultaneous edits to the same record.

If the user confirms the optional recovery backup, its email and recovery key are plaintext in the same UID-protected branch. Firebase rules restrict other app accounts, but project administrators can read this secret. Settings checks the presence of both cloud fields, including on a newly installed device, but never displays the key or uses it to restore. The user's attachment bytes are stored separately in Google Drive without encryption; only the attachment metadata and Drive ID are inside the encrypted record.

### Attachment lifecycle

1. Android's system picker can return several photo or document content URIs at once; the camera app returns one captured image. One Key copies the selected bytes to its private `files/attachments` directory; no broad storage permission is requested.
2. The user sees which Google account will receive the file and can upload it, keep it locally for later, or cancel the selection.
3. During Google sign-in setup, One Key requests the narrow Google Drive `drive.file` scope and requires the Drive email to match the sign-in email. Existing grants are reused silently; Google may ask again if access is revoked or unavailable. Uploads go into a Drive folder named `One Key`; progress is shown in the editor and Settings.
4. If the user keeps the file locally or chooses a file while offline, One Key stores a pending status. The Home card and Settings list pending files; the user starts the upload when ready. Settings also lists pending files and upload progress.
5. A detail opens a local copy directly. If only the Drive copy exists on this phone, the detail offers a download into One Key's private attachment directory. Images can be previewed full-screen and shared; documents can be opened with an installed app or shared.
6. When pending uploads or cleanup jobs exist, the Home card shows queue counts and a **Start** action. Starting work checks internet reachability, requests Android notification permission if required (Android 13+), prepares the Drive task list, and starts the foreground service. Drive account selection is not triggered by opening the app; an explicit Drive action may ask for consent again if the grant is missing or revoked.
7. The Android notification reports the current task and upload percentage while the app is backgrounded or the screen is off. The service stores success and failure results locally. When One Key is open or resumes, the controller attaches successful Drive IDs to the encrypted record, marks failures retryable, acknowledges processed results, and syncs changed vault records to Firebase. If the service stops before the queue completes, pending tasks can be started again from One Key.

The service is declared as Android's `dataSync` foreground-service type and starts from a visible user action. Android 15 and newer impose a cumulative six-hour-per-day limit on `dataSync` foreground services. One Key stops and preserves its unfinished queue when Android calls the timeout callback; the user can reopen the app and start pending work again. See [Android foreground-service timeouts](https://developer.android.com/develop/background-work/services/fgs/timeout).

File bytes remain unencrypted both in app-private storage and in Google Drive. Replacing/removing a field or deleting a detail queues its unreferenced Drive file for deletion after Firebase confirms the updated vault. Offline deletions are kept in SQLite and retried later. After a successful sync, One Key compares the `One Key` folder with the current encrypted-vault attachment links and removes orphaned app files. Local copies are deleted when no longer linked; linked files remain available offline.

Firebase Realtime Database persistence and a 50 MB local cache are enabled before references are created. The app keeps a live `.info/connected` listener, restarts the native RTDB connection after Firebase sign-in or a transient write failure, retries disconnected sync with backoff, and checks/reconnects on app resume. The local SQLite store and secure-storage key are also required for the normal offline-first path.

## Extension points

- Keep widgets focused on presentation; put new vault operations in `VaultController` and persistence/sync details in `VaultRepository`.
- Add fields through the typed domain model and keep its JSON reader tolerant of older payloads where feasible.
- Version envelope formats and associated-data strings when making incompatible cryptographic changes. A migration must preserve restore of existing encrypted backups.
- Add integration coverage for multi-device sync and Firebase rules before changing sync conflict behavior.
