# Firebase setup

Use a Firebase project that you control. No project-specific Firebase configuration or server credential belongs in this repository.

## 1. Register the Android application

1. Create or select a Firebase project.
2. Add an Android app with package name `com.onekey.vault`.
3. Add SHA-1 and SHA-256 signing fingerprints for the local debug key and any release key you will use. Google sign-in may fail if the fingerprint does not match the installed build.
4. Download that project's `google-services.json` and place it at `android/app/google-services.json`.

The file is ignored by Git. Do not rename it to a tracked example or commit it. If the app package name changes, register the new package in your Firebase project and update the Android application ID consistently.

## 2. Enable Google Authentication

1. In Firebase Console, open **Authentication → Sign-in method** and enable **Google**.
2. Set the support email and any OAuth consent-screen details required by your project.
3. Ensure the Android client and web/server OAuth client belong to the same Google Cloud/Firebase project.
4. The app passes the web client ID to Google Sign-In through the optional `GOOGLE_WEB_CLIENT_ID` Dart define. When needed, provide it at run/build time; do not put it in Dart source or a committed configuration file:

   ```powershell
   flutter run --dart-define=GOOGLE_WEB_CLIENT_ID=your-web-client-id.apps.googleusercontent.com
   flutter build apk --release --dart-define=GOOGLE_WEB_CLIENT_ID=your-web-client-id.apps.googleusercontent.com
   ```

   The web client ID is an OAuth client identifier, not a service-account secret. Keep it project-local anyway so clones are not tied to one Firebase project. Android's `google-services.json` also supplies native project configuration.

## 3. Enable Google Drive attachments

1. In Google Cloud Console for the same project, enable the **Google Drive API**.
2. Configure the OAuth consent screen/Google Auth platform for your app. For an external app left in testing mode, add the Google accounts that will test One Key as test users.
3. One Key requests only the `drive.file` scope during Google account setup. The user grants Drive access for the same Google account used to sign in. One Key saves that account selection and restores it silently on later launches; Settings and background uploads do not open the account chooser. Google can show a consent prompt again if access was skipped or revoked. The app rejects a Drive account whose email differs from the One Key sign-in email.
4. Granting this scope lets One Key create and access files it creates or files the user opens with One Key. It does not request full read/write access to every Drive file. The user can later revoke the app in their Google Account's third-party access settings.

One Key creates a `One Key` folder in the user's Drive and uploads original image/document bytes there without encryption. The record metadata and Drive file ID remain in the encrypted Firebase vault. Drive permission is separate from Firebase Authentication; signing in does not itself grant Drive access, so One Key requests the Drive scope during setup.

Pending uploads and cleanup are user-started from the Home card or Settings. Android 13+ may request notification permission when a transfer starts so the foreground progress notification can be shown. Google Drive consent and Android notification permission are separate: Drive consent grants API access, while notification permission allows progress notifications.

## 4. Create Realtime Database and deploy rules

1. Create a Realtime Database instance in the Firebase Console. Select the region appropriate for your users and note the configured database URL.
2. Keep the database in locked mode until the owner-scoped rules are deployed.
3. Install and authenticate the Firebase CLI if it is not already available.
4. From the repository root, select your own project. The CLI writes the project selection to `.firebaserc`, which is ignored:

   ```powershell
   firebase login
   firebase use --add
   firebase deploy --only database
   ```

5. Review the deployed rules in the Firebase Console. The checked-in [`database.rules.json`](../database.rules.json) denies root access and allows an authenticated user to access only their own `users/{uid}` branch.

The encrypted recovery envelope is stored in the vault for every account. Restore always asks the user to type the recovery key; the app never fills it from Firebase or local storage. Android secure storage retains the original key after setup or manual restore so the user can opt in with one confirmation in Settings. That action writes the same recovery key and account email as plaintext under `vault/accountRecovery`; Settings checks the presence of both fields to show backup status on a new device. Firebase project administrators can read the plaintext copy. Settings does not offer an option to remove it. Attachment file bytes are stored in the user's Google Drive without encryption.

The rules currently enforce ownership but do not validate every record field, data size, or write frequency. Add schema/size constraints and test them with Firebase's rules tooling before using a production project with untrusted clients.

## 5. Run the app

```powershell
flutter pub get
flutter run
```

If your project requires the explicit web client ID, append the `--dart-define` option shown above. For an Android release APK, use `flutter build apk --release`. Configure your own private signing key for distribution; do not commit it or `android/key.properties`.

## What not to create or commit

- Firebase Admin SDK service-account JSON, private key, or server credentials. The Android app must use Firebase client SDKs, Firebase Authentication, and rules.
- `android/app/google-services.json`, `.firebaserc`, `GoogleService-Info.plist`, or local Firebase CLI state.
- OAuth secrets, passwords, recovery keys, database exports, app user data, `.env` files, signing keystores, or machine-specific SDK properties.

Never loosen database rules to make a local sign-in problem disappear. Check Authentication provider settings, package name, OAuth client, signing fingerprints, and the database URL instead.
