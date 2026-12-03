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
```

- **Presentation:** `lib/main.dart` contains the app shell, routes, screens, dialogs, detail/editor UI, theme controller, and small shared widgets.
- **Application state:** `lib/app/vault_controller.dart` owns app phases, sign-in/restore/setup flow, local save/delete calls, sync state, and bounded retry scheduling. Widgets observe it through Riverpod's `ChangeNotifierProvider`.
- **Domain:** `lib/domain/vault_record.dart` defines `VaultRecord`, typed `VaultField` values, and JSON serialization.
- **Data:** `lib/data/vault_repository.dart` coordinates Google/Firebase auth, SQLite, secure storage, encryption, recovery, and Realtime Database sync.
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
- The recovery secret wraps the vault key with AES-GCM. Only the encrypted envelope is synced to Firebase.
- The user must keep the recovery secret outside the account and device. On a new device, Google sign-in identifies the account and the recovery secret unwraps the vault key locally.
- Losing both the existing device key and the recovery secret makes the encrypted cloud copy unrecoverable.
- Resetting the vault is destructive to the prior encrypted cloud vault and creates a new key and recovery secret.

### Cloud data and synchronization

The owner-scoped Realtime Database path is:

```text
users/{firebaseUid}/vault/
  generation
  recoveryEnvelope/
  records/{opaqueRecordId}/
    updatedAt
    nonce
    ciphertext
    mac
  recordIndex/{opaqueRecordId}: updatedAt
```

The local SQLite table also holds an opaque record ID and an upload timestamp. A save is encrypted and stored locally first; synchronization then uploads pending records, fetches newer timestamps, and updates the pending-backup count. The controller retries failed background sync with increasing delays.

Titles, categories, labels, and values are inside the encrypted record payload. Firebase still sees the account UID, opaque record IDs, timestamps, ciphertext sizes, and recovery-envelope metadata. The current merge strategy compares update timestamps; it does not provide a user-facing conflict merge for two simultaneous edits to the same record.

Firebase Realtime Database's SDK persistence is enabled during Firebase initialization. The local SQLite store and secure-storage key are also required for the normal offline-first path.

## Extension points

- Keep widgets focused on presentation; put new vault operations in `VaultController` and persistence/sync details in `VaultRepository`.
- Add fields through the typed domain model and keep its JSON reader tolerant of older payloads where feasible.
- Version envelope formats and associated-data strings when making incompatible cryptographic changes. A migration must preserve restore of existing encrypted backups.
- Add integration coverage for multi-device sync and Firebase rules before changing sync conflict behavior.
