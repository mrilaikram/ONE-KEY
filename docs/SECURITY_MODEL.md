# Security model

One Key protects vault record confidentiality with client-side encryption and restricts cloud paths by Firebase UID. It is still an application in active development and has not had an independent security audit. Do not treat the current build as a guarantee against a compromised phone, modified app, or determined attacker.

## Data and where it lives

| Data | Device | Firebase |
| --- | --- | --- |
| Record titles, categories, labels, and values | Encrypted in SQLite; decrypted in the open app session | Encrypted record envelope only |
| Vault encryption key | Flutter Secure Storage; held in memory while the vault is open | Never uploaded in plaintext |
| Recovery secret and account email | Shown once during setup; not retained for automatic restore | Not stored by default; optional plaintext copy at `users/{uid}/vault/accountRecovery` after explicit Settings consent |
| Wrapped vault key | Cached in secure storage | AES-GCM recovery envelope |
| Attachment bytes | Plain file in app-private `files/attachments` storage | Plain file in the user's Google Drive `One Key` folder |
| Attachment metadata and Drive file ID | Part of encrypted record in SQLite | Part of encrypted record envelope |
| Attachment upload state and local path | SQLite attachment table | Not synced separately |
| One Key device-password verifier | Flutter Secure Storage | Not synced |
| Firebase account UID, record IDs, update times, ciphertext sizes | Local metadata | Visible to Firebase and used for access/sync |
| Google sign-in and Drive tokens | Managed by Firebase/Google SDKs; an active Drive token is encrypted with Android Keystore before the background service persists it | Not copied into vault records or Firebase |
| Drive background task queue and results | App-private Android preferences; attachment bytes remain in app-private files | Not synced as a separate queue; successful Drive IDs are reconciled into the encrypted vault record |

The repository does not need a Firebase Admin service-account key. The Android `google-services.json`, OAuth client ID override, local SDK paths, and signing files are developer-specific and are ignored by Git.

## Encryption and access gates

- Each vault has a random 256-bit data key.
- Record envelopes use AES-256-GCM with a fresh 96-bit nonce and record-specific associated data.
- The one random 256-bit recovery secret wraps the data key with AES-GCM and UID-specific associated data. It is created once for the vault and is not replaced by normal sync, restore, or device-password changes.
- Restore always requires the user to enter the recovery secret; the app never fills it into the restore flow from local storage or Firebase. Android secure storage retains the original key after setup or manual restore only so the user can opt in with one confirmation to upload it and their email to Firebase in plaintext. Settings checks whether both cloud fields exist, including after reinstall, without displaying the key. Firebase project administrators can read the optional plaintext copy; Firebase UID rules do not protect it from them. Settings does not offer an option to remove it.
- Existing vaults keep their current recovery envelope and key; sync does not generate a replacement recovery secret or rewrap the vault key.
- Google Drive access is requested during account setup using the `drive.file` scope. One Key saves the selected email and silently restores the same Google account on later launches. Settings and background uploads do not open the account chooser; a consent prompt can appear only if Drive access was skipped or revoked. One Key rejects a Drive account whose email does not match the Google sign-in email.
- The foreground Drive service receives an access token only for a user-started transfer. It encrypts the persisted token with an Android Keystore AES-GCM key and removes it when the queue finishes. The task queue is stored in app-private preferences; file bytes remain unencrypted. The ongoing Android notification does not display the attachment filename.
- Device-local records and their key are stored through the SQLite and Flutter Secure Storage Android plugins. Android's backing and hardware protections vary by device.
- The One Key password is checked using a salted PBKDF2 verifier stored locally. It is separate from Google credentials and the phone screen-lock PIN. This verifier gates protected-field display in the UI; it is not the vault data-encryption key.
- Biometrics are an alternate UI gate for protected values when the platform reports an enrolled biometric. The Android OS and device vendor provide the biometric implementation.
- Firebase Realtime Database rules grant each signed-in UID access only to `users/{uid}`. Rules provide authorization; encryption provides record confidentiality. Both should be used.

## Threats addressed

- Another Firebase-authenticated app user should not read a different UID's branch under the supplied rules. A Firebase project administrator can read the recovery key only if a user has enabled the optional plaintext backup, or if an older release already left a legacy copy.
- Firebase sees encrypted record payloads. It sees the recovery key and email only when the optional plaintext backup is enabled or a legacy copy remains.
- Lost network access should not prevent opening the local vault after the device has already been set up and its secure-storage key remains available.
- Accidental display of a protected field is reduced by masked UI, per-action app-password/biometric gates, and protected-window behavior while the value is visible.

## Limits and assumptions

- The open app must decrypt records to display them. Malware, a rooted or instrumented device, a compromised OS, a malicious accessibility service, memory inspection, or a modified app may expose data after decryption.
- The device password gate does not cryptographically isolate protected fields from the app process or encrypt those fields with a separate key. A bypass of the UI gate can defeat it.
- Copying a value places it on the operating-system clipboard. Clipboard managers or other system components may read it. Clearing a clipboard entry later cannot undo a prior read.
- Screen-capture protection is an Android app-window control, not protection against an external camera or a compromised device.
- Firebase metadata (UID, opaque record IDs, timestamps, and approximate ciphertext sizes) is not hidden. The current timestamp-based merge behavior has no explicit concurrent-edit resolution UI.
- If the local device key is lost and the Firebase account recovery copy is unavailable, the cloud vault cannot be opened without a valid recovery secret.
- Attachment bytes are deliberately not encrypted. Anyone with access to the user's Google Drive or an unlocked/compromised device may read or copy them. Google Drive sharing and retention settings apply to uploaded files.
- App-private storage is sandboxed by Android, but the attachment bytes are not separately encrypted by One Key and are removed if the app is uninstalled or its app data is cleared.
- Android foreground services improve continuity while the UI is backgrounded, but do not guarantee an uninterrupted transfer against OS limits or force-stop. Android 15+ limits `dataSync` foreground services to six cumulative hours per day; One Key preserves unfinished queue entries for a user-triggered retry after the service stops. [Android documents this limit here](https://developer.android.com/develop/background-work/services/fgs/timeout).
- The Android client configuration contains public client identifiers and API keys by design; it is excluded from this source tree to avoid coupling the project to one Firebase project. These client values are not substitutes for Firebase rules and are not Admin credentials.
- No claim is made that every device uses hardware-backed Android Keystore storage, that the app is tamper-proof, or that the app has been audited or certified.

## Safe development practices

- Use a separate Firebase project and test account for development.
- Keep `android/app/google-services.json`, Firebase project selection files, Admin service-account keys, `.env` files, signing keystores, recovery secrets, database exports, and debug logs out of Git.
- Review Realtime Database rules before every deployment. Do not add broad parent-level `.read` or `.write` rules.
- Never paste real credentials, recovery keys, account identifiers, or customer data into issues, pull requests, screenshots, crash logs, or test fixtures.
- Review dependency changes and Android release configuration before distributing a build.
