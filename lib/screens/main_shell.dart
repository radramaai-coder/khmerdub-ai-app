import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/app_state.dart';
import '../theme/app_theme.dart';
import 'batch_screen.dart';
import 'editor_screen.dart';
import 'home_screen.dart';
import 'settings_screen.dart';

class MainShell extends StatelessWidget {
  const MainShell({super.key});

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final palette = AppPalette.of(context);

    return Scaffold(
      backgroundColor: palette.background,
      body: SafeArea(
        child: Column(
          children: [
            _TopBrandHeader(
              statusLabel: state.offlineHeaderStatusLabel,
              isReady: state.isOfflineAiReady,
              isDarkMode: state.settings.isDarkMode,
              onToggleTheme: state.toggleThemeMode,
            ),
            Expanded(
              child: IndexedStack(
                index: state.currentTabIndex,
                children: const [
                  HomeScreen(),
                  BatchScreen(),
                  EditorScreen(),
                  SettingsScreen(),
                ],
              ),
            ),
          ],
        ),
      ),
      bottomNavigationBar: _OneHandedBottomNav(
        currentIndex: state.currentTabIndex,
        onTap: state.setTab,
      ),
    );
  }
}

class _TopBrandHeader extends StatelessWidget {
  final String statusLabel;
  final bool isReady;
  final bool isDarkMode;
  final VoidCallback onToggleTheme;

  const _TopBrandHeader({
    required this.statusLabel,
    required this.isReady,
    required this.isDarkMode,
    required this.onToggleTheme,
  });

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);

    return Container(
      padding: const EdgeInsets.fromLTRB(10, 6, 8, 6),
      decoration: BoxDecoration(
        color: palette.background,
        border: Border(
          bottom: BorderSide(color: palette.border, width: 1),
        ),
      ),
      child: Row(
        children: [
          // Logo 2: In-app brand wordmark
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Image.asset(
              'assets/images/logo_header.png',
              height: 30,
              fit: BoxFit.contain,
              errorBuilder: (_, __, ___) => Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  gradient: AppColors.primaryGradient,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: const Icon(
                  Icons.graphic_eq_rounded,
                  color: Colors.white,
                  size: 16,
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          // App Name + arm64-v8a pill (compact, never truncates)
          Flexible(
            flex: 0,
            child: Text(
              'KhmerDub AI',
              maxLines: 1,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                color: palette.textPrimary,
                letterSpacing: -0.2,
              ),
            ),
          ),
          const SizedBox(width: 4),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
            decoration: BoxDecoration(
              color: AppColors.primaryStart.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(5),
              border: Border.all(
                color: AppColors.primaryStart.withValues(alpha: 0.4),
              ),
            ),
            child: Text(
              'arm64-v8a',
              style: TextStyle(
                fontSize: 8.5,
                fontWeight: FontWeight.w600,
                color: isDarkMode
                    ? const Color(0xFFC4B5FD)
                    : AppColors.primaryStart,
                height: 1.2,
              ),
            ),
          ),
          const Spacer(),
          // 1-tap Light / Dark Mode Toggle
          Tooltip(
            message: isDarkMode ? 'ប្តូរទៅពណ៌ស (Light)' : 'ប្តូរទៅពណ៌ខ្មៅ (Dark)',
            child: InkWell(
              onTap: onToggleTheme,
              borderRadius: BorderRadius.circular(999),
              child: Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: palette.cardSurface,
                  shape: BoxShape.circle,
                  border: Border.all(color: palette.border),
                ),
                child: Icon(
                  isDarkMode
                      ? Icons.light_mode_rounded
                      : Icons.dark_mode_rounded,
                  size: 15,
                  color: isDarkMode
                      ? const Color(0xFFFBBF24)
                      : AppColors.primaryStart,
                ),
              ),
            ),
          ),
          const SizedBox(width: 5),
          // Offline AI Ready Status Pill
          Flexible(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
              decoration: BoxDecoration(
                color: AppColors.success.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: AppColors.success.withValues(alpha: 0.35),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 5.5,
                    height: 5.5,
                    decoration: BoxDecoration(
                      color: isReady ? AppColors.success : AppColors.warning,
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: (isReady
                                  ? AppColors.success
                                  : AppColors.warning)
                              .withValues(alpha: 0.65),
                          blurRadius: 5,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      statusLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w600,
                        color: AppColors.success,
                        height: 1.2,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _OneHandedBottomNav extends StatelessWidget {
  final int currentIndex;
  final ValueChanged<int> onTap;

  const _OneHandedBottomNav({
    required this.currentIndex,
    required this.onTap,
  });

  static const List<({IconData icon, IconData activeIcon, String label})>
      _items = [
    (
      icon: Icons.home_outlined,
      activeIcon: Icons.home_rounded,
      label: 'ទំព័រដើម',
    ),
    (
      icon: Icons.layers_outlined,
      activeIcon: Icons.layers_rounded,
      label: 'បកប្រែជាបាច់',
    ),
    (
      icon: Icons.movie_edit,
      activeIcon: Icons.movie_creation_rounded,
      label: 'កែសម្រួល',
    ),
    (
      icon: Icons.settings_outlined,
      activeIcon: Icons.settings_rounded,
      label: 'ការកំណត់',
    ),
  ];

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);

    return Container(
      decoration: BoxDecoration(
        color: palette.cardSurface,
        border: Border(
          top: BorderSide(color: palette.border, width: 1),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 5),
          child: Row(
            children: List.generate(_items.length, (idx) {
              final item = _items[idx];
              final selected = idx == currentIndex;
              return Expanded(
                child: InkWell(
                  onTap: () => onTap(idx),
                  borderRadius: BorderRadius.circular(11),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 160),
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    decoration: BoxDecoration(
                      color: selected
                          ? AppColors.primaryStart.withValues(alpha: 0.14)
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          selected ? item.activeIcon : item.icon,
                          size: 19,
                          color: selected
                              ? AppColors.primaryStart
                              : palette.textSecondary,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          item.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight:
                                selected ? FontWeight.w700 : FontWeight.w500,
                            color: selected
                                ? palette.textPrimary
                                : palette.textSecondary,
                            height: 1.2,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }),
          ),
        ),
      ),
    );
  }
}
