# Contributing

Thanks for helping improve One Key. Changes to a vault app should be small, reviewable, and careful with user data.

## Before you start

- Read the [architecture](docs/ARCHITECTURE.md) and [security model](docs/SECURITY_MODEL.md).
- For larger behavior changes, open an issue first to describe the user impact and migration needs.
- Use only a Firebase project and accounts you control. Never use real personal records in screenshots, test fixtures, or bug reports.

## Make a change

1. Fork the repository and create a focused branch from `main`.
2. Keep changes scoped and document any user-visible behavior or configuration changes.
3. Add/update unit tests for deterministic logic when appropriate. Firebase integration behavior needs separate rules/device validation.
4. Run formatting, analysis, and tests:

   ```powershell
   dart format lib test
   flutter analyze
   flutter test
   ```

5. Review the final diff and confirm that no local Firebase configuration, signing material, build output, personal data, or recovery key is staged.
6. Open a pull request with a summary, verification steps, and any compatibility or migration notes.

## Security-sensitive changes

Do not publish exploit details, live credentials, access tokens, recovery keys, or user vault contents. Report vulnerabilities privately using the process in [SECURITY.md](SECURITY.md). Changes to encryption, key recovery, Firebase rules, authentication, or protected-field gates should explain the threat model and migration behavior and should receive careful review before merge.

## Style

- Follow the existing Dart formatting and Flutter lint configuration.
- Prefer clear names and explicit error states.
- Do not add network services or analytics that receive vault contents.
- Keep documentation honest about implemented behavior; mark future ideas as planned rather than available.
