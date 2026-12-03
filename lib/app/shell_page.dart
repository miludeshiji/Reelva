import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:reelva/app/desktop_preferences.dart';
import 'package:reelva/app/theme/reelva_theme.dart';
import 'package:reelva/shared/widgets/glass_navigation.dart';

class AnimatedBranchContainer extends StatelessWidget {
  const AnimatedBranchContainer({
    super.key,
    required this.currentIndex,
    required this.children,
  });

  final int currentIndex;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 300);

    return Stack(
      fit: StackFit.expand,
      children: [
        for (var index = 0; index < children.length; index++)
          TweenAnimationBuilder<double>(
            tween: Tween(
              begin: index == currentIndex ? 1 : 0,
              end: index == currentIndex ? 1 : 0,
            ),
            duration: duration,
            curve: Curves.easeInOutCubic,
            builder: (context, opacity, child) => Offstage(
              offstage: opacity == 0,
              child: Opacity(opacity: opacity, child: child),
            ),
            child: IgnorePointer(
              ignoring: index != currentIndex,
              child: ExcludeFocus(
                excluding: index != currentIndex,
                child: ExcludeSemantics(
                  excluding: index != currentIndex,
                  child: TickerMode(
                    enabled: index == currentIndex,
                    child: children[index],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class AppShell extends StatelessWidget {
  const AppShell({super.key, required this.navigationShell});

  final StatefulNavigationShell navigationShell;

  void _onDestinationSelected(int index) {
    navigationShell.goBranch(
      index,
      initialLocation: index == navigationShell.currentIndex,
    );
  }

  @override
  Widget build(BuildContext context) {
    final isWide =
        MediaQuery.sizeOf(context).width >= ReelvaDesign.desktopBreakpoint;
    final showBottomNavigationBar =
        !isWide &&
        const {
          '/',
          '/library',
          '/sources',
          '/settings',
        }.contains(GoRouterState.of(context).uri.path);

    return Consumer(
      child: RepaintBoundary(
        child: Scaffold(
          backgroundColor: ReelvaDesign.background,
          extendBody: showBottomNavigationBar,
          body: navigationShell,
          bottomNavigationBar: showBottomNavigationBar
              ? GlassBottomNavigationBar(
                  selectedIndex: navigationShell.currentIndex,
                  onDestinationSelected: _onDestinationSelected,
                )
              : null,
        ),
      ),
      builder: (context, ref, content) {
        final isCollapsed = ref.watch(sidebarCollapsedProvider);
        final sidebar = isWide
            ? Material(
                color: ReelvaDesign.background,
                child: GlassSidebar(
                  isCollapsed: isCollapsed,
                  selectedIndex: navigationShell.currentIndex,
                  onDestinationSelected: _onDestinationSelected,
                  onToggle: ref.read(sidebarCollapsedProvider.notifier).toggle,
                ),
              )
            : null;
        return TweenAnimationBuilder<double>(
          tween: Tween(
            end: isCollapsed
                ? GlassSidebar.collapsedWidth
                : GlassSidebar.expandedWidth,
          ),
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : GlassSidebar.transitionDuration,
          curve: Curves.easeInOutCubic,
          child: content,
          builder: (context, sidebarWidth, child) {
            final visibleWidth = isWide ? sidebarWidth : 0.0;
            // 过渡中沿用较宽的内容布局，完全展开时才收窄。平移后裁掉窗外的内容。
            final contentInset =
                isWide && sidebarWidth != GlassSidebar.expandedWidth
                ? GlassSidebar.collapsedWidth
                : visibleWidth;
            return Stack(
              children: [
                if (sidebar != null)
                  Positioned(
                    left: 0,
                    top: 0,
                    bottom: 0,
                    width: sidebarWidth,
                    child: sidebar,
                  ),
                Positioned.fill(
                  left: contentInset,
                  child: ClipRect(
                    child: Transform.translate(
                      offset: Offset(visibleWidth - contentInset, 0),
                      child: child,
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}
