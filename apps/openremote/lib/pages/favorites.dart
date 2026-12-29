// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:openremote_client/openremote_client.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../assist_dialogs.dart';
import '../chrome.dart';
import '../session_window.dart';
import '../state.dart';
import '../strings.dart';
import 'controlled.dart' show platformOf;

/// Connects to [fav] with its saved code, or asks for one first.
void connectFavorite(
  BuildContext context,
  FavoriteDevice fav, {
  bool view = false,
}) {
  if (fav.hasSavedCode) {
    unawaited(
      openAssistSession(
        context,
        assistId: fav.assistId,
        displayName: fav.displayName,
        useFavoriteCode: true,
        fromFavorite: true,
        platform: fav.platform.isEmpty ? null : fav.platform,
        view: view,
      ),
    );
    return;
  }
  unawaited(showConnectFavoriteDialog(context, fav, view: view));
}

/// Bookmarked partner devices ("收藏设备") for one-click remote assistance.
class FavoritesPage extends StatefulWidget {
  const FavoritesPage({super.key, this.embedded = false});

  final bool embedded;

  @override
  State<FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends State<FavoritesPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(AppScope.of(context).refreshFavorites());
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final m = context.or.metrics;
    final c = context.or.colors;
    final t = context.or.text;
    final g = AppScope.of(context);
    final list = g.favorites;

    final addButton = ORGlassBarButton.action(
      ORButton(
        label: s.addFavorite,
        variant: ORButtonVariant.secondary,
        size: ORButtonSize.small,
        icon: AppIcons.add,
        onPressed: () => showAddFavoriteDialog(context),
      ),
    );

    final listContent = ListView(
      padding: EdgeInsets.fromLTRB(
        m.pagePadding,
        widget.embedded ? ORSpace.md : (m.isPhone ? ORSpace.xl : m.pagePadding),
        m.pagePadding,
        120,
      ),
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 980),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!m.isPhone || widget.embedded)
                  Padding(
                    padding: const EdgeInsets.only(bottom: ORSpace.lg),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        ORGlassBarButton.icon('arrow.clockwise',
                          ORIconButton(
                            icon: AppIcons.refresh,
                            tooltip: s.refresh,
                            onPressed: g.favoritesLoading
                                ? null
                                : () => unawaited(g.refreshFavorites()),
                          ),
                        ),
                        const SizedBox(width: ORSpace.xs),
                        addButton,
                      ],
                    ),
                  ),
                if (g.favoritesError != null) ...[
                  Padding(
                    padding: const EdgeInsets.only(bottom: ORSpace.md),
                    child: Text(
                      s.said(g.favoritesError!),
                      style: t.caption.copyWith(color: c.danger),
                    ),
                  ),
                ],
                if (list.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: ORSpace.xxl),
                    child: OREmptyState(
                      icon: AppIcons.star,
                      title: s.emptyFavoritesTitle,
                      message: s.emptyFavoritesHint,
                      action: ORButton(
                        label: s.addFavorite,
                        icon: AppIcons.add,
                        onPressed: () => showAddFavoriteDialog(context),
                      ),
                    ),
                  )
                else
                  for (final fav in list)
                    Padding(
                      padding: const EdgeInsets.only(bottom: ORSpace.md),
                      child: _FavoriteRowCard(
                        favorite: fav,
                        onConnect: fav.available
                            ? () => connectFavorite(context, fav)
                            : null,
                        onViewOnly: fav.available
                            ? () => connectFavorite(context, fav, view: true)
                            : null,
                        onConnectWithCode: fav.available
                            ? () => showConnectFavoriteDialog(context, fav)
                            : null,
                        onEdit: () => showEditFavoriteDialog(context, fav),
                        onRemove: () => showRemoveFavoriteDialog(context, fav),
                      ),
                    ),
              ],
            ),
          ),
        ),
      ],
    );

    if (widget.embedded) return listContent;

    return ColoredBox(
      color: m.isPhone ? c.background : context.or.pageBackground,
      child: Column(
        children: [
          if (m.isPhone)
            ORTopBar(title: Text(s.favorites), actions: [addButton])
          else
            ORTopBar(
              title: Text(s.favorites, style: t.headline),
              actions: const [ToolbarActions()],
            ),
          Expanded(child: listContent),
        ],
      ),
    );
  }
}

class _FavoriteRowCard extends StatelessWidget {
  const _FavoriteRowCard({
    required this.favorite,
    this.onConnect,
    this.onViewOnly,
    this.onConnectWithCode,
    required this.onEdit,
    required this.onRemove,
  });

  final FavoriteDevice favorite;
  final VoidCallback? onConnect;
  final VoidCallback? onViewOnly;
  final VoidCallback? onConnectWithCode;
  final VoidCallback onEdit;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final c = context.or.colors;
    final m = context.or.metrics;
    final fav = favorite;
    final presence = fav.online && fav.acceptsAssist
        ? (fav.busy ? ORPresence.busy : ORPresence.online)
        : ORPresence.offline;
    final formattedId = formatAssistId(fav.assistId);
    final subtitleParts = <String>[
      formattedId,
      if (fav.alias.isNotEmpty && fav.name.isNotEmpty && fav.alias != fav.name)
        fav.name,
      if (!fav.acceptsAssist)
        s.assistNotEnabled
      else if (fav.busy)
        s.busy
      else if (fav.online)
        s.online
      else
        s.offline,
    ];

    return ORCard(
      padding: EdgeInsets.zero,
      clip: true,
      child: ORDeviceRow(
        name: fav.displayName,
        platform: fav.platform.isEmpty
            ? ORDevicePlatform.cloud
            : platformOf(fav.platform),
        presence: presence,
        subtitle: subtitleParts.join(' · '),
        tag: fav.hasSavedCode ? s.savedCodeBadge : null,
        onTap: onConnect,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!m.isPhone) ...[
              ORButton(
                label: s.connect,
                size: ORButtonSize.small,
                onPressed: onConnect,
              ),
              const SizedBox(width: ORSpace.xs),
            ],
            Builder(
              builder: (anchor) => ORIconButton(
                icon: ORIcons.more,
                tooltip: s.more,
                onPressed: () => showOUPopover<void>(
                  anchor,
                  builder: (ctx) => ORMenuPanel(
                    width: 188,
                    entries: [
                      if (onConnect != null)
                        ORMenuItem(
                          label: s.connect,
                          icon: AppIcons.desktop,
                          onTap: () {
                            Navigator.pop(ctx);
                            onConnect!();
                          },
                        ),
                      if (onViewOnly != null)
                        ORMenuItem(
                          label: s.viewMode,
                          icon: AppIcons.visibility,
                          onTap: () {
                            Navigator.pop(ctx);
                            onViewOnly!();
                          },
                        ),
                      if (onConnectWithCode != null)
                        ORMenuItem(
                          label: s.connectWithCode,
                          icon: AppIcons.vpnKey,
                          onTap: () {
                            Navigator.pop(ctx);
                            onConnectWithCode!();
                          },
                        ),
                      if (onConnect != null) const ORMenuDivider(),
                      ORMenuItem(
                        label: s.editFavorite,
                        icon: AppIcons.edit,
                        onTap: () {
                          Navigator.pop(ctx);
                          onEdit();
                        },
                      ),
                      ORMenuItem(
                        label: s.remove,
                        icon: AppIcons.delete,
                        destructive: true,
                        onTap: () {
                          Navigator.pop(ctx);
                          onRemove();
                        },
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (m.isPhone && onConnect != null)
              Icon(ORIcons.chevronRight, size: 14, color: c.textTertiary),
          ],
        ),
      ),
    );
  }
}

/// Phone "收藏设备" section on the assist tab: the same thumbnail cards as
class PhoneFavoritesPage extends StatelessWidget {
  const PhoneFavoritesPage({super.key});

  @override
  Widget build(BuildContext context) {
    final g = AppScope.of(context);
    final s = S.of(context);
    final list = g.favorites;
    void add() => unawaited(showAddFavoriteDialog(context));
    return Scaffold(
      backgroundColor: context.or.colors.background,
      appBar: ORTopBar.page(
        title: Text(s.favorites),
        actions: [
          if (list.isNotEmpty)
            ORIconButton(icon: AppIcons.add, tooltip: s.addFavorite, onPressed: add),
        ],
      ),
      body: SafeArea(
        top: false,
        child: ORPullToRefresh(
          onRefresh: g.refreshFavorites,
          child: CustomScrollView(
            slivers: [
              if (list.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: g.favoritesLoading
                      ? ORLoadingState(message: s.loadingFavorites)
                      : OREmptyState(
                          title: s.reason(g.favoritesError) ?? s.emptyFavoritesTitle,
                          icon: AppIcons.star,
                          action: TextButton(
                            onPressed: g.favoritesError == null ? add : g.refreshFavorites,
                            child: Text(g.favoritesError == null ? s.addFavorite : s.retry),
                          ),
                        ),
                )
              else
                SliverPadding(
                  padding: EdgeInsets.all(context.or.metrics.pagePadding),
                  sliver: SliverList.list(children: [
                    if (g.favoritesError case final error?)
                      Text(error, style: context.or.text.label.copyWith(color: context.or.colors.danger)),
                    for (final favorite in list) ...[
                      _FavoriteThumbCard(favorite: favorite),
                      const SizedBox(height: ORSpace.md),
                    ],
                  ]),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class AssistFavorites extends StatelessWidget {
  const AssistFavorites({super.key, required this.twoColumns});
  final bool twoColumns;

  @override
  Widget build(BuildContext context) {
    final g = AppScope.of(context);
    final s = S.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: Text(s.favorites, style: context.or.text.headline)),
            ORButton(
              label: s.addFavorite,
              variant: ORButtonVariant.ghost,
              onPressed: () => showAddFavoriteDialog(context),
            ),
          ],
        ),
        const SizedBox(height: ORSpace.md),
        if (g.favoritesError case final error?)
          TextButton(
            onPressed: g.refreshFavorites,
            child: Text(
              '$error · '
              '${s.retry}',
            ),
          )
        else if (g.favorites.isEmpty)
          ORCard(child: Text(g.favoritesLoading ? s.loadingFavorites : s.emptyFavoritesTitle)),
        LayoutBuilder(
          builder: (context, box) => Wrap(
            spacing: ORSpace.md,
            runSpacing: ORSpace.md,
            children: [
              for (final favorite in g.favorites)
                SizedBox(
                  width: twoColumns ? (box.maxWidth - ORSpace.md) / 2 : box.maxWidth,
                  child: _FavoriteThumbCard(favorite: favorite, vertical: twoColumns),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _FavoriteThumbCard extends StatelessWidget {
  const _FavoriteThumbCard({required this.favorite, this.vertical = false});
  final bool vertical;

  final FavoriteDevice favorite;

  Future<void> _actions(BuildContext context) async {
    final s = S.of(context);
    final fav = favorite;
    final t = context.or.text;
    final idText = formatAssistId(fav.assistId);
    final detail = [
      if (fav.name.isNotEmpty && fav.name != fav.displayName) fav.name,
      if (idText != fav.displayName) idText,
    ].join(' · ');
    final action = await showOUSheet<String>(
      context,
      builder: (context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              ORSpace.lg,
              0,
              ORSpace.lg,
              ORSpace.sm,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  fav.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: t.bodyStrong,
                ),
                if (detail.isNotEmpty) Text(detail, style: t.caption),
              ],
            ),
          ),
          if (fav.available) ...[
            ORListRow(
              icon: AppIcons.desktop,
              title: s.connect,
              onTap: () => Navigator.pop(context, 'connect'),
            ),
            ORListRow(
              icon: AppIcons.visibility,
              title: s.viewOnly,
              onTap: () => Navigator.pop(context, 'view'),
            ),
            ORListRow(
              icon: AppIcons.vpnKey,
              title: s.connectWithCode,
              onTap: () => Navigator.pop(context, 'code'),
            ),
          ],
          ORListRow(
            icon: AppIcons.edit,
            title: s.editFavorite,
            onTap: () => Navigator.pop(context, 'edit'),
          ),
          ORListRow(
            icon: AppIcons.delete,
            title: s.remove,
            destructive: true,
            onTap: () => Navigator.pop(context, 'remove'),
          ),
        ],
      ),
    );
    if (!context.mounted) return;
    switch (action) {
      case 'connect':
        connectFavorite(context, fav);
      case 'view':
        connectFavorite(context, fav, view: true);
      case 'code':
        await showConnectFavoriteDialog(context, fav);
      case 'edit':
        await showEditFavoriteDialog(context, fav);
      case 'remove':
        await showRemoveFavoriteDialog(context, fav);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final t = context.or.text;
    final fav = favorite;
    final presence = fav.online && fav.acceptsAssist
        ? (fav.busy ? ORPresence.busy : ORPresence.online)
        : ORPresence.offline;
    final idText = formatAssistId(fav.assistId);
    final meta = [
      if (idText != fav.displayName) idText,
      if (!fav.acceptsAssist)
        s.assistNotEnabled
      else if (presence == ORPresence.offline)
        s.offline,
    ].join(' · ');
    return ORDeviceThumbCard(
      name: fav.displayName,
      vertical: vertical,
      platform: fav.platform.isEmpty
          ? ORDevicePlatform.cloud
          : platformOf(fav.platform),
      presence: presence,
      statusLabel: presence == ORPresence.busy ? s.busy : s.online,
      wallpaperSeed: fav.assistId.codeUnits.fold(0, (a, b) => a + b) % 6,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (meta.isNotEmpty)
            Flexible(
              child: Text(
                meta,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: t.caption.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          if (fav.hasSavedCode) ...[
            if (meta.isNotEmpty) const SizedBox(width: ORSpace.sm - 2),
            ORTag(label: s.savedCodeBadge),
          ],
        ],
      ),
      onTap: fav.available
          ? () => connectFavorite(context, fav)
          : () => unawaited(_actions(context)),
      onLongPress: () => unawaited(_actions(context)),
    );
  }
}
