import 'dart:async';
import 'dart:io';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:local_auth/local_auth.dart';

import 'app/vault_controller.dart';
import 'data/drive_attachment_service.dart';
import 'data/vault_repository.dart';
import 'platform/attachment_platform.dart';
import 'domain/vault_record.dart';

const MethodChannel _nativeChannel = MethodChannel('onekey/security');

Future<void> _applySecureWindow(bool secure) async {
  try {
    await _nativeChannel.invokeMethod<void>('setSecureWindow', secure);
  } on PlatformException {
    // Window capture protection is only available on the Android host.
  } on MissingPluginException {
    // The app can still run on non-Android targets during development.
  }
}

final ChangeNotifierProvider<VaultController> vaultProvider =
    ChangeNotifierProvider<VaultController>((ref) => VaultController());

final ChangeNotifierProvider<AppThemeController> appThemeProvider =
    ChangeNotifierProvider<AppThemeController>((ref) => AppThemeController());

class AppThemeController extends ChangeNotifier {
  static const FlutterSecureStorage _storage = FlutterSecureStorage();
  ThemeMode themeMode = ThemeMode.dark;

  Future<void> load() async {
    try {
      final saved = await _storage.read(key: 'one_key_theme_mode');
      themeMode = saved == 'light' ? ThemeMode.light : ThemeMode.dark;
    } catch (_) {
      themeMode = ThemeMode.dark;
    }
    notifyListeners();
  }

  Future<void> select(ThemeMode value) async {
    themeMode = value == ThemeMode.light ? ThemeMode.light : ThemeMode.dark;
    notifyListeners();
    try {
      await _storage.write(
        key: 'one_key_theme_mode',
        value: themeMode == ThemeMode.light ? 'light' : 'dark',
      );
    } catch (_) {
      // Keep the selected appearance for this app session if storage is locked.
    }
  }
}

Future<void>? _firebaseReady;

Future<void> _initializeFirebase() {
  final existing = _firebaseReady;
  if (existing != null) return existing;
  final initialization = () async {
    if (Firebase.apps.isEmpty) await Firebase.initializeApp();
    final database = FirebaseDatabase.instance;
    database.setPersistenceEnabled(true);
    database.setPersistenceCacheSizeBytes(50 * 1024 * 1024);
  }();
  _firebaseReady = initialization;
  return initialization.catchError((Object error) {
    if (identical(_firebaseReady, initialization)) _firebaseReady = null;
    throw error;
  });
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ProviderScope(child: OneKeyApp()));
}

class OneKeyApp extends ConsumerWidget {
  const OneKeyApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) => MaterialApp(
    title: 'One Key',
    debugShowCheckedModeBanner: false,
    theme: _buildAppTheme(Brightness.light),
    darkTheme: _buildAppTheme(Brightness.dark),
    themeMode: ref.watch(appThemeProvider).themeMode,
    home: const _AppGate(),
  );
}

ThemeData _buildAppTheme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final scheme = dark
      ? const ColorScheme.dark(
          primary: Color(0xFFD4AF37),
          onPrimary: Color(0xFF17150E),
          secondary: Color(0xFFF3E5AB),
          onSecondary: Color(0xFF30270C),
          surface: Color(0xFF14161D),
          onSurface: Color(0xFFF5F3EC),
          surfaceContainerHighest: Color(0xFF1C1F28),
          onSurfaceVariant: Color(0xFF9B9EAA),
          outlineVariant: Color(0xFF343741),
          error: Color(0xFFFF7070),
        )
      : const ColorScheme.light(
          primary: Color(0xFF775710),
          onPrimary: Color(0xFFFFFFFF),
          secondary: Color(0xFF8C6B17),
          onSecondary: Color(0xFFFFFFFF),
          surface: Color(0xFFFFFEFC),
          onSurface: Color(0xFF211D16),
          surfaceContainerHighest: Color(0xFFF0EBE0),
          onSurfaceVariant: Color(0xFF70695D),
          outlineVariant: Color(0xFFDDD5C6),
          error: Color(0xFFB3261E),
        );
  final canvas = dark ? const Color(0xFF0B0C10) : const Color(0xFFF7F4ED);
  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: canvas,
    appBarTheme: AppBarTheme(
      backgroundColor: canvas,
      surfaceTintColor: Colors.transparent,
      foregroundColor: scheme.onSurface,
      centerTitle: false,
    ),
    cardTheme: CardThemeData(
      color: scheme.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      margin: EdgeInsets.zero,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: scheme.surfaceContainerHighest,
      hintStyle: TextStyle(color: scheme.onSurfaceVariant),
      labelStyle: TextStyle(color: scheme.onSurfaceVariant),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: .55),
        ),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: BorderSide(color: scheme.primary, width: 1.3),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: scheme.surfaceContainerHighest,
      contentTextStyle: TextStyle(color: scheme.onSurface),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    textSelectionTheme: TextSelectionThemeData(
      cursorColor: scheme.primary,
      selectionColor: scheme.primary.withValues(alpha: .28),
      selectionHandleColor: scheme.primary,
    ),
  );
}

class _AppGate extends ConsumerStatefulWidget {
  const _AppGate();

  @override
  ConsumerState<_AppGate> createState() => _AppGateState();
}

class _AppGateState extends ConsumerState<_AppGate>
    with WidgetsBindingObserver {
  Object? startupError;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(ProviderScope.containerOf(context).read(appThemeProvider).load());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_boot());
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(ref.read(vaultProvider).onAppResumed());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _boot() async {
    if (mounted) setState(() => startupError = null);
    try {
      await _initializeFirebase();
      if (mounted) await ref.read(vaultProvider).initialize();
    } catch (error) {
      if (mounted) setState(() => startupError = error);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (startupError != null) {
      return _OpenErrorScreen(
        message: startupError.toString(),
        onRetry: () => unawaited(_boot()),
      );
    }
    ref.listen(vaultProvider, (previous, next) {
      if (previous?.phase == AppPhase.ready &&
          next.phase == AppPhase.needsRecovery) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            Navigator.of(context).popUntil((route) => route.isFirst);
          }
        });
      }
    });
    final controller = ref.watch(vaultProvider);
    return AnimatedSwitcher(
      duration: Duration.zero,
      child: switch (controller.phase) {
        AppPhase.booting || AppPhase.openingVault => const _LoadingScreen(),
        AppPhase.signedOut => _SignInScreen(message: controller.message),
        AppPhase.newRecovery => _NewRecoveryScreen(
          code: controller.recoveryCode,
        ),
        AppPhase.needsRecovery => _RestoreScreen(message: controller.message),
        AppPhase.setupCredentialPassword => _CredentialSetupScreen(
          message: controller.message,
        ),
        AppPhase.ready => const _VaultHome(),
        AppPhase.error => _OpenErrorScreen(message: controller.message),
      },
    );
  }
}

class _LoadingScreen extends StatelessWidget {
  const _LoadingScreen();

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            _BrandMark(size: 42),
            SizedBox(height: 18),
            Text(
              'One Key',
              style: TextStyle(
                color: Theme.of(context).colorScheme.secondary,
                fontSize: 17,
              ),
            ),
            SizedBox(height: 9),
            SizedBox(
              width: 74,
              child: LinearProgressIndicator(
                minHeight: 2,
                color: Theme.of(context).colorScheme.primary,
                backgroundColor: Theme.of(context)
                    .colorScheme
                    .surfaceContainerHighest,
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class _BrandMark extends StatelessWidget {
  const _BrandMark({this.size = 88});
  final double size;

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      color: const Color(0xFF0B0C10),
      borderRadius: BorderRadius.circular(size * .3),
      border: Border.all(
        color: Theme.of(context).colorScheme.primary.withValues(alpha: .22),
      ),
      boxShadow: <BoxShadow>[
        BoxShadow(
          color: Theme.of(context).colorScheme.primary.withValues(alpha: .08),
          blurRadius: 28,
        ),
      ],
    ),
    padding: EdgeInsets.all(size * .13),
    child: Image.asset(
      'assets/branding/one_key_launcher_foreground.png',
      fit: BoxFit.contain,
    ),
  );
}

class _SignInScreen extends ConsumerWidget {
  const _SignInScreen({this.message});
  final String? message;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
    body: SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 36),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              children: <Widget>[
                const _BrandMark(size: 100),
                const SizedBox(height: 28),
                Text(
                  'ONE KEY',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.secondary,
                    fontWeight: FontWeight.w700,
                    fontSize: 28,
                    letterSpacing: 5,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  'Your details, kept close.',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 15,
                  ),
                ),
                const SizedBox(height: 42),
                Container(
                  padding: const EdgeInsets.all(22),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surface,
                    borderRadius: BorderRadius.circular(24),
                    border: Border.all(
                      color: Theme.of(context).colorScheme.outlineVariant
                          .withValues(alpha: .55),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      const Text(
                        'Your private vault',
                        style: TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Sign in with Google to open your encrypted details. Drive is requested only when you choose a file action or connect it in Settings.',
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                          height: 1.5,
                        ),
                      ),
                      if (message != null) ...<Widget>[
                        const SizedBox(height: 16),
                        _MessageBanner(message: message!, error: true),
                      ],
                      const SizedBox(height: 22),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          onPressed: () => ref.read(vaultProvider).signIn(),
                          icon: const Text(
                            'G',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 18,
                            ),
                          ),
                          label: const Text('Continue with Google'),
                          style: FilledButton.styleFrom(
                            backgroundColor: Theme.of(context)
                                .colorScheme
                                .primary,
                            foregroundColor: Theme.of(context)
                                .scaffoldBackgroundColor,
                            minimumSize: const Size.fromHeight(54),
                            textStyle: const TextStyle(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 22),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: <Widget>[
                    Icon(
                      Icons.lock_outline,
                      size: 15,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    SizedBox(width: 7),
                    Text(
                      'Vault contents are encrypted',
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class _NewRecoveryScreen extends StatefulWidget {
  const _NewRecoveryScreen({this.code});
  final String? code;

  @override
  State<_NewRecoveryScreen> createState() => _NewRecoveryScreenState();
}

class _NewRecoveryScreenState extends State<_NewRecoveryScreen> {
  bool saved = false;
  bool busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_applySecureWindow(true));
  }

  @override
  void dispose() {
    unawaited(_applySecureWindow(false));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Save your recovery key')),
    body: SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const _SectionIcon(icon: Icons.key_rounded),
                const SizedBox(height: 22),
                const Text(
                  'Keep a recovery copy',
                  style: TextStyle(fontSize: 27, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 10),
                Text(
                  'This is the one recovery key for your vault. Save it somewhere private. It is not uploaded automatically; you can choose to back it up without encryption from Settings.',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    height: 1.55,
                  ),
                ),
                const SizedBox(height: 22),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(18),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surface,
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: SelectableText(
                    widget.code ??
                        'Recovery key is not available. Please retry setup.',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.secondary,
                      fontFamily: 'monospace',
                      fontSize: 14,
                      height: 1.7,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: widget.code == null
                      ? null
                      : () async {
                          await Clipboard.setData(
                            ClipboardData(text: widget.code!),
                          );
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('Recovery key copied'),
                              ),
                            );
                          }
                        },
                  icon: const Icon(Icons.copy_rounded),
                  label: const Text('Copy recovery key'),
                ),
                const SizedBox(height: 18),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: saved,
                  onChanged: (value) => setState(() => saved = value ?? false),
                  title: const Text(
                    'I understand this key is stored unencrypted in Firebase',
                    style: TextStyle(fontSize: 14),
                  ),
                  controlAffinity: ListTileControlAffinity.leading,
                  activeColor: Theme.of(context).colorScheme.primary,
                ),
                if (busy)
                  Center(
                    child: Padding(
                      padding: EdgeInsets.all(12),
                      child: CircularProgressIndicator(
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ),
                if (!busy)
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: saved && widget.code != null
                          ? () async {
                              setState(() => busy = true);
                              await ProviderScope.containerOf(
                                context,
                                listen: false,
                              ).read(vaultProvider).confirmRecoverySaved();
                              if (mounted) setState(() => busy = false);
                            }
                          : null,
                      child: const Text('Continue to One Key'),
                    ),
                  ),
                const SizedBox(height: 12),
                Text(
                  'After leaving this screen, One Key will not retrieve this key from local storage or Firebase. Enter it yourself whenever you restore your vault.',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class _CredentialSetupScreen extends ConsumerStatefulWidget {
  const _CredentialSetupScreen({this.message});
  final String? message;

  @override
  ConsumerState<_CredentialSetupScreen> createState() =>
      _CredentialSetupScreenState();
}

class _CredentialSetupScreenState
    extends ConsumerState<_CredentialSetupScreen> {
  final passwordController = TextEditingController();
  final confirmController = TextEditingController();
  bool obscurePassword = true;
  bool busy = false;
  String? localError;

  @override
  void initState() {
    super.initState();
    unawaited(_applySecureWindow(true));
  }

  @override
  void dispose() {
    passwordController.dispose();
    confirmController.dispose();
    unawaited(_applySecureWindow(false));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = ref.watch(appThemeProvider).themeMode;
    final scheme = Theme.of(context).colorScheme;
    final controller = ref.watch(vaultProvider);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(22, 18, 22, 28),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Container(
                    padding: const EdgeInsets.fromLTRB(20, 20, 20, 22),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(26),
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: <Color>[
                          scheme.primaryContainer,
                          scheme.surface,
                        ],
                      ),
                      border: Border.all(
                        color: scheme.primary.withValues(alpha: .22),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Container(
                          width: 58,
                          height: 58,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: scheme.primary.withValues(alpha: .12),
                            borderRadius: BorderRadius.circular(19),
                          ),
                          child: Icon(
                            Icons.key_rounded,
                            color: scheme.primary,
                            size: 31,
                          ),
                        ),
                        const SizedBox(height: 20),
                        Text(
                          'SET UP THIS DEVICE',
                          style: TextStyle(
                            color: scheme.secondary,
                            letterSpacing: 1.8,
                            fontSize: 10,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'Add a private key\nfor your credentials.',
                          style: Theme.of(context).textTheme.headlineSmall
                              ?.copyWith(
                                fontWeight: FontWeight.w700,
                                height: 1.18,
                              ),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          'Your regular details stay quick to access. Passwords and other protected values need this device password or an enrolled face or fingerprint.',
                          style: TextStyle(
                            color: scheme.onSurfaceVariant,
                            height: 1.5,
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    'APPEARANCE',
                    style: TextStyle(
                      color: scheme.onSurfaceVariant,
                      letterSpacing: 1.6,
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  SegmentedButton<ThemeMode>(
                    segments: const <ButtonSegment<ThemeMode>>[
                      ButtonSegment(
                        value: ThemeMode.light,
                        icon: Icon(Icons.light_mode_outlined),
                        label: Text('Light'),
                      ),
                      ButtonSegment(
                        value: ThemeMode.dark,
                        icon: Icon(Icons.dark_mode_outlined),
                        label: Text('Dark'),
                      ),
                    ],
                    selected: <ThemeMode>{theme},
                    onSelectionChanged: (selection) => unawaited(
                      ref.read(appThemeProvider).select(selection.first),
                    ),
                  ),
                  const SizedBox(height: 20),
                  TextField(
                    controller: passwordController,
                    obscureText: obscurePassword,
                    autocorrect: false,
                    enableSuggestions: false,
                    onChanged: (_) => setState(() {}),
                    textInputAction: TextInputAction.next,
                    decoration: InputDecoration(
                      labelText: 'Device password',
                      helperText: _containsOnlyDigits(passwordController.text)
                          ? 'Numbers only · unlock will use a number keypad'
                          : 'At least 4 characters · any characters work',
                      suffixIcon: IconButton(
                        tooltip: obscurePassword
                            ? 'Show password'
                            : 'Hide password',
                        onPressed: () =>
                            setState(() => obscurePassword = !obscurePassword),
                        icon: Icon(
                          obscurePassword
                              ? Icons.visibility_outlined
                              : Icons.visibility_off_outlined,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: confirmController,
                    obscureText: obscurePassword,
                    autocorrect: false,
                    enableSuggestions: false,
                    keyboardType: _containsOnlyDigits(passwordController.text)
                        ? TextInputType.number
                        : TextInputType.visiblePassword,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _createPassword(),
                    decoration: const InputDecoration(
                      labelText: 'Confirm device password',
                    ),
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(13),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(15),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Icon(
                          Icons.phone_android_rounded,
                          color: scheme.primary,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'Saved on this device only. The phone PIN is never used to reveal protected values. Use your One Key recovery key if you forget this password.',
                            style: TextStyle(
                              color: scheme.onSurfaceVariant,
                              height: 1.4,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (localError != null ||
                      widget.message != null ||
                      controller.message != null) ...<Widget>[
                    const SizedBox(height: 12),
                    _MessageBanner(
                      message:
                          localError ?? widget.message ?? controller.message!,
                      error: true,
                    ),
                  ],
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed: busy ? null : _createPassword,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(52),
                    ),
                    child: busy
                        ? const SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('Secure this device'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _createPassword() async {
    final password = passwordController.text;
    if (password.length < 4) {
      setState(() => localError = 'Use at least 4 characters.');
      return;
    }
    if (password != confirmController.text) {
      setState(() => localError = 'The passwords do not match.');
      return;
    }
    setState(() {
      busy = true;
      localError = null;
    });
    await ref.read(vaultProvider).createCredentialPassword(password);
    if (mounted) setState(() => busy = false);
  }
}

class _RestoreScreen extends StatefulWidget {
  const _RestoreScreen({this.message});
  final String? message;

  @override
  State<_RestoreScreen> createState() => _RestoreScreenState();
}

class _RestoreScreenState extends State<_RestoreScreen> {
  final TextEditingController codeController = TextEditingController();
  bool busy = false;
  bool showRecoveryKey = false;

  @override
  void initState() {
    super.initState();
    unawaited(_applySecureWindow(true));
  }

  @override
  void dispose() {
    codeController.dispose();
    unawaited(_applySecureWindow(false));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Restore your vault')),
    body: SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const _SectionIcon(icon: Icons.phonelink_lock_rounded),
                const SizedBox(height: 22),
                const Text(
                  'Unlock this device',
                  style: TextStyle(fontSize: 27, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 10),
                Text(
                  'Google has found an encrypted vault for your account. Enter the recovery key you saved when you first set it up.',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    height: 1.55,
                  ),
                ),
                const SizedBox(height: 20),
                TextField(
                  controller: codeController,
                  maxLines: 1,
                  autocorrect: false,
                  enableSuggestions: false,
                  obscureText: !showRecoveryKey,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                  decoration: InputDecoration(
                    labelText: 'Recovery key',
                    hintText: 'Paste your One Key recovery code',
                    suffixIcon: IconButton(
                      onPressed: () =>
                          setState(() => showRecoveryKey = !showRecoveryKey),
                      icon: Icon(
                        showRecoveryKey
                            ? Icons.visibility_off_outlined
                            : Icons.visibility_outlined,
                      ),
                    ),
                  ),
                ),
                if (widget.message != null) ...<Widget>[
                  const SizedBox(height: 14),
                  _MessageBanner(message: widget.message!, error: true),
                ],
                const SizedBox(height: 18),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: busy
                        ? null
                        : () async {
                            setState(() => busy = true);
                            await ProviderScope.containerOf(
                              context,
                              listen: false,
                            ).read(vaultProvider).restore(codeController.text);
                            if (mounted) setState(() => busy = false);
                          },
                    child: busy
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('Restore encrypted vault'),
                  ),
                ),
                TextButton(
                  onPressed: () => ProviderScope.containerOf(
                    context,
                    listen: false,
                  ).read(vaultProvider).signOut(),
                  child: const Text('Use a different Google account'),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class _OpenErrorScreen extends ConsumerWidget {
  const _OpenErrorScreen({this.message, this.onRetry});
  final String? message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Scaffold(
    body: SafeArea(
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const _SectionIcon(icon: Icons.cloud_off_rounded),
              const SizedBox(height: 20),
              const Text(
                'Could not open the vault',
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 10),
              Text(
                message ?? 'Check your connection and try again.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 22),
              FilledButton.icon(
                onPressed: onRetry ?? () => ref.read(vaultProvider).retryOpen(),
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('Retry'),
              ),
              TextButton(
                onPressed: () => ref.read(vaultProvider).signOut(),
                child: const Text('Sign out'),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class _VaultHome extends ConsumerStatefulWidget {
  const _VaultHome();

  @override
  ConsumerState<_VaultHome> createState() => _VaultHomeState();
}

class _VaultHomeState extends ConsumerState<_VaultHome> {
  final TextEditingController searchController = TextEditingController();
  String selectedCategory = 'All';

  @override
  void dispose() {
    searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = ref.watch(vaultProvider);
    final allRecords = controller.records;
    final categories = <String>[
      'All',
      ...allRecords.map((record) => record.category).toSet().toList()..sort(),
    ];
    final query = searchController.text.trim().toLowerCase();
    final visible = allRecords.where((record) {
      final matchesCategory =
          selectedCategory == 'All' || record.category == selectedCategory;
      final matchesSearch =
          query.isEmpty ||
          record.title.toLowerCase().contains(query) ||
          record.category.toLowerCase().contains(query) ||
          record.fields.any(
            (field) => field.label.toLowerCase().contains(query),
          );
      return matchesCategory && matchesSearch;
    }).toList();
    final protectedCount = allRecords.fold<int>(
      0,
      (count, item) =>
          count + item.fields.where((field) => field.requiresBiometric).length,
    );

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: <Widget>[
            const _BrandMark(size: 34),
            const SizedBox(width: 12),
            const Text(
              'One Key',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
          ],
        ),
        actions: <Widget>[
          IconButton(
            tooltip: 'Sync now',
            onPressed: () => ref.read(vaultProvider).sync(),
            icon: const Icon(Icons.sync_rounded),
          ),
          IconButton(
            tooltip: 'Settings',
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const _SettingsScreen()),
            ),
            icon: const Icon(Icons.tune_rounded),
          ),
          const SizedBox(width: 6),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _openEditor(context),
        backgroundColor: Theme.of(context).colorScheme.primary,
        foregroundColor: Theme.of(context).scaffoldBackgroundColor,
        icon: const Icon(Icons.add_rounded),
        label: const Text('Add detail'),
      ),
      body: SafeArea(
        top: false,
        child: CustomScrollView(
          slivers: <Widget>[
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 0),
              sliver: SliverToBoxAdapter(
                child: Container(
                  padding: const EdgeInsets.all(15),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(20),
                    gradient: LinearGradient(
                      colors: <Color>[
                        Theme.of(context).colorScheme.primary
                            .withValues(alpha: .12),
                        Theme.of(context).colorScheme.surface,
                      ],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    border: Border.all(
                      color: Theme.of(context).colorScheme.primary
                          .withValues(alpha: .22),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Icon(
                            Icons.shield_outlined,
                            color: Theme.of(context).colorScheme.primary,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'YOUR PRIVATE SPACE',
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.secondary,
                                letterSpacing: 1.5,
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          _HomeSyncBadge(
                            synced:
                                controller.syncStatus == 'Synced' &&
                                controller.pendingBackupCount == 0,
                          ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      const Text(
                        'Your details, ready when you are.',
                        style: TextStyle(
                          fontSize: 16,
                          height: 1.2,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: <Widget>[
                          _MetricPill(
                            icon: Icons.dashboard_customize_outlined,
                            label: '${allRecords.length} saved',
                          ),
                          const SizedBox(width: 7),
                          _MetricPill(
                            icon: Icons.shield_outlined,
                            label: '$protectedCount protected',
                          ),
                        ],
                      ),
                      if (controller.pendingDriveUploadCount > 0 ||
                          controller.pendingDriveDeletionCount > 0 ||
                          controller.driveTransferActive) ...<Widget>[
                        const SizedBox(height: 12),
                        Divider(
                          height: 1,
                          color: Theme.of(context).colorScheme.outlineVariant,
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: <Widget>[
                            Icon(
                              controller.driveTransferActive
                                  ? Icons.cloud_sync_rounded
                                  : Icons.cloud_upload_outlined,
                              size: 18,
                              color: Theme.of(context).colorScheme.secondary,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  Text(
                                    controller.driveTransferActive
                                        ? 'Drive work in progress'
                                        : controller.driveTransferStarting
                                        ? 'Starting Drive work'
                                        : 'Drive work waiting',
                                    style: const TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    controller.driveTransferActive
                                        ? '${controller.driveTransferCompleted.clamp(0, controller.driveTransferTotal)} of ${controller.driveTransferTotal} · ${controller.driveTransferFileName}'
                                        : '${controller.pendingDriveUploadCount} upload · ${controller.pendingDriveDeletionCount} cleanup',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                      fontSize: 11,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (!controller.driveTransferActive)
                              FilledButton.tonalIcon(
                                onPressed: controller.driveTransferStarting
                                    ? null
                                    : () => unawaited(
                                        controller.startPendingDriveWork(),
                                      ),
                                icon: controller.driveTransferStarting
                                    ? const SizedBox(
                                        width: 15,
                                        height: 15,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      )
                                    : const Icon(
                                        Icons.play_arrow_rounded,
                                        size: 17,
                                      ),
                                label: Text(
                                  controller.driveTransferStarting
                                      ? 'Starting'
                                      : 'Start',
                                ),
                                style: FilledButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 11,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        if (controller.driveTransferActive) ...<Widget>[
                          const SizedBox(height: 8),
                          LinearProgressIndicator(
                            value: controller.driveTransferTotal == 0
                                ? null
                                : ((controller.driveTransferCompleted +
                                              controller
                                                  .driveTransferProgress) /
                                          controller.driveTransferTotal)
                                      .clamp(0.0, 1.0),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '${controller.driveTransferStatus} · ${(controller.driveTransferProgress * 100).round()}%',
                            style: TextStyle(
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant,
                              fontSize: 10,
                            ),
                          ),
                        ] else if (controller.driveTransferStatus.isNotEmpty &&
                            controller.driveTransferStatus !=
                                'Drive work finished') ...<Widget>[
                          const SizedBox(height: 4),
                          Text(
                            controller.driveTransferError ??
                                controller.driveTransferStatus,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: controller.driveTransferError == null
                                  ? Theme.of(context)
                                        .colorScheme
                                        .onSurfaceVariant
                                  : Theme.of(context).colorScheme.error,
                              fontSize: 10,
                            ),
                          ),
                        ],
                      ],
                    ],
                  ),
                ),
              ),
            ),
            if (controller.pendingBackupCount > 10)
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
                sliver: SliverToBoxAdapter(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 13,
                      vertical: 11,
                    ),
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.tertiaryContainer,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Row(
                      children: <Widget>[
                        Icon(
                          Icons.cloud_upload_outlined,
                          size: 19,
                          color: Theme.of(context)
                              .colorScheme
                              .onTertiaryContainer,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            '${controller.pendingBackupCount} details are waiting for Firebase backup. One Key will retry when Firebase is reachable.',
                            style: TextStyle(
                              color: Theme.of(context)
                                  .colorScheme
                                  .onTertiaryContainer,
                              fontSize: 12,
                              height: 1.3,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
              sliver: SliverToBoxAdapter(
                child: TextField(
                  controller: searchController,
                  onChanged: (_) => setState(() {}),
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.search_rounded),
                    hintText: 'Search your vault',
                    suffixIcon: Icon(Icons.tune_rounded),
                  ),
                ),
              ),
            ),
            SliverToBoxAdapter(
              child: SizedBox(
                height: 58,
                child: ListView.separated(
                  padding: const EdgeInsets.fromLTRB(20, 14, 20, 8),
                  scrollDirection: Axis.horizontal,
                  itemCount: categories.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                  itemBuilder: (context, index) {
                    final category = categories[index];
                    final isSelected = category == selectedCategory;
                    return ChoiceChip(
                      label: Text(category),
                      selected: isSelected,
                      onSelected: (_) =>
                          setState(() => selectedCategory = category),
                      selectedColor: Theme.of(context).colorScheme.primary,
                      backgroundColor: Theme.of(context).colorScheme.surface,
                      labelStyle: TextStyle(
                        color: isSelected
                            ? Theme.of(context).scaffoldBackgroundColor
                            : Theme.of(context).colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                      side: BorderSide(
                        color: isSelected
                            ? Theme.of(context).colorScheme.primary
                            : Theme.of(context).colorScheme.outlineVariant
                                  .withValues(alpha: .55),
                      ),
                    );
                  },
                ),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 130),
              sliver: visible.isEmpty
                  ? SliverToBoxAdapter(
                      child: _EmptyVault(
                        searching: query.isNotEmpty,
                        onAdd: () => _openEditor(context),
                      ),
                    )
                  : SliverList.separated(
                      itemCount: visible.length + 1,
                      separatorBuilder: (_, index) => index == 0
                          ? const SizedBox(height: 12)
                          : const SizedBox(height: 10),
                      itemBuilder: (context, index) {
                        if (index == 0) {
                          return Row(
                            children: <Widget>[
                              Text(
                                'YOUR DETAILS',
                                style: TextStyle(
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant,
                                  letterSpacing: 1.8,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const Spacer(),
                            ],
                          );
                        }
                        final record = visible[index - 1];
                        return _VaultRecordTile(
                          record: record,
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) =>
                                  _RecordDetailScreen(record: record),
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openEditor(BuildContext context) async {
    final result = await Navigator.of(context).push<VaultRecord>(
      MaterialPageRoute<VaultRecord>(
        builder: (_) => const _RecordEditorScreen(),
      ),
    );
    if (result != null && mounted) await ref.read(vaultProvider).save(result);
  }
}

class _MetricPill extends StatelessWidget {
  const _MetricPill({required this.icon, required this.label});
  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.primary.withValues(alpha: .10),
      borderRadius: BorderRadius.circular(14),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(icon, color: Theme.of(context).colorScheme.secondary, size: 16),
        const SizedBox(width: 6),
        Text(
          label,
          style: TextStyle(
            color: Theme.of(context).colorScheme.secondary,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    ),
  );
}

class _HomeSyncBadge extends StatelessWidget {
  const _HomeSyncBadge({required this.synced});

  final bool synced;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = synced ? const Color(0xFF2E9D70) : scheme.onSurfaceVariant;
    final background = synced
        ? const Color(0xFF2E9D70).withValues(alpha: .12)
        : scheme.onSurface.withValues(alpha: .06);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withValues(alpha: .22)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            synced ? Icons.cloud_done_rounded : Icons.cloud_upload_outlined,
            size: 13,
            color: color,
          ),
          const SizedBox(width: 5),
          Text(
            synced ? 'Synced' : 'Pending',
            style: TextStyle(
              color: color,
              fontSize: 10,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}

class _VaultRecordTile extends StatelessWidget {
  const _VaultRecordTile({required this.record, required this.onTap});
  final VaultRecord record;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.surface,
    borderRadius: BorderRadius.circular(18),
    child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(18),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 14),
        child: Row(
          children: <Widget>[
            Container(
              width: 46,
              height: 46,
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.primary
                    .withValues(alpha: .10),
                borderRadius: BorderRadius.circular(15),
              ),
              child: Icon(
                _categoryIcon(record.category),
                color: Theme.of(context).colorScheme.secondary,
              ),
            ),
            const SizedBox(width: 13),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    record.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 15,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${record.category} · ${record.fields.length} ${record.fields.length == 1 ? 'field' : 'fields'}',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            if (record.fields.any(
              (field) => field.requiresBiometric,
            )) ...<Widget>[
              const SizedBox(width: 8),
              Icon(
                Icons.lock_outline_rounded,
                size: 17,
                color: Theme.of(context).colorScheme.secondary
                    .withValues(alpha: .8),
              ),
            ],
            const SizedBox(width: 5),
            Icon(
              Icons.chevron_right_rounded,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ],
        ),
      ),
    ),
  );
}

class _EmptyVault extends StatelessWidget {
  const _EmptyVault({required this.searching, required this.onAdd});
  final bool searching;
  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) => Container(
    margin: const EdgeInsets.only(top: 30),
    padding: const EdgeInsets.all(26),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surface,
      borderRadius: BorderRadius.circular(22),
    ),
    child: Column(
      children: <Widget>[
        const _SectionIcon(icon: Icons.key_off_rounded),
        const SizedBox(height: 15),
        Text(
          searching ? 'No matching details' : 'Your vault is ready',
          style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 7),
        Text(
          searching
              ? 'Try another word or category.'
              : 'Add an address, identity detail or credential to get started.',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
            height: 1.5,
          ),
        ),
        if (!searching) ...<Widget>[
          const SizedBox(height: 17),
          OutlinedButton.icon(
            onPressed: onAdd,
            icon: const Icon(Icons.add_rounded),
            label: const Text('Add your first detail'),
          ),
        ],
      ],
    ),
  );
}

class _RecordDetailScreen extends ConsumerStatefulWidget {
  const _RecordDetailScreen({required this.record});
  final VaultRecord record;

  @override
  ConsumerState<_RecordDetailScreen> createState() =>
      _RecordDetailScreenState();
}

class _RecordDetailScreenState extends ConsumerState<_RecordDetailScreen>
    with WidgetsBindingObserver {
  Timer? clipboardTimer;
  bool authenticating = false;
  bool protectedDialogOpen = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed && protectedDialogOpen && mounted) {
      protectedDialogOpen = false;
      Navigator.of(context, rootNavigator: true).maybePop();
    }
  }

  Future<bool> _authenticateCredential() async {
    if (authenticating) return false;
    setState(() => authenticating = true);
    try {
      await _setSecureWindow(true);
      if (!mounted) {
        await _setSecureWindow(false);
        return false;
      }
      final verified =
          await showDialog<bool>(
            context: context,
            barrierDismissible: false,
            builder: (_) => const _CredentialAccessDialog(),
          ) ??
          false;
      if (!verified) await _setSecureWindow(false);
      return verified;
    } catch (_) {
      await _setSecureWindow(false);
      if (mounted) {
        _showMessage('Credential verification could not be completed.');
      }
      return false;
    } finally {
      if (mounted) setState(() => authenticating = false);
    }
  }

  Future<void> _openProtectedField(VaultField field) async {
    if (!await _authenticateCredential() || !mounted) return;
    await _setSecureWindow(true);
    if (!mounted) {
      unawaited(_setSecureWindow(false));
      return;
    }
    protectedDialogOpen = true;
    final copyRequested = await showGeneralDialog<bool>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Close protected detail',
      barrierColor: Colors.black.withValues(alpha: .78),
      transitionDuration: MediaQuery.of(context).disableAnimations
          ? Duration.zero
          : const Duration(milliseconds: 240),
      pageBuilder: (dialogContext, animation, secondaryAnimation) =>
          _ProtectedCredentialDialog(field: field),
      transitionBuilder: (dialogContext, animation, secondaryAnimation, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        );
        return FadeTransition(
          opacity: curved,
          child: ScaleTransition(
            scale: Tween<double>(begin: .93, end: 1).animate(curved),
            child: child,
          ),
        );
      },
    );
    protectedDialogOpen = false;
    await _setSecureWindow(false);
    if (copyRequested == true && mounted) await _copyField(field);
  }

  Future<void> _copyField(VaultField field) async {
    clipboardTimer?.cancel();
    clipboardTimer = null;
    await Clipboard.setData(ClipboardData(text: field.value));
    if (field.requiresBiometric) {
      clipboardTimer = Timer(const Duration(seconds: 30), () async {
        try {
          final data = await Clipboard.getData(Clipboard.kTextPlain);
          if (data?.text == field.value) {
            await Clipboard.setData(const ClipboardData(text: ''));
          }
        } catch (_) {
          // Clipboard access can be restricted by the device.
        }
      });
    }
    if (mounted) {
      _showMessage(
        field.requiresBiometric
            ? 'Copied. One Key will clear it after 30 seconds.'
            : 'Copied.',
      );
    }
  }

  Future<void> _setSecureWindow(bool secure) => _applySecureWindow(secure);

  void _showMessage(String value) =>
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(value)));

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (protectedDialogOpen) {
      Navigator.of(context, rootNavigator: true).maybePop();
    }
    unawaited(_setSecureWindow(false));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(
        widget.record.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      actions: <Widget>[
        IconButton(
          tooltip: 'Edit detail',
          onPressed: _edit,
          icon: const Icon(Icons.edit_outlined),
        ),
        PopupMenuButton<String>(
          onSelected: (value) async {
            if (value != 'delete') return;
            final shouldDelete = await showDialog<bool>(
              context: context,
              builder: (dialogContext) => AlertDialog(
                title: const Text('Delete this detail?'),
                content: const Text(
                  'This removes it from your vault and syncs the deletion.',
                ),
                actions: <Widget>[
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext, false),
                    child: const Text('Cancel'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(dialogContext, true),
                    child: const Text('Delete'),
                  ),
                ],
              ),
            );
            if (shouldDelete == true && context.mounted) {
              await ref.read(vaultProvider).delete(widget.record);
              if (context.mounted) Navigator.pop(context);
            }
          },
          itemBuilder: (_) => const <PopupMenuEntry<String>>[
            PopupMenuItem(value: 'delete', child: Text('Delete detail')),
          ],
        ),
      ],
    ),
    body: ListView(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 36),
      children: <Widget>[
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: Theme.of(context).colorScheme.surface,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Row(
            children: <Widget>[
              _SectionIcon(icon: _categoryIcon(widget.record.category)),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      widget.record.category,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.secondary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${widget.record.fields.length} saved fields',
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        Text(
          'SAVED FIELDS',
          style: TextStyle(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
            letterSpacing: 1.8,
            fontSize: 11,
            fontWeight: FontWeight.w700,
          ),
        ),
        const SizedBox(height: 10),
        ...List<Widget>.generate(widget.record.fields.length, (index) {
          final field = widget.record.fields[index];
          final valueStyle = TextStyle(
            color: field.requiresBiometric
                ? Theme.of(context).colorScheme.secondary
                : Theme.of(context).colorScheme.onSurface,
            fontSize: 15,
            fontFamily: field.requiresBiometric ? 'monospace' : null,
            letterSpacing: field.requiresBiometric ? 2 : 0,
          );
          final content = Container(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 13),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surface,
              borderRadius: BorderRadius.circular(18),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        field.label,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                          fontSize: 12,
                        ),
                      ),
                    ),
                    if (field.requiresBiometric)
                      Icon(
                        Icons.shield_outlined,
                        size: 16,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                    if (!field.requiresBiometric &&
                        field.allAttachments.isEmpty)
                      IconButton(
                        tooltip: 'Copy ${field.label}',
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _copyField(field),
                        icon: const Icon(Icons.copy_rounded, size: 18),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                if (field.allAttachments.isNotEmpty &&
                    (field.type == VaultFieldType.image ||
                        field.type == VaultFieldType.document))
                  Column(
                    children: field.allAttachments
                        .map(
                          (attachment) => Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: _AttachmentDetailTile(
                              field: field,
                              attachment: attachment,
                            ),
                          ),
                        )
                        .toList(growable: false),
                  )
                else if (field.requiresBiometric)
                  Text('••••••••••••', style: valueStyle)
                else
                  _ExpandableDetailValue(value: field.value, style: valueStyle),
                if (field.requiresBiometric) ...<Widget>[
                  const SizedBox(height: 8),
                  Row(
                    children: <Widget>[
                      Icon(
                        Icons.verified_user_outlined,
                        color: Theme.of(context).colorScheme.primary,
                        size: 16,
                      ),
                      SizedBox(width: 6),
                      Text(
                        'Tap to verify with One Key password or biometrics',
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          );
          return Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: field.requiresBiometric
                ? Material(
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(18),
                    child: InkWell(
                      onTap: authenticating
                          ? null
                          : () => _openProtectedField(field),
                      borderRadius: BorderRadius.circular(18),
                      child: content,
                    ),
                  )
                : content,
          );
        }),
      ],
    ),
  );

  Future<void> _edit() async {
    final hasProtectedFields = widget.record.fields.any(
      (field) => field.requiresBiometric,
    );
    if (hasProtectedFields && !await _authenticateCredential()) return;
    if (!mounted) return;
    if (hasProtectedFields) {
      await _setSecureWindow(true);
      if (!mounted) {
        await _setSecureWindow(false);
        return;
      }
    }
    final updated = await Navigator.of(context).push<VaultRecord>(
      MaterialPageRoute<VaultRecord>(
        builder: (_) => _RecordEditorScreen(record: widget.record),
      ),
    );
    if (hasProtectedFields) await _setSecureWindow(false);
    if (updated != null && mounted) {
      await ref.read(vaultProvider).save(updated);
      if (mounted) Navigator.pop(context);
    }
  }
}

class _AttachmentDetailTile extends ConsumerStatefulWidget {
  const _AttachmentDetailTile({required this.field, required this.attachment});

  final VaultField field;
  final VaultAttachment attachment;

  @override
  ConsumerState<_AttachmentDetailTile> createState() =>
      _AttachmentDetailTileState();
}

class _AttachmentDetailTileState extends ConsumerState<_AttachmentDetailTile> {
  String? localPath;
  bool checkingLocal = true;

  VaultAttachment get attachment => widget.attachment;
  bool get isImage => widget.field.type == VaultFieldType.image;

  @override
  void initState() {
    super.initState();
    unawaited(_loadLocalCopy());
  }

  @override
  void didUpdateWidget(covariant _AttachmentDetailTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.attachment.id != attachment.id) {
      localPath = null;
      checkingLocal = true;
      unawaited(_loadLocalCopy());
    }
  }

  Future<void> _loadLocalCopy() async {
    final path = await ref
        .read(vaultProvider)
        .localAttachmentPath(attachment.id);
    if (mounted) {
      setState(() {
        localPath = path;
        checkingLocal = false;
      });
    }
  }

  Future<void> _download() async {
    final controller = ref.read(vaultProvider);
    try {
      if (!await controller.hasInternetConnection()) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Google Drive is unreachable. Check your internet connection and try again.',
              ),
            ),
          );
        }
        return;
      }
      final path = await AttachmentPlatform.newDownloadPath(
        attachment.id,
        attachment.fileName,
      );
      final downloaded = await controller.downloadAttachment(
        id: attachment.id,
        driveFileId: attachment.driveFileId!,
        fileName: attachment.fileName,
        path: path,
      );
      if (mounted) setState(() => localPath = downloaded);
    } catch (error) {
      if (mounted) {
        final message =
            controller.driveErrors[attachment.id] ??
            'Could not download this file from Google Drive. Try again.';
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(message)));
      }
    }
  }

  Future<void> _open() async {
    final path = localPath;
    if (path == null) return;
    if (isImage) {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => _FullScreenAttachmentImage(
            path: path,
            name: attachment.fileName,
            mimeType: attachment.mimeType,
          ),
        ),
      );
      return;
    }
    try {
      await AttachmentPlatform.openFile(path, attachment.mimeType);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not open this document: $error')),
        );
      }
    }
  }

  Future<void> _share() async {
    final path = localPath;
    if (path == null) return;
    try {
      await AttachmentPlatform.shareFile(path, attachment.mimeType);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not share this file: $error')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = ref.watch(vaultProvider);
    final progress = controller.driveProgress[attachment.id];
    if (checkingLocal) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 14),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (localPath == null) {
      if (attachment.isUploaded) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              'This file is in Google Drive but is not stored on this phone.',
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                fontSize: 12,
              ),
            ),
            const SizedBox(height: 9),
            FilledButton.tonalIcon(
              onPressed: progress == null ? _download : null,
              icon: const Icon(Icons.download_rounded),
              label: Text(
                progress == null
                    ? 'Download ${attachment.fileName}'
                    : 'Downloading ${(progress * 100).round()}%',
              ),
            ),
            if (progress != null) ...<Widget>[
              const SizedBox(height: 8),
              LinearProgressIndicator(value: progress),
            ],
          ],
        );
      }
      return Text(
        'The local file is missing and it has not been uploaded yet.',
        style: TextStyle(
          color: Theme.of(context).colorScheme.error,
          fontSize: 12,
        ),
      );
    }

    final path = localPath!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        if (isImage)
          GestureDetector(
            onTap: _open,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(14),
              child: Image.file(
                File(path),
                width: double.infinity,
                height: 220,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => Container(
                  height: 120,
                  alignment: Alignment.center,
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  child: const Icon(Icons.broken_image_outlined, size: 32),
                ),
              ),
            ),
          )
        else
          Row(
            children: <Widget>[
              Icon(
                Icons.description_outlined,
                size: 28,
                color: Theme.of(context).colorScheme.secondary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  attachment.fileName,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w500),
                ),
              ),
            ],
          ),
        const SizedBox(height: 7),
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                '${_formatAttachmentSize(attachment.sizeBytes)} · ${attachment.isUploaded ? 'Backed up to Drive' : 'On this phone · waiting for Drive'}',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontSize: 11,
                ),
              ),
            ),
            TextButton.icon(
              onPressed: _open,
              icon: Icon(
                isImage ? Icons.fullscreen_rounded : Icons.open_in_new_rounded,
              ),
              label: Text(isImage ? 'View' : 'Open'),
            ),
            IconButton(
              tooltip: 'Share file',
              onPressed: _share,
              icon: const Icon(Icons.share_outlined),
            ),
          ],
        ),
      ],
    );
  }
}

class _FullScreenAttachmentImage extends StatelessWidget {
  const _FullScreenAttachmentImage({
    required this.path,
    required this.name,
    required this.mimeType,
  });

  final String path;
  final String name;
  final String mimeType;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
      actions: <Widget>[
        IconButton(
          tooltip: 'Share image',
          onPressed: () async {
            try {
              await AttachmentPlatform.shareFile(path, mimeType);
            } catch (error) {
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text('Could not share this image: $error')),
                );
              }
            }
          },
          icon: const Icon(Icons.share_outlined),
        ),
      ],
    ),
    body: Center(
      child: InteractiveViewer(
        minScale: .5,
        maxScale: 5,
        child: Image.file(File(path), fit: BoxFit.contain),
      ),
    ),
  );
}

String _formatAttachmentSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

class _CredentialAccessDialog extends ConsumerStatefulWidget {
  const _CredentialAccessDialog();

  @override
  ConsumerState<_CredentialAccessDialog> createState() =>
      _CredentialAccessDialogState();
}

class _ExpandableDetailValue extends StatefulWidget {
  const _ExpandableDetailValue({required this.value, required this.style});

  final String value;
  final TextStyle style;

  @override
  State<_ExpandableDetailValue> createState() => _ExpandableDetailValueState();
}

class _ExpandableDetailValueState extends State<_ExpandableDetailValue> {
  bool expanded = false;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final painter = TextPainter(
        text: TextSpan(text: widget.value, style: widget.style),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 5,
      )..layout(maxWidth: constraints.maxWidth);
      final needsExpansion = painter.didExceedMaxLines;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            widget.value,
            maxLines: expanded ? null : 5,
            overflow: expanded ? TextOverflow.visible : TextOverflow.ellipsis,
            style: widget.style,
          ),
          if (needsExpansion || expanded)
            TextButton(
              onPressed: () => setState(() => expanded = !expanded),
              style: TextButton.styleFrom(
                padding: EdgeInsets.zero,
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                alignment: Alignment.centerLeft,
              ),
              child: Text(expanded ? 'Read less' : 'Read more'),
            ),
        ],
      );
    },
  );
}

class _CredentialAccessDialogState
    extends ConsumerState<_CredentialAccessDialog> {
  final passwordController = TextEditingController();
  final recoveryController = TextEditingController();
  final newPasswordController = TextEditingController();
  final confirmController = TextEditingController();
  bool recoveryMode = false;
  bool obscure = true;
  bool busy = false;
  bool biometricsAvailable = false;
  bool numericPassword = false;
  bool passwordTypeLoaded = false;
  String? error;

  @override
  void initState() {
    super.initState();
    unawaited(_checkBiometrics());
    unawaited(_checkPasswordType());
  }

  Future<void> _checkPasswordType() async {
    try {
      final numeric = await ref
          .read(vaultProvider)
          .isCredentialPasswordNumeric();
      if (mounted) {
        setState(() {
          numericPassword = numeric;
          passwordTypeLoaded = true;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          numericPassword = false;
          passwordTypeLoaded = true;
        });
      }
    }
  }

  Future<void> _checkBiometrics() async {
    try {
      final enrolled = await LocalAuthentication().getAvailableBiometrics();
      if (mounted) setState(() => biometricsAvailable = enrolled.isNotEmpty);
    } catch (_) {
      if (mounted) setState(() => biometricsAvailable = false);
    }
  }

  @override
  void dispose() {
    passwordController.dispose();
    recoveryController.dispose();
    newPasswordController.dispose();
    confirmController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(22, 20, 22, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(
                  recoveryMode ? Icons.key_rounded : Icons.lock_outline_rounded,
                  color: scheme.primary,
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    recoveryMode
                        ? 'Reset device password'
                        : 'Unlock credential',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                ),
                IconButton(
                  tooltip: 'Close',
                  onPressed: busy ? null : () => Navigator.pop(context, false),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              recoveryMode
                  ? 'Verify with the One Key recovery key, then choose a new password for this device.'
                  : 'Use the One Key password for this device. Your phone PIN cannot unlock credentials.',
              style: TextStyle(color: scheme.onSurfaceVariant, height: 1.45),
            ),
            const SizedBox(height: 16),
            if (!recoveryMode) ...<Widget>[
              if (passwordTypeLoaded)
                TextField(
                  key: ValueKey<bool>(numericPassword),
                  controller: passwordController,
                  obscureText: obscure,
                  autofocus: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  keyboardType: numericPassword
                      ? TextInputType.number
                      : TextInputType.visiblePassword,
                  textInputAction: TextInputAction.done,
                  onSubmitted: (_) => _verifyPassword(),
                  decoration: InputDecoration(
                    labelText: 'One Key password',
                    suffixIcon: IconButton(
                      onPressed: () => setState(() => obscure = !obscure),
                      icon: Icon(
                        obscure
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                      ),
                    ),
                  ),
                )
              else
                const SizedBox(
                  height: 56,
                  child: Center(
                    child: SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  ),
                ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: busy
                      ? null
                      : () => setState(() {
                          recoveryMode = true;
                          error = null;
                        }),
                  child: const Text('Forgot password? Use recovery key'),
                ),
              ),
              if (biometricsAvailable)
                OutlinedButton.icon(
                  onPressed: busy ? null : _verifyBiometric,
                  icon: const Icon(Icons.fingerprint_rounded),
                  label: const Text('Use face or fingerprint'),
                ),
            ] else ...<Widget>[
              TextField(
                controller: recoveryController,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(
                  labelText: 'One Key recovery key',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: newPasswordController,
                obscureText: obscure,
                autocorrect: false,
                enableSuggestions: false,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(
                  labelText: 'New device password',
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: confirmController,
                obscureText: obscure,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: _containsOnlyDigits(newPasswordController.text)
                    ? TextInputType.number
                    : TextInputType.visiblePassword,
                onSubmitted: (_) => _resetPassword(),
                decoration: const InputDecoration(
                  labelText: 'Confirm new password',
                ),
              ),
              TextButton.icon(
                onPressed: busy
                    ? null
                    : () => setState(() {
                        recoveryMode = false;
                        error = null;
                      }),
                icon: const Icon(Icons.arrow_back_rounded),
                label: const Text('Back to password'),
              ),
            ],
            if (error != null) ...<Widget>[
              const SizedBox(height: 8),
              _MessageBanner(message: error!, error: true),
            ],
            const SizedBox(height: 12),
            FilledButton(
              onPressed: busy
                  ? null
                  : recoveryMode
                  ? _resetPassword
                  : _verifyPassword,
              child: busy
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(recoveryMode ? 'Reset and unlock' : 'Unlock'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _verifyPassword() async {
    if (passwordController.text.isEmpty) {
      setState(() => error = 'Enter your One Key password.');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final controller = ref.read(vaultProvider);
      final verified = await controller.verifyCredentialPassword(
        passwordController.text,
      );
      if (!mounted) return;
      if (verified) {
        Navigator.pop(context, true);
      } else {
        final wait = await controller.credentialPasswordRetryAfterSeconds();
        setState(
          () => error = wait > 0
              ? 'Too many attempts. Try again in $wait seconds.'
              : 'That password is not correct.',
        );
      }
    } catch (failure) {
      if (mounted) setState(() => error = failure.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _verifyBiometric() async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final verified = await LocalAuthentication().authenticate(
        localizedReason:
            'Verify your face or fingerprint to show this credential',
        biometricOnly: true,
        persistAcrossBackgrounding: false,
      );
      if (mounted && verified) Navigator.pop(context, true);
      if (mounted && !verified) {
        setState(() => error = 'Biometric verification was not completed.');
      }
    } catch (_) {
      if (mounted) {
        setState(
          () => error = 'Face or fingerprint verification is unavailable.',
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> _resetPassword() async {
    final nextPassword = newPasswordController.text;
    if (nextPassword.length < 4) {
      setState(() => error = 'Use at least 4 characters for the new password.');
      return;
    }
    if (nextPassword != confirmController.text) {
      setState(() => error = 'The new passwords do not match.');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await ref
          .read(vaultProvider)
          .resetCredentialPassword(
            recoveryCode: recoveryController.text,
            newPassword: nextPassword,
          );
      if (mounted) Navigator.pop(context, true);
    } catch (failure) {
      if (mounted) setState(() => error = failure.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }
}

class _ProtectedCredentialDialog extends StatelessWidget {
  const _ProtectedCredentialDialog({required this.field});
  final VaultField field;

  @override
  Widget build(BuildContext context) => Dialog(
    backgroundColor: Theme.of(context).colorScheme.surface,
    insetPadding: const EdgeInsets.symmetric(horizontal: 22, vertical: 24),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(26)),
    child: SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 460,
          maxHeight: MediaQuery.sizeOf(context).height * .72,
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(22),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Container(
                    width: 44,
                    height: 44,
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.primary
                          .withValues(alpha: .12),
                      borderRadius: BorderRadius.circular(15),
                    ),
                    child: Icon(
                      Icons.verified_user_rounded,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(field.label, style: const TextStyle(fontSize: 18)),
                        Text(
                          'Credential verification complete',
                          style: TextStyle(
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Close',
                    onPressed: () => Navigator.pop(context, false),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 22),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(
                    color: Theme.of(context).colorScheme.primary
                        .withValues(alpha: .2),
                  ),
                ),
                child: SelectableText(
                  field.value,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.secondary,
                    fontSize: 16,
                    height: 1.5,
                    fontFamily: 'monospace',
                  ),
                ),
              ),
              const SizedBox(height: 18),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: () => Navigator.pop(context, true),
                  icon: const Icon(Icons.copy_rounded),
                  label: const Text('Copy this detail'),
                  style: FilledButton.styleFrom(
                    backgroundColor: Theme.of(context).colorScheme.primary,
                    foregroundColor: Theme.of(context).scaffoldBackgroundColor,
                    minimumSize: const Size.fromHeight(50),
                  ),
                ),
              ),
              const SizedBox(height: 7),
              Center(
                child: Text(
                  'This value will be hidden when you close this window.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    fontSize: 11,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class _RecordEditorScreen extends StatefulWidget {
  const _RecordEditorScreen({this.record});
  final VaultRecord? record;

  @override
  State<_RecordEditorScreen> createState() => _RecordEditorScreenState();
}

class _RecordEditorScreenState extends State<_RecordEditorScreen> {
  late final TextEditingController titleController;
  late final TextEditingController categoryController;
  late String selectedCategory;
  late final List<_FieldDraft> fields;
  static const String _newCategory = '__new_category__';
  final Set<String> _stagedAttachmentIds = <String>{};
  VaultController? _vaultController;
  bool _saved = false;
  bool saving = false;
  String? error;

  @override
  void initState() {
    super.initState();
    unawaited(_applySecureWindow(true));
    titleController = TextEditingController(text: widget.record?.title ?? '');
    categoryController = TextEditingController(
      text: widget.record?.category ?? 'Personal',
    );
    selectedCategory = widget.record?.category ?? 'Personal';
    fields = widget.record == null
        ? <_FieldDraft>[_FieldDraft()]
        : widget.record!.fields.map(_FieldDraft.fromField).toList();
  }

  @override
  void dispose() {
    titleController.dispose();
    categoryController.dispose();
    for (final field in fields) {
      field.dispose();
    }
    if (!_saved && _vaultController != null) {
      for (final id in _stagedAttachmentIds) {
        unawaited(_vaultController!.removeLocalAttachment(id));
      }
    }
    unawaited(_applySecureWindow(false));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _vaultController ??= ProviderScope.containerOf(
      context,
      listen: false,
    ).read(vaultProvider);
    final categories = <String>{
      'Personal',
      'Login',
      'Identity',
      'Address',
      'Contact',
      'Finance',
      ...ProviderScope.containerOf(context)
          .read(vaultProvider)
          .records
          .map((record) => record.category),
      if (widget.record != null) widget.record!.category,
    }.toList()..sort();
    if (selectedCategory != _newCategory &&
        !categories.contains(selectedCategory)) {
      categories.add(selectedCategory);
      categories.sort();
    }
    return PopScope(
      canPop: !fields.any((field) => field.uploading),
      child: Scaffold(
        appBar: AppBar(
          title: Text(widget.record == null ? 'Add detail' : 'Edit detail'),
        ),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
            children: <Widget>[
              Text(
                'DETAIL',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  letterSpacing: 1.7,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: titleController,
                textCapitalization: TextCapitalization.words,
                decoration: const InputDecoration(
                  labelText: 'Name',
                  hintText: 'e.g. Facebook, Home address, NIC',
                ),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: selectedCategory,
                decoration: const InputDecoration(labelText: 'Category'),
                items: <DropdownMenuItem<String>>[
                  ...categories.map(
                    (category) => DropdownMenuItem<String>(
                      value: category,
                      child: Text(category),
                    ),
                  ),
                  const DropdownMenuItem<String>(
                    value: _newCategory,
                    child: Text('＋  Create a category'),
                  ),
                ],
                onChanged: (value) {
                  if (value == null) return;
                  setState(() {
                    selectedCategory = value;
                    categoryController.text = value == _newCategory
                        ? ''
                        : value;
                  });
                },
              ),
              if (selectedCategory == _newCategory) ...<Widget>[
                const SizedBox(height: 10),
                TextField(
                  controller: categoryController,
                  textCapitalization: TextCapitalization.words,
                  decoration: const InputDecoration(
                    labelText: 'New category name',
                    hintText: 'e.g. Insurance',
                  ),
                ),
              ],
              const SizedBox(height: 24),
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      'FIELDS',
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                        letterSpacing: 1.7,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: _addField,
                    icon: const Icon(Icons.add_rounded, size: 18),
                    label: const Text('Add field'),
                  ),
                ],
              ),
              ...List<Widget>.generate(
                fields.length,
                (index) => _buildField(index),
              ),
              if (error != null) ...<Widget>[
                const SizedBox(height: 10),
                _MessageBanner(message: error!, error: true),
              ],
              const SizedBox(height: 18),
              FilledButton(
                onPressed: saving || fields.any((field) => field.uploading)
                    ? null
                    : _save,
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52),
                ),
                child: saving
                    ? const SizedBox(
                        width: 21,
                        height: 21,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('Save detail'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildField(int index) {
    final draft = fields[index];
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: DropdownButtonFormField<VaultFieldType>(
                  initialValue: draft.type,
                  decoration: const InputDecoration(
                    labelText: 'Field type',
                    isDense: true,
                  ),
                  items: VaultFieldType.values
                      .map(
                        (type) => DropdownMenuItem(
                          value: type,
                          child: Text(type.label),
                        ),
                      )
                      .toList(),
                  onChanged: (type) {
                    final nextType = type ?? VaultFieldType.text;
                    setState(() {
                      draft.type = nextType;
                      draft.labelController.text =
                          draft.labelController.text.isEmpty
                          ? nextType.label
                          : draft.labelController.text;
                      if (nextType == VaultFieldType.password) {
                        draft.protected = true;
                      }
                    });
                    if (!_isAttachmentType(nextType)) {
                      unawaited(_clearDraftAttachments(draft));
                    }
                  },
                ),
              ),
              IconButton(
                tooltip: 'Remove field',
                onPressed: fields.length == 1
                    ? null
                    : () => _removeField(index),
                icon: Icon(
                  Icons.remove_circle_outline_rounded,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            controller: draft.labelController,
            textCapitalization: TextCapitalization.words,
            decoration: const InputDecoration(
              labelText: 'Label',
              hintText: 'e.g. Email address',
            ),
          ),
          const SizedBox(height: 10),
          if (_isAttachmentType(draft.type)) ...<Widget>[
            _attachmentEditorControl(draft),
          ] else ...<Widget>[
            TextField(
              controller: draft.valueController,
              obscureText: draft.requiresBiometric && !draft.showValue,
              minLines: 1,
              maxLines: draft.requiresBiometric ? 1 : 4,
              decoration: InputDecoration(
                labelText: 'Value',
                hintText: 'Enter the detail to save',
                suffixIcon: draft.requiresBiometric
                    ? IconButton(
                        onPressed: () =>
                            setState(() => draft.showValue = !draft.showValue),
                        icon: Icon(
                          draft.showValue
                              ? Icons.visibility_off_outlined
                              : Icons.visibility_outlined,
                        ),
                      )
                    : null,
              ),
            ),
            const SizedBox(height: 8),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              value: draft.requiresBiometric,
              activeThumbColor: Theme.of(context).colorScheme.primary,
              title: Text(
                draft.requiresBiometric ? 'Protected field' : 'Standard field',
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              subtitle: Text(
                draft.type == VaultFieldType.password
                    ? 'Passwords always require your One Key password or biometrics'
                    : draft.requiresBiometric
                    ? 'One Key password or enrolled biometrics required to view or copy'
                    : 'Available after your Google session is restored',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontSize: 11,
                ),
              ),
              onChanged: draft.type == VaultFieldType.password
                  ? null
                  : (value) => setState(() => draft.protected = value),
            ),
          ],
        ],
      ),
    );
  }

  void _addField() => setState(() => fields.add(_FieldDraft()));

  bool _isAttachmentType(VaultFieldType type) =>
      type == VaultFieldType.image || type == VaultFieldType.document;

  Widget _attachmentEditorControl(_FieldDraft draft) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      if (draft.attachments.isEmpty)
        Text(
          draft.type == VaultFieldType.image
              ? 'Choose one or more photos from your gallery, or take a new photo.'
              : 'Choose one or more documents from this phone.',
          style: TextStyle(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
            fontSize: 12,
          ),
        ),
      for (final attachment in draft.attachments) ...<Widget>[
        Row(
          children: <Widget>[
            Icon(
              draft.type == VaultFieldType.image
                  ? Icons.image_outlined
                  : Icons.description_outlined,
              color: Theme.of(context).colorScheme.secondary,
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    attachment.fileName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  Text(
                    draft.uploadingAttachmentId == attachment.id
                        ? 'Uploading ${(draft.uploadProgress * 100).round()}%'
                        : attachment.isUploaded
                        ? 'Backed up to Google Drive'
                        : 'Saved on this phone · waiting for backup',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                      fontSize: 11,
                    ),
                  ),
                ],
              ),
            ),
            IconButton(
              tooltip: 'Remove ${attachment.fileName}',
              onPressed: draft.uploading
                  ? null
                  : () => _removeDraftAttachment(draft, attachment),
              icon: const Icon(Icons.close_rounded),
            ),
          ],
        ),
        if (draft.uploadingAttachmentId == attachment.id) ...<Widget>[
          const SizedBox(height: 6),
          LinearProgressIndicator(value: draft.uploadProgress),
        ],
      ],
      const SizedBox(height: 10),
      OutlinedButton.icon(
        onPressed: draft.uploading ? null : () => _pickAttachments(draft),
        icon: Icon(
          draft.type == VaultFieldType.image
              ? Icons.add_a_photo_outlined
              : Icons.attach_file_rounded,
        ),
        label: Text(
          draft.type == VaultFieldType.image ? 'Add photos' : 'Add documents',
        ),
      ),
    ],
  );

  Future<void> _pickAttachments(_FieldDraft draft) async {
    final controller = _vaultController!;
    try {
      List<PickedAttachment> picked;
      if (draft.type == VaultFieldType.image) {
        final choice = await showModalBottomSheet<String>(
          context: context,
          builder: (context) => SafeArea(
            child: Wrap(
              children: <Widget>[
                ListTile(
                  leading: const Icon(Icons.photo_library_outlined),
                  title: const Text('Choose photos from gallery'),
                  onTap: () => Navigator.pop(context, 'gallery'),
                ),
                ListTile(
                  leading: const Icon(Icons.camera_alt_outlined),
                  title: const Text('Take a photo'),
                  onTap: () => Navigator.pop(context, 'camera'),
                ),
              ],
            ),
          ),
        );
        if (choice == null) return;
        if (choice == 'camera') {
          final image = await AttachmentPlatform.pickImage(camera: true);
          picked = image == null
              ? <PickedAttachment>[]
              : <PickedAttachment>[image];
        } else {
          picked = await AttachmentPlatform.pickImages();
        }
      } else {
        picked = await AttachmentPlatform.pickDocuments();
      }
      if (picked.isEmpty || !mounted) return;

      final added = <VaultAttachment>[];
      final paths = <String, String>{};
      try {
        for (final file in picked) {
          final id = controller.newAttachmentId();
          await controller.cacheAttachment(id: id, path: file.path);
          _stagedAttachmentIds.add(id);
          paths[id] = file.path;
          added.add(
            VaultAttachment(
              id: id,
              fileName: file.name,
              mimeType: file.mimeType,
              sizeBytes: file.sizeBytes,
            ),
          );
        }
      } catch (_) {
        for (final attachment in added) {
          await controller.removeLocalAttachment(attachment.id);
          _stagedAttachmentIds.remove(attachment.id);
        }
        rethrow;
      }
      if (!mounted) {
        for (final attachment in added) {
          await controller.removeLocalAttachment(attachment.id);
          _stagedAttachmentIds.remove(attachment.id);
        }
        return;
      }
      setState(() {
        draft.appendAttachments(added);
        draft.valueController.clear();
        if (draft.labelController.text.trim().isEmpty) {
          draft.labelController.text = draft.type.label;
        }
      });

      final bool? uploadNow = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          icon: const Icon(Icons.cloud_upload_outlined),
          title: Text(
            'Back up ${added.length} file${added.length == 1 ? '' : 's'}?',
          ),
          content: Text(
            'Local copies are saved in One Key. Uploading sends the original, unencrypted files to the matching Google Drive account ${controller.user?.email ?? 'signed in to One Key'}. Google Drive access is requested only when you continue.',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, null),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Keep on device'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Continue to Google'),
            ),
          ],
        ),
      );
      if (!mounted) return;
      if (uploadNow == null) {
        for (final attachment in added) {
          await controller.removeLocalAttachment(attachment.id);
          _stagedAttachmentIds.remove(attachment.id);
        }
        setState(
          () => draft.attachments.removeWhere(
            (item) => added.any((newItem) => newItem.id == item.id),
          ),
        );
        return;
      }
      if (uploadNow == false) {
        for (final attachment in added) {
          await controller.cacheAttachment(
            id: attachment.id,
            path: paths[attachment.id]!,
            status: 'pending',
          );
        }
        return;
      }

      for (var index = 0; index < added.length; index++) {
        final attachment = added[index];
        final driveId = await _uploadOrQueueAttachment(
          controller: controller,
          draft: draft,
          id: attachment.id,
          path: paths[attachment.id]!,
          fileName: attachment.fileName,
          mimeType: attachment.mimeType,
        );
        if (!mounted) return;
        if (driveId == null) {
          await controller.removeLocalAttachment(attachment.id);
          _stagedAttachmentIds.remove(attachment.id);
          setState(
            () => draft.attachments.removeWhere(
              (item) => item.id == attachment.id,
            ),
          );
        } else if (driveId.isEmpty) {
          // Keep this one locally, then still try the remaining selected files.
          continue;
        } else {
          setState(() {
            final attachmentIndex = draft.attachments.indexWhere(
              (item) => item.id == attachment.id,
            );
            if (attachmentIndex >= 0) {
              draft.attachments[attachmentIndex] = attachment.copyWith(
                driveFileId: driveId,
              );
            }
            draft.uploadProgress = 1;
          });
        }
      }
    } on PlatformException catch (error) {
      if (mounted) {
        setState(
          () => this.error = error.message ?? 'Could not open the file picker.',
        );
      }
    } catch (error) {
      if (mounted) setState(() => this.error = error.toString());
    }
  }

  Future<String?> _uploadOrQueueAttachment({
    required VaultController controller,
    required _FieldDraft draft,
    required String id,
    required String path,
    required String fileName,
    required String mimeType,
  }) async {
    while (mounted) {
      final internetAvailable = await controller.hasInternetConnection();
      if (!mounted) return null;
      if (!internetAvailable) {
        setState(() => draft.uploadingAttachmentId = null);
        final choice = await showDialog<String>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            icon: const Icon(Icons.cloud_off_outlined),
            title: const Text('Google Drive is unreachable'),
            content: const Text(
              'One Key cannot reach Google Drive right now. Check your phone’s internet connection. You can keep this file on the device and upload it later from Settings.',
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, 'discard'),
                child: const Text('Discard file'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, 'keep'),
                child: const Text('Keep on device'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, 'retry'),
                child: const Text('Check connection'),
              ),
            ],
          ),
        );
        if (!mounted) return null;
        if (choice == 'keep') {
          await controller.cacheAttachment(
            id: id,
            path: path,
            status: 'pending',
          );
          return '';
        }
        if (choice != 'retry') return null;
        continue;
      }
      setState(() {
        draft.uploadingAttachmentId = id;
        draft.uploadProgress = 0;
      });
      try {
        final driveId = await controller.uploadAttachment(
          id: id,
          path: path,
          fileName: fileName,
          mimeType: mimeType,
          onProgress: (progress) {
            if (mounted) setState(() => draft.uploadProgress = progress);
          },
        );
        if (mounted) setState(() => draft.uploadingAttachmentId = null);
        return driveId;
      } catch (uploadError) {
        if (!mounted) return null;
        setState(() => draft.uploadingAttachmentId = null);
        final offline = DriveAttachmentException.isOfflineError(uploadError);
        final driveStatus = uploadError is DriveAttachmentException
            ? uploadError.statusCode
            : null;
        final content = offline
            ? 'One Key could not reach Google Drive. Check your phone’s internet connection. The file is still saved on this device; you can keep it here and upload it later from Settings.'
            : driveStatus == 401 || driveStatus == 403
            ? 'Google Drive did not authorize this upload. Confirm One Key has Drive access for the Google account signed in to the app, then retry. The file is still saved on this phone.'
            : 'The file is still saved on this phone, but Google Drive did not complete the backup. You can retry now or keep it here and upload it later from Settings.';
        final choice = await showDialog<String>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text(
              offline ? 'No internet connection' : 'Google Drive backup failed',
            ),
            content: Text(content),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, 'discard'),
                child: const Text('Discard file'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, 'keep'),
                child: const Text('Keep on device'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, 'retry'),
                child: const Text('Retry upload'),
              ),
            ],
          ),
        );
        if (!mounted) return null;
        if (choice == 'keep') {
          await controller.cacheAttachment(
            id: id,
            path: path,
            status: 'pending',
          );
          return '';
        }
        if (choice != 'retry') return null;
      }
    }
    return null;
  }

  Future<void> _removeDraftAttachment(
    _FieldDraft draft,
    VaultAttachment attachment,
  ) async {
    if (_stagedAttachmentIds.remove(attachment.id)) {
      await _vaultController?.removeLocalAttachment(attachment.id);
    }
    if (mounted) {
      setState(
        () => draft.attachments.removeWhere((item) => item.id == attachment.id),
      );
    }
  }

  Future<void> _clearDraftAttachments(_FieldDraft draft) async {
    final attachments = List<VaultAttachment>.of(draft.attachments);
    for (final attachment in attachments) {
      if (_stagedAttachmentIds.remove(attachment.id)) {
        await _vaultController?.removeLocalAttachment(attachment.id);
      }
    }
    if (mounted) setState(() => draft.attachments.clear());
  }

  void _removeField(int index) {
    final draft = fields.removeAt(index);
    for (final attachment in draft.attachments) {
      if (_stagedAttachmentIds.remove(attachment.id)) {
        unawaited(_vaultController?.removeLocalAttachment(attachment.id));
      }
    }
    draft.dispose();
    setState(() {});
  }

  Future<void> _save() async {
    final title = titleController.text.trim();
    final category = selectedCategory == _newCategory
        ? categoryController.text.trim()
        : selectedCategory;
    final filledFields = fields
        .where(
          (field) =>
              field.labelController.text.trim().isNotEmpty &&
              (_isAttachmentType(field.type)
                  ? field.attachments.isNotEmpty
                  : field.valueController.text.isNotEmpty),
        )
        .map(
          (field) => VaultField(
            label: field.labelController.text.trim(),
            value: field.valueController.text,
            type: field.type,
            protected: field.requiresBiometric,
            attachments: field.attachments,
          ),
        )
        .toList(growable: false);
    if (title.isEmpty || category.isEmpty || filledFields.isEmpty) {
      setState(
        () => error = 'Add a name, category, and at least one completed field.',
      );
      return;
    }
    setState(() {
      saving = true;
      error = null;
    });
    final controller = ProviderScope.containerOf(context).read(vaultProvider);
    final record = VaultRecord(
      id: widget.record?.id ?? controller.newRecordId(),
      title: title,
      category: category,
      fields: filledFields,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    _saved = true;
    Navigator.pop(context, record);
  }
}

class _FieldDraft {
  _FieldDraft({VaultField? field})
    : labelController = TextEditingController(text: field?.label ?? ''),
      valueController = TextEditingController(text: field?.value ?? ''),
      type = field?.type ?? VaultFieldType.text,
      protected = field?.requiresBiometric ?? false,
      attachments = List<VaultAttachment>.of(
        field?.allAttachments ?? const <VaultAttachment>[],
      );

  factory _FieldDraft.fromField(VaultField field) => _FieldDraft(field: field);

  final TextEditingController labelController;
  final TextEditingController valueController;
  VaultFieldType type;
  bool protected;
  final List<VaultAttachment> attachments;
  bool showValue = false;
  String? uploadingAttachmentId;
  double uploadProgress = 0;

  bool get requiresBiometric => protected || type == VaultFieldType.password;
  bool get uploading => uploadingAttachmentId != null;

  void appendAttachments(Iterable<VaultAttachment> additions) {
    final knownIds = attachments.map((item) => item.id).toSet();
    for (final attachment in additions) {
      if (knownIds.add(attachment.id)) attachments.add(attachment);
    }
  }

  void dispose() {
    labelController.dispose();
    valueController.dispose();
  }
}

class _SettingsScreen extends ConsumerStatefulWidget {
  const _SettingsScreen();

  @override
  ConsumerState<_SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<_SettingsScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(ref.read(vaultProvider).refreshRecoveryKeyBackupStatus());
      }
    });
  }

  Future<void> _connectDrive() async {
    try {
      await ref.read(vaultProvider).connectDrive();
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Google Drive is ready.')));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not connect Google Drive: $error')),
        );
      }
    }
  }

  Future<void> _syncDriveFiles() async {
    try {
      await ref.read(vaultProvider).syncDriveAttachments();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Google Drive cleanup is up to date.')),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not sync Google Drive files: $error')),
        );
      }
    }
  }

  Future<void> _showFirebaseDiagnostics() async {
    final controller = ref.read(vaultProvider);
    final diagnostic =
        controller.firebaseDiagnostic ??
        (controller.syncError == null
            ? null
            : 'Most recent Firebase error:\n${controller.syncError}');
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        icon: const Icon(Icons.developer_mode_outlined),
        title: const Text('Firebase diagnostics'),
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(
            child: SelectableText(
              diagnostic ?? 'No Firebase error has been recorded in this app session. Use Retry to check the current connection.',
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: diagnostic == null
                ? null
                : () async {
                    await Clipboard.setData(ClipboardData(text: diagnostic));
                    if (!dialogContext.mounted) return;
                    Navigator.pop(dialogContext);
                    if (!mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Firebase diagnostic copied.'),
                      ),
                    );
                  },
            child: const Text('Copy details'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'),
          ),
          FilledButton(
            onPressed: () async {
              Navigator.pop(dialogContext);
              await controller.sync();
              if (mounted) setState(() {});
            },
            child: const Text('Retry Firebase'),
          ),
        ],
      ),
    );
  }

  Future<void> _manageRecoveryKeyBackup() async {
    final controller = ref.read(vaultProvider);
    await controller.refreshRecoveryKeyBackupStatus();
    if (!mounted) return;
    switch (controller.recoveryKeyBackupStatus) {
      case RecoveryKeyBackupStatus.backedUp:
        await showDialog<void>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            icon: const Icon(Icons.cloud_done_outlined),
            title: const Text('Recovery key is backed up'),
            content: Text(
              'Firebase has a plaintext recovery key backup for ${controller.user?.email ?? 'this account'}.',
            ),
            actions: <Widget>[
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('Done'),
              ),
            ],
          ),
        );
        return;
      case RecoveryKeyBackupStatus.emailMismatch:
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'A recovery backup exists for a different email address.',
            ),
          ),
        );
        return;
      case RecoveryKeyBackupStatus.unavailable:
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not check Firebase. Reconnect and try again.'),
          ),
        );
        return;
      case RecoveryKeyBackupStatus.checking:
        return;
      case RecoveryKeyBackupStatus.notBackedUp:
        break;
    }

    if (!mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        icon: const Icon(Icons.key_outlined),
        title: const Text('Back up recovery key?'),
        content: Text(
          'One Key will save ${controller.user?.email ?? 'your Google email'} and this vault’s recovery key under your Firebase account. Both will be stored without encryption, so Firebase project administrators can read them. The app will still require you to enter the key when restoring a vault.',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Confirm backup'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    try {
      await controller.uploadRecoveryKeyBackup();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Recovery key backup uploaded.')),
        );
      }
    } catch (error) {
      final message = error.toString();
      if (message.contains('not saved on this device')) {
        final enteredKey = await _requestLegacyRecoveryKey();
        if (enteredKey == null || !mounted) return;
        try {
          await controller.uploadRecoveryKeyBackup(recoveryCode: enteredKey);
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Recovery key backup uploaded.')),
            );
          }
        } catch (legacyError) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('Could not upload recovery key: $legacyError'),
              ),
            );
          }
        }
        return;
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not upload recovery key: $error')),
        );
      }
    }
  }

  Future<String?> _requestLegacyRecoveryKey() async {
    final keyController = TextEditingController();
    final enteredKey = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Enter your existing recovery key once'),
        content: TextField(
          controller: keyController,
          autocorrect: false,
          enableSuggestions: false,
          obscureText: true,
          decoration: const InputDecoration(labelText: 'Recovery key'),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, keyController.text),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    keyController.dispose();
    return enteredKey;
  }

  @override
  Widget build(BuildContext context) {
    final controller = ref.watch(vaultProvider);
    final currentTheme = ref.watch(appThemeProvider).themeMode;
    final recoveryBackupSubtitle = switch (controller.recoveryKeyBackupStatus) {
      RecoveryKeyBackupStatus.checking => 'Checking Firebase…',
      RecoveryKeyBackupStatus.backedUp =>
        'Backed up to Firebase · ${controller.user?.email ?? 'account'}',
      RecoveryKeyBackupStatus.notBackedUp => 'Not backed up · Tap to back up',
      RecoveryKeyBackupStatus.emailMismatch =>
        'A backup exists for a different email',
      RecoveryKeyBackupStatus.unavailable =>
        'Could not check Firebase · Tap to retry',
    };
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        children: <Widget>[
          Container(
            padding: const EdgeInsets.all(17),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surface,
              borderRadius: BorderRadius.circular(18),
            ),
            child: Row(
              children: <Widget>[
                CircleAvatar(
                  backgroundColor: Theme.of(context).colorScheme.primary,
                  foregroundColor: Theme.of(context).scaffoldBackgroundColor,
                  child: Icon(Icons.person_outline_rounded),
                ),
                const SizedBox(width: 13),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        controller.user?.displayName ?? 'Google account',
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        controller.user?.email ?? '',
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 22),
          Text(
            'VAULT',
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              letterSpacing: 1.8,
              fontSize: 11,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 9),
          Container(
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surface,
              borderRadius: BorderRadius.circular(18),
            ),
            child: Column(
              children: <Widget>[
                ListTile(
                  leading: Icon(
                    Icons.cloud_sync_outlined,
                    color: Theme.of(context).colorScheme.secondary,
                  ),
                  title: const Text('Sync status'),
                  subtitle: Text(controller.syncStatus),
                  trailing: IconButton(
                    onPressed: () => ref.read(vaultProvider).sync(),
                    icon: const Icon(Icons.refresh_rounded),
                  ),
                ),
                Divider(
                  height: 1,
                  indent: 18,
                  endIndent: 18,
                  color: Theme.of(context).colorScheme.outlineVariant
                      .withValues(alpha: .55),
                ),
                ListTile(
                  leading: Icon(
                    Icons.developer_mode_outlined,
                    color: Theme.of(context).colorScheme.secondary,
                  ),
                  title: const Text('Firebase diagnostics'),
                  subtitle: Text(
                    controller.firebaseDiagnostic != null
                        ? 'Latest error captured · Tap to view or copy'
                        : controller.syncError != null
                        ? controller.syncError!
                        : 'No Firebase error recorded this session',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: _showFirebaseDiagnostics,
                ),
                Divider(
                  height: 1,
                  indent: 18,
                  endIndent: 18,
                  color: Theme.of(context).colorScheme.outlineVariant
                      .withValues(alpha: .55),
                ),
                ListTile(
                  leading: Icon(
                    Icons.enhanced_encryption_outlined,
                    color: Theme.of(context).colorScheme.secondary,
                  ),
                  title: Text('Encrypted vault'),
                  subtitle: Text('Protected locally and in Firebase'),
                ),
                Divider(
                  height: 1,
                  indent: 18,
                  endIndent: 18,
                  color: Theme.of(context).colorScheme.outlineVariant
                      .withValues(alpha: .55),
                ),
                ListTile(
                  leading: Icon(
                    Icons.add_to_drive_outlined,
                    color: Theme.of(context).colorScheme.secondary,
                  ),
                  title: const Text('Google Drive account'),
                  subtitle: Text(
                    'Must match ${controller.user?.email ?? 'your One Key account'}',
                  ),
                  trailing: TextButton(
                    onPressed: _connectDrive,
                    child: const Text('Connect'),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  'CLOUD BACKUPS',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    letterSpacing: 1.8,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Text(
                controller.pendingBackupCount == 0
                    ? 'All backed up'
                    : '${controller.pendingBackupCount} pending',
                style: TextStyle(
                  color: controller.pendingBackupCount == 0
                      ? Theme.of(context).colorScheme.secondary
                      : Theme.of(context).colorScheme.tertiary,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          Container(
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surface,
              borderRadius: BorderRadius.circular(18),
            ),
            child: controller.records.isEmpty
                ? const ListTile(
                    leading: Icon(Icons.cloud_done_outlined),
                    title: Text('Nothing saved yet'),
                    subtitle: Text('Saved details will appear here.'),
                  )
                : Column(
                    children: <Widget>[
                      for (
                        var index = 0;
                        index < controller.records.length;
                        index++
                      ) ...<Widget>[
                        if (index > 0)
                          Divider(
                            height: 1,
                            indent: 18,
                            endIndent: 18,
                            color: Theme.of(context).colorScheme.outlineVariant
                                .withValues(alpha: .55),
                          ),
                        Builder(
                          builder: (context) {
                            final record = controller.records[index];
                            final backedUp = controller.isRecordBackedUp(
                              record.id,
                            );
                            return ListTile(
                              leading: Icon(
                                backedUp
                                    ? Icons.cloud_done_outlined
                                    : Icons.cloud_upload_outlined,
                                color: backedUp
                                    ? Theme.of(context).colorScheme.secondary
                                    : Theme.of(context).colorScheme.tertiary,
                              ),
                              title: Text(
                                record.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                backedUp ? 'Backed up to Firebase' : 'Saved on this device · waiting to upload',
                              ),
                              trailing: backedUp
                                  ? const Icon(Icons.check_circle_outline)
                                  : const Icon(Icons.schedule_rounded),
                            );
                          },
                        ),
                      ],
                    ],
                  ),
          ),
          const SizedBox(height: 24),
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  'FILES IN GOOGLE DRIVE',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                    letterSpacing: 1.8,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              Text(
                controller.pendingDriveUploadCount == 0 &&
                        controller.pendingDriveDeletionCount == 0
                    ? 'All linked'
                    : '${controller.pendingDriveUploadCount} upload · ${controller.pendingDriveDeletionCount} cleanup',
                style: TextStyle(
                  color:
                      controller.pendingDriveUploadCount == 0 &&
                          controller.pendingDriveDeletionCount == 0
                      ? Theme.of(context).colorScheme.secondary
                      : Theme.of(context).colorScheme.tertiary,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          Container(
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surface,
              borderRadius: BorderRadius.circular(18),
            ),
            child:
                controller.pendingDriveAttachments.isEmpty &&
                    controller.pendingDriveDeletionCount == 0
                ? const ListTile(
                    leading: Icon(Icons.cloud_done_outlined),
                    title: Text('Drive folder is up to date'),
                    subtitle: Text(
                      'One Key keeps files linked to saved details.',
                    ),
                  )
                : Column(
                    children: <Widget>[
                      for (
                        var index = 0;
                        index < controller.pendingDriveAttachments.length;
                        index++
                      )
                        Builder(
                          builder: (context) {
                            final item =
                                controller.pendingDriveAttachments[index];
                            final progress = controller.driveProgress[item.id];
                            final error = controller.driveErrors[item.id];
                            return Column(
                              children: <Widget>[
                                if (index > 0)
                                  Divider(
                                    height: 1,
                                    indent: 18,
                                    endIndent: 18,
                                    color: Theme.of(context)
                                        .colorScheme
                                        .outlineVariant
                                        .withValues(alpha: .55),
                                  ),
                                ListTile(
                                  leading: Icon(
                                    item.attachment.mimeType.startsWith(
                                          'image/',
                                        )
                                        ? Icons.image_outlined
                                        : Icons.description_outlined,
                                    color: Theme.of(context)
                                        .colorScheme
                                        .secondary,
                                  ),
                                  title: Text(
                                    item.attachment.fileName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    error ??
                                        '${item.recordTitle} · ${item.label} · ${progress == null ? 'waiting' : '${(progress * 100).round()}%'}',
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  trailing: progress == null
                                      ? const Icon(Icons.schedule_rounded)
                                      : Text('${(progress * 100).round()}%'),
                                ),
                                if (progress != null)
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      18,
                                      0,
                                      18,
                                      12,
                                    ),
                                    child: LinearProgressIndicator(
                                      value: progress,
                                    ),
                                  ),
                              ],
                            );
                          },
                        ),
                      if (controller.pendingDriveDeletionCount > 0)
                        ListTile(
                          leading: Icon(
                            Icons.delete_outline_rounded,
                            color: Theme.of(context).colorScheme.tertiary,
                          ),
                          title: Text(
                            '${controller.pendingDriveDeletionCount} file${controller.pendingDriveDeletionCount == 1 ? '' : 's'} waiting to be removed',
                          ),
                          subtitle: const Text(
                            'Use refresh to remove unlinked files from Drive.',
                          ),
                          trailing: IconButton(
                            tooltip: 'Sync and clean Drive',
                            onPressed: _syncDriveFiles,
                            icon: const Icon(Icons.refresh_rounded),
                          ),
                        ),
                      if (controller.pendingDriveUploadCount > 0)
                        Padding(
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: <Widget>[
                              Text(
                                'Attachment files are uploaded to your Google Drive without encryption.',
                                style: TextStyle(
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant,
                                  fontSize: 11,
                                ),
                              ),
                              const SizedBox(height: 10),
                              FilledButton.icon(
                                onPressed: controller.driveProgress.isEmpty
                                    ? () => unawaited(
                                        ref
                                            .read(vaultProvider)
                                            .uploadPendingDriveAttachments(),
                                      )
                                    : null,
                                icon: const Icon(Icons.cloud_upload_outlined),
                                label: const Text('Upload waiting files'),
                              ),
                            ],
                          ),
                        ),
                      if (controller.pendingDriveUploadCount == 0 &&
                          controller.pendingDriveDeletionCount > 0)
                        const Padding(
                          padding: EdgeInsets.fromLTRB(14, 0, 14, 14),
                          child: Text(
                            'Linked local copies stay available while Drive cleanup is pending.',
                            style: TextStyle(fontSize: 11),
                          ),
                        ),
                    ],
                  ),
          ),
          const SizedBox(height: 24),
          Text(
            'APPEARANCE',
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              letterSpacing: 1.8,
              fontSize: 11,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 9),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surface,
              borderRadius: BorderRadius.circular(18),
            ),
            child: SegmentedButton<ThemeMode>(
              segments: const <ButtonSegment<ThemeMode>>[
                ButtonSegment(
                  value: ThemeMode.light,
                  icon: Icon(Icons.light_mode_outlined),
                  label: Text('Light'),
                ),
                ButtonSegment(
                  value: ThemeMode.dark,
                  icon: Icon(Icons.dark_mode_outlined),
                  label: Text('Dark'),
                ),
              ],
              selected: <ThemeMode>{currentTheme},
              onSelectionChanged: (selection) =>
                  unawaited(ref.read(appThemeProvider).select(selection.first)),
            ),
          ),
          const SizedBox(height: 24),
          Text(
            'SECURITY',
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
              letterSpacing: 1.8,
              fontSize: 11,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 9),
          Container(
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surface,
              borderRadius: BorderRadius.circular(18),
            ),
            child: Column(
              children: <Widget>[
                ListTile(
                  leading: Icon(
                    Icons.key_outlined,
                    color: Theme.of(context).colorScheme.secondary,
                  ),
                  title: const Text('Recovery key backup'),
                  subtitle: Text(recoveryBackupSubtitle),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: _manageRecoveryKeyBackup,
                ),
                Divider(
                  height: 1,
                  indent: 18,
                  endIndent: 18,
                  color: Theme.of(context).colorScheme.outlineVariant
                      .withValues(alpha: .55),
                ),
                ListTile(
                  leading: Icon(
                    Icons.password_rounded,
                    color: Theme.of(context).colorScheme.secondary,
                  ),
                  title: const Text('Change device password'),
                  subtitle: const Text(
                    'Protects credential details on this phone',
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () async {
                    final changed = await Navigator.of(context).push<bool>(
                      MaterialPageRoute<bool>(
                        builder: (_) =>
                            const _CredentialPasswordSettingsScreen(),
                      ),
                    );
                    if (changed == true && context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('Device password updated.'),
                        ),
                      );
                    }
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 26),
          OutlinedButton.icon(
            onPressed: () async {
              final confirm = await showDialog<bool>(
                context: context,
                builder: (dialogContext) => AlertDialog(
                  title: const Text('Sign out of One Key?'),
                  content: const Text(
                    'Your encrypted vault remains on this device and in your account. Protected details stay locked until you sign in again.',
                  ),
                  actions: <Widget>[
                    TextButton(
                      onPressed: () => Navigator.pop(dialogContext, false),
                      child: const Text('Cancel'),
                    ),
                    FilledButton(
                      onPressed: () => Navigator.pop(dialogContext, true),
                      child: const Text('Sign out'),
                    ),
                  ],
                ),
              );
              if (confirm == true && context.mounted) {
                await ref.read(vaultProvider).signOut();
                if (context.mounted) Navigator.pop(context);
              }
            },
            icon: const Icon(Icons.logout_rounded),
            label: const Text('Sign out'),
            style: OutlinedButton.styleFrom(
              foregroundColor: Theme.of(context).colorScheme.error,
              side: BorderSide(
                color: Theme.of(context).colorScheme.error
                    .withValues(alpha: .55),
              ),
              minimumSize: const Size.fromHeight(50),
            ),
          ),
          const SizedBox(height: 16),
          Center(
            child: Text(
              'One Key · Private by design',
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                fontSize: 11,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _CredentialPasswordSettingsScreen extends ConsumerStatefulWidget {
  const _CredentialPasswordSettingsScreen();

  @override
  ConsumerState<_CredentialPasswordSettingsScreen> createState() =>
      _CredentialPasswordSettingsScreenState();
}

class _CredentialPasswordSettingsScreenState
    extends ConsumerState<_CredentialPasswordSettingsScreen> {
  final oldController = TextEditingController();
  final recoveryController = TextEditingController();
  final newController = TextEditingController();
  final confirmController = TextEditingController();
  bool recoveryMode = false;
  bool obscure = true;
  bool busy = false;
  bool oldPasswordNumericOnly = false;
  String? error;

  @override
  void initState() {
    super.initState();
    unawaited(_applySecureWindow(true));
    unawaited(_loadPasswordType());
  }

  Future<void> _loadPasswordType() async {
    try {
      final numeric = await ref
          .read(vaultProvider)
          .isCredentialPasswordNumeric();
      if (mounted) setState(() => oldPasswordNumericOnly = numeric);
    } catch (_) {
      if (mounted) setState(() => oldPasswordNumericOnly = false);
    }
  }

  @override
  void dispose() {
    oldController.dispose();
    recoveryController.dispose();
    newController.dispose();
    confirmController.dispose();
    unawaited(_applySecureWindow(false));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(recoveryMode ? 'Reset device password' : 'Change password'),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
          children: <Widget>[
            Container(
              padding: const EdgeInsets.all(17),
              decoration: BoxDecoration(
                color: scheme.surface,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(Icons.phonelink_lock_rounded, color: scheme.primary),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      recoveryMode
                          ? 'The recovery key unlocks your vault key and lets you replace this device password. It is never uploaded with your password.'
                          : 'This password is kept on this device. It is separate from Google and your phone PIN.',
                      style: TextStyle(
                        color: scheme.onSurfaceVariant,
                        height: 1.45,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 18),
            if (recoveryMode)
              TextField(
                controller: recoveryController,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(
                  labelText: 'One Key recovery key',
                ),
              )
            else
              TextField(
                controller: oldController,
                obscureText: obscure,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: oldPasswordNumericOnly
                    ? TextInputType.number
                    : TextInputType.visiblePassword,
                decoration: const InputDecoration(
                  labelText: 'Current device password',
                ),
              ),
            const SizedBox(height: 12),
            TextField(
              controller: newController,
              obscureText: obscure,
              autocorrect: false,
              enableSuggestions: false,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: 'New device password',
                helperText: _containsOnlyDigits(newController.text)
                    ? 'Numbers only · unlock will use a number keypad'
                    : 'At least 4 characters · any characters work',
                suffixIcon: IconButton(
                  tooltip: obscure ? 'Show passwords' : 'Hide passwords',
                  onPressed: () => setState(() => obscure = !obscure),
                  icon: Icon(
                    obscure
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: confirmController,
              obscureText: obscure,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: _containsOnlyDigits(newController.text)
                  ? TextInputType.number
                  : TextInputType.visiblePassword,
              onSubmitted: (_) => _save(),
              decoration: const InputDecoration(
                labelText: 'Confirm new device password',
              ),
            ),
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: busy
                    ? null
                    : () => setState(() {
                        recoveryMode = !recoveryMode;
                        error = null;
                      }),
                icon: Icon(
                  recoveryMode ? Icons.arrow_back_rounded : Icons.key_rounded,
                ),
                label: Text(
                  recoveryMode
                      ? 'I know my current password'
                      : 'Forgot it? Reset with recovery key',
                ),
              ),
            ),
            if (error != null) ...<Widget>[
              const SizedBox(height: 8),
              _MessageBanner(message: error!, error: true),
            ],
            const SizedBox(height: 12),
            FilledButton(
              onPressed: busy ? null : _save,
              style: FilledButton.styleFrom(
                minimumSize: const Size.fromHeight(52),
              ),
              child: busy
                  ? const SizedBox(
                      width: 21,
                      height: 21,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(recoveryMode ? 'Reset password' : 'Update password'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _save() async {
    if (newController.text.length < 4) {
      setState(() => error = 'Use at least 4 characters for the new password.');
      return;
    }
    if (newController.text != confirmController.text) {
      setState(() => error = 'The new passwords do not match.');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final controller = ref.read(vaultProvider);
      if (recoveryMode) {
        await controller.resetCredentialPassword(
          recoveryCode: recoveryController.text,
          newPassword: newController.text,
        );
      } else {
        await controller.changeCredentialPassword(
          oldPassword: oldController.text,
          newPassword: newController.text,
        );
      }
      if (mounted) Navigator.pop(context, true);
    } catch (failure) {
      if (mounted) setState(() => error = failure.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }
}

class _SectionIcon extends StatelessWidget {
  const _SectionIcon({required this.icon});
  final IconData icon;

  @override
  Widget build(BuildContext context) => Container(
    width: 54,
    height: 54,
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.primary.withValues(alpha: .11),
      borderRadius: BorderRadius.circular(17),
    ),
    child: Icon(icon, color: Theme.of(context).colorScheme.secondary, size: 25),
  );
}

class _MessageBanner extends StatelessWidget {
  const _MessageBanner({required this.message, this.error = false});
  final String message;
  final bool error;

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: error
          ? Theme.of(context).colorScheme.errorContainer
          : Theme.of(context).colorScheme.primaryContainer,
      borderRadius: BorderRadius.circular(12),
    ),
    child: Text(
      message,
      style: TextStyle(
        color: error
            ? Theme.of(context).colorScheme.onErrorContainer
            : Theme.of(context).colorScheme.onPrimaryContainer,
        fontSize: 12,
        height: 1.45,
      ),
    ),
  );
}

IconData _categoryIcon(String category) {
  final value = category.toLowerCase();
  if (value.contains('login') ||
      value.contains('account') ||
      value.contains('password')) {
    return Icons.password_rounded;
  }
  if (value.contains('identity') || value.contains('id')) {
    return Icons.badge_outlined;
  }
  if (value.contains('address') || value.contains('home')) {
    return Icons.home_outlined;
  }
  if (value.contains('contact') || value.contains('phone')) {
    return Icons.contact_phone_outlined;
  }
  if (value.contains('card') || value.contains('bank')) {
    return Icons.credit_card_outlined;
  }
  if (value.contains('note')) {
    return Icons.sticky_note_2_outlined;
  }
  return Icons.folder_open_outlined;
}

bool _containsOnlyDigits(String value) =>
    value.isNotEmpty && RegExp(r'^[0-9]+$').hasMatch(value);
