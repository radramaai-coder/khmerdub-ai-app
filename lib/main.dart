import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:provider/provider.dart';

import 'providers/app_state.dart';
import 'screens/main_shell.dart';
import 'theme/app_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final appState = AppState();
  runApp(KhmerDubApp(appState: appState, showSplash: true));
}

class KhmerDubApp extends StatefulWidget {
  final AppState appState;
  final bool showSplash;

  const KhmerDubApp({
    super.key,
    required this.appState,
    this.showSplash = false,
  });

  @override
  State<KhmerDubApp> createState() => _KhmerDubAppState();
}

class _KhmerDubAppState extends State<KhmerDubApp> {
  late bool _isBooting;
  double _bootProgress = 0.15;
  String _bootLabel = 'កំពុងចាប់ផ្តើម KhmerDub AI...';

  @override
  void initState() {
    super.initState();
    _isBooting = widget.showSplash;
    if (_isBooting) {
      unawaited(_runStartupSequence());
    }
  }

  Future<void> _runStartupSequence() async {
    final startedAt = DateTime.now();
    if (mounted) {
      setState(() {
        _bootProgress = 0.35;
        _bootLabel = 'កំពុងផ្ទុកការកំណត់ និងគម្រោង...';
      });
    }
    try {
      await widget.appState.initialize();
    } catch (_) {
      // Proceed to main shell even if a non-critical preference fails to load.
    }
    if (mounted) {
      setState(() {
        _bootProgress = 0.85;
        _bootLabel = 'កំពុងរៀបចំប្រព័ន្ធ AI & Audio...';
      });
    }
    final elapsed = DateTime.now().difference(startedAt);
    const minDuration = Duration(milliseconds: 900);
    if (elapsed < minDuration) {
      await Future<void>.delayed(minDuration - elapsed);
    }
    if (mounted) {
      setState(() {
        _bootProgress = 1.0;
        _bootLabel = 'រួចរាល់!';
      });
      await Future<void>.delayed(const Duration(milliseconds: 140));
    }
    if (mounted) {
      setState(() => _isBooting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider<AppState>.value(
      value: widget.appState,
      child: Consumer<AppState>(
        builder: (context, state, _) {
          final isDark = state.settings.isDarkMode;
          SystemChrome.setSystemUIOverlayStyle(
            SystemUiOverlayStyle(
              statusBarColor:
                  isDark ? AppColors.background : AppColors.lightBackground,
              statusBarIconBrightness:
                  isDark ? Brightness.light : Brightness.dark,
              systemNavigationBarColor:
                  isDark ? AppColors.cardSurface : AppColors.lightCardSurface,
              systemNavigationBarIconBrightness:
                  isDark ? Brightness.light : Brightness.dark,
            ),
          );

          return MaterialApp(
            title: 'KhmerDub AI',
            debugShowCheckedModeBanner: false,
            themeMode: isDark ? ThemeMode.dark : ThemeMode.light,
            theme: AppTheme.buildLightTheme(),
            darkTheme: AppTheme.buildDarkTheme(),
            home: _isBooting
                ? _SplashLoadingScreen(
                    progress: _bootProgress,
                    statusLabel: _bootLabel,
                  )
                : const WithForegroundTask(child: MainShell()),
          );
        },
      ),
    );
  }
}

class _SplashLoadingScreen extends StatelessWidget {
  final double progress;
  final String statusLabel;

  const _SplashLoadingScreen({
    required this.progress,
    required this.statusLabel,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Scaffold(
      backgroundColor: palette.background,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Logo 1: App Emblem
                Container(
                  width: 96,
                  height: 96,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(24),
                    boxShadow: [
                      BoxShadow(
                        color: AppColors.primaryStart.withValues(alpha: 0.38),
                        blurRadius: 24,
                        offset: const Offset(0, 10),
                      ),
                    ],
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(24),
                    child: Image.asset(
                      'assets/images/logo_app.png',
                      fit: BoxFit.cover,
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                // Logo 2: Wordmark
                Image.asset(
                  'assets/images/logo_header.png',
                  height: 54,
                  fit: BoxFit.contain,
                ),
                const SizedBox(height: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.primaryStart.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(
                      color: AppColors.primaryStart.withValues(alpha: 0.35),
                    ),
                  ),
                  child: const Text(
                    'v2.5.0 • arm64-v8a',
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: AppColors.primaryStart,
                    ),
                  ),
                ),
                const SizedBox(height: 28),
                SizedBox(
                  width: 210,
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: TweenAnimationBuilder<double>(
                      tween: Tween<double>(begin: 0.05, end: progress),
                      duration: const Duration(milliseconds: 280),
                      builder: (context, value, _) {
                        return LinearProgressIndicator(
                          value: value,
                          minHeight: 5,
                          backgroundColor: palette.border,
                          valueColor: const AlwaysStoppedAnimation<Color>(
                            AppColors.primaryStart,
                          ),
                        );
                      },
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  statusLabel,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: palette.textSecondary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
