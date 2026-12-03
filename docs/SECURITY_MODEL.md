# Security model

One Key protects vault record confidentiality with client-side encryption and restricts cloud paths by Firebase UID. It is still an application in active development and has not had an independent security audit. Do not treat the current build as a guarantee against a compromised phone, modified app, or determined attacker.

## Data and where it lives

| Data | Device | Firebase |
| --- | --- | --- |
| Record titles, categories, labels, and values | Encrypted in SQLite; decrypted in the open app session | Encrypted record envelope only |
| Vault encryption key | Flutter Secure Storage; held in memory while the vault is open | Never uploaded in plaintext |
| Recovery secret | Shown at setup and must be stored by the user | Never uploaded |
| Wrapped vault key | Cached in secure storage | AES-GCM recovery envelope |
| One Key device-password verifier | Flutter Secure Storage | Not synced |
| Firebase account UID, record IDs, update times, ciphertext sizes | Local metadata | Visible to Firebase and used for access/sync |
| Google sign-in tokens | Managed by Firebase/Google SDKs | Not copied into vault records |

The repository does not need a Firebase Admin service-account key. The Android `google-services.json`, OAuth client ID override, local SDK paths, and signing files are developer-specific and are ignored by Git.

## Encryption and access gates

- Each vault has a random 256-bit data key.
- Record envelopes use AES-256-GCM with a fresh 96-bit nonce and record-specific associated data.
- The random 256-bit recovery secret wraps the data key with AES-GCM and UID-specific associated data. The recovery secret is high entropy; it is not a short numeric PIN.
- Device-local records and their key are stored through the SQLite and Flutter Secure Storage Android plugins. Android's backing and hardware protections vary by device.
- The One Key password is checked using a salted PBKDF2 verifier stored locally. It is separate from Google credentials and the phone screen-lock PIN. This verifier gates protected-field display in the UI; it is not the vault data-encryption key.
- Biometrics are an alternate UI gate for protected values when the platform reports an enrolled biometric. The Android OS and device vendor provide the biometric implementation.
- Firebase Realtime Database rules grant each signed-in UID access only to `users/{uid}`. Rules provide authorization; encryption provides record confidentiality. Both should be used.

## Threats addressed

- A different Firebase-authenticated user should not read or write another UID's vault path under the supplied rules.
- A Firebase database reader should see encrypted record payloads and a wrapped key, not plaintext titles, categories, or values.
- Lost network access should not prevent opening the local vault after the device has already been set up and its secure-storage key remains available.
- Accidental display of a protected field is reduced by masked UI, per-action app-password/biometric gates, and protected-window behavior while the value is visible.

## Limits and assumptions

- The open app must decrypt records to display them. Malware, a rooted or instrumented device, a compromised OS, a malicious accessibility service, memory inspection, or a modified app may expose data after decryption.
- The device password gate does not cryptographically isolate protected fields from the app process or encrypt those fields with a separate key. A bypass of the UI gate can defeat it.
- Copying a value places it on the operating-system clipboard. Clipboard managers or other system components may read it. Clearing a clipboard entry later cannot undo a prior read.
- Screen-capture protection is an Android app-window control, not protection against an external camera or a compromised device.
- Firebase metadata (UID, opaque record IDs, timestamps, and approximate ciphertext sizes) is not hidden. The current timestamp-based merge behavior has no explicit concurrent-edit resolution UI.
- If both the current device's secure key and the recovery secret are lost, there is no server-side recovery mechanism.
- The Android client configuration contains public client identifiers and API keys by design; it is excluded from this source tree to avoid coupling the project to one Firebase project. These client values are not substitutes for Firebase rules and are not Admin credentials.
- No claim is made that every device uses hardware-backed Android Keystore storage, that the app is tamper-proof, or that the app has been audited or certified.

## Safe development practices

- Use a separate Firebase project and test account for development.
- Keep `android/app/google-services.json`, Firebase project selection files, Admin service-account keys, `.env` files, signing keystores, recovery secrets, database exports, and debug logs out of Git.
- Review Realtime Database rules before every deployment. Do not add broad parent-level `.read` or `.write` rules.
- Never paste real credentials, recovery keys, account identifiers, or customer data into issues, pull requests, screenshots, crash logs, or test fixtures.
- Review dependency changes and Android release configuration before distributing a build.
