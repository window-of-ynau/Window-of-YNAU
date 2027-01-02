// Commercial Encrypted Knowledge Pack Controller & Management Panel.
//
// Connects `KbPackEngine`, optional `KbSyncClient`, and optional direct HTTP
// redeem endpoint (`POST /api/v1/entitlements/redeem`). Uses `context.tokens`
// exclusively for full light/dark theme support and `KbPackS` for all zh-CN
// user-visible copy.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../core/kb/kb_engine.dart';
import '../core/kb/kb_models.dart';
import '../core/kb/kb_sync_client.dart';
import '../l10n/memory_kb_strings.dart';
import '../theme/yunong_tokens.dart';
import '../ui/workbench_chrome.dart';

/// Immutable UI snapshot for a single commercial encrypted knowledge pack.
class KbPackItemView {
  const KbPackItemView({
    required this.packId,
    required this.title,
    required this.description,
    required this.version,
    required this.state,
    this.remoteVersion,
    this.leaseExpiresAt,
    this.lastSyncedAt = '',
  });

  final String packId;
  final String title;
  final String description;
  final int version;
  final int? remoteVersion;
  final KbPackState state;
  final DateTime? leaseExpiresAt;
  final String lastSyncedAt;

  String get displayTitle => title.trim().isNotEmpty ? title.trim() : packId;

  /// Returns positive remaining duration, `Duration.zero` if expired, or `null`
  /// when no lease has ever been stored.
  Duration? remainingLeaseAt(DateTime now) {
    final DateTime? expires = leaseExpiresAt;
    if (expires == null) {
      return null;
    }
    final Duration diff = expires.toUtc().difference(now.toUtc());
    return diff.isNegative ? Duration.zero : diff;
  }
}

/// State controller powering [KbPackPanel].
class KbPackController extends ChangeNotifier {
  KbPackController({
    required this.engine,
    this.syncClient,
    this.httpClient,
    this.serverBaseUrl,
    this.accessTokenProvider,
    String? pinnedPubkeyB64,
    DateTime Function()? clock,
  })  : _pinnedPubkeyB64 = _resolvePinnedPubkey(pinnedPubkeyB64),
        _clock = clock ?? (() => DateTime.now().toUtc());

  static const String _defaultPinnedPubkeyB64 = String.fromEnvironment(
    'YUNONG_KB_SIGNING_PUBKEY',
    defaultValue: '',
  );

  static String? _resolvePinnedPubkey(String? explicit) {
    final String trimmed = (explicit ?? _defaultPinnedPubkeyB64).trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  final KbPackEngine engine;
  final KbSyncClient? syncClient;
  final http.Client? httpClient;
  final String? serverBaseUrl;
  final Future<String?> Function()? accessTokenProvider;
  final String? _pinnedPubkeyB64;
  final DateTime Function() _clock;

  List<KbPackItemView> _packs = const <KbPackItemView>[];
  EntitlementStatus? _entitlement;
  List<KbSearchHit> _searchHits = const <KbSearchHit>[];
  String _lastQuery = '';
  bool _hasSearched = false;
  bool _loading = false;
  bool _redeeming = false;
  bool _searching = false;
  String? _busyPackId;
  String? _statusMessage;
  String? _errorMessage;
  bool _searchBlockedByNoUnlocked = false;
  bool _searchBlockedByExpired = false;
  bool _disposed = false;

  List<KbPackItemView> get packs => _packs;
  EntitlementStatus? get entitlement => _entitlement;
  List<KbSearchHit> get searchHits => _searchHits;
  String get lastQuery => _lastQuery;
  bool get hasSearched => _hasSearched;
  bool get loading => _loading;
  bool get redeeming => _redeeming;
  bool get searching => _searching;
  String? get busyPackId => _busyPackId;
  String? get statusMessage => _statusMessage;
  String? get errorMessage => _errorMessage;
  bool get searchBlockedByNoUnlocked => _searchBlockedByNoUnlocked;
  bool get searchBlockedByExpired => _searchBlockedByExpired;
  DateTime get now => _clock();

  bool get hasUnlockedPacks =>
      _packs.any((KbPackItemView p) => p.state == KbPackState.unlocked);

  bool get hasExpiredPacks =>
      _packs.any((KbPackItemView p) => p.state == KbPackState.expired);

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// Refreshes local installed pack states/leases and optional remote catalog.
  Future<void> refresh({bool clearMessages = false}) async {
    _loading = true;
    if (clearMessages) {
      _statusMessage = null;
      _errorMessage = null;
    }
    _notify();

    try {
      final Map<String, KbPackMeta> remoteById = <String, KbPackMeta>{};
      final KbSyncClient? client = syncClient;
      if (client != null) {
        try {
          final UserProfile profile = await client.fetchMe();
          _entitlement = profile.entitlement;
          for (final KbPackMeta meta in profile.kbPacks) {
            remoteById[meta.packId] = meta;
          }
        } on Object {
          // Offline or unauthenticated: still render local installed packs.
        }
        if (remoteById.isEmpty) {
          try {
            final List<KbPackMeta> catalog = await client.listPacks();
            for (final KbPackMeta meta in catalog) {
              remoteById[meta.packId] = meta;
            }
          } on Object {
            // Best-effort remote catalog fetch.
          }
        }
      }

      final List<InstalledKbPackRecord> installed = engine.listInstalledPacks();
      final Map<String, InstalledKbPackRecord> installedById =
          <String, InstalledKbPackRecord>{
        for (final InstalledKbPackRecord rec in installed) rec.packId: rec,
      };

      final List<String> allIds = <String>{
        ...installedById.keys,
        ...remoteById.keys,
      }.toList()
        ..sort();

      final List<KbPackItemView> nextPacks = <KbPackItemView>[];
      for (final String packId in allIds) {
        final InstalledKbPackRecord? local = installedById[packId];
        final KbPackMeta? remote = remoteById[packId];
        final KbPackState state = await engine.stateOf(packId);
        final KbLease? lease = await engine.loadStoredLease(packId);
        final String resolvedTitle =
            (remote != null && remote.name.trim().isNotEmpty)
                ? remote.name.trim()
                : (local?.title.trim() ?? '');
        nextPacks.add(
          KbPackItemView(
            packId: packId,
            title: resolvedTitle,
            description: remote?.description ?? '',
            version: local?.version ?? 0,
            remoteVersion: remote?.currentVersion,
            state: state,
            leaseExpiresAt: lease?.leaseExpiresAt,
            lastSyncedAt: local?.lastSyncedAt ?? '',
          ),
        );
      }
      _packs = List<KbPackItemView>.unmodifiable(nextPacks);
    } on KbException catch (err) {
      _errorMessage = KbPackS.errorForCode(err.code, err.message);
    } on Object catch (err) {
      _errorMessage = err.toString();
    } finally {
      _loading = false;
      _notify();
    }
  }

  /// Redeems an activation/entitlement code via [KbSyncClient] or direct HTTP
  /// `POST /api/v1/entitlements/redeem`, then refreshes pack & entitlement state.
  Future<EntitlementStatus?> redeem(String rawCode) async {
    final String code = rawCode.trim();
    if (code.isEmpty) {
      _errorMessage = KbPackS.emptyCodeError;
      _statusMessage = null;
      _notify();
      return null;
    }

    _redeeming = true;
    _errorMessage = null;
    _statusMessage = null;
    _notify();

    try {
      final EntitlementStatus result;
      final KbSyncClient? client = syncClient;
      if (client != null) {
        result = await client.redeemCode(code);
      } else {
        result = await _redeemViaHttp(code);
      }

      _entitlement = result;
      final String? expiryLabel = result.expiresAt != null
          ? _formatDate(result.expiresAt!.toLocal())
          : null;
      _statusMessage = KbPackS.redeemSuccess(result.planCode, expiryLabel);
      _errorMessage = null;
      _redeeming = false;
      _notify();

      await refresh(clearMessages: false);
      return result;
    } on KbException catch (err) {
      _errorMessage = KbPackS.errorForCode(err.code, err.message);
      _statusMessage = null;
      return null;
    } on Object catch (err) {
      _errorMessage = err.toString();
      _statusMessage = null;
      return null;
    } finally {
      if (_redeeming) {
        _redeeming = false;
        _notify();
      }
    }
  }

  /// Syncs [packId] through [syncClient] (or unlocks locally if no client is set).
  Future<void> syncPack(String packId) async {
    _busyPackId = packId;
    _errorMessage = null;
    _statusMessage = null;
    _notify();

    try {
      final KbSyncClient? client = syncClient;
      if (client == null) {
        await engine.unlock(packId);
        _statusMessage = KbPackS.packUnlockedNotice(packId);
      } else {
        final KbPackItemView? existing = _findPack(packId);
        final KbSyncResult res = await client.syncPack(
          engine,
          packId,
          pinnedPubkeyB64: _pinnedPubkeyB64,
          packTitle: existing?.title ?? '',
        );
        _statusMessage = KbPackS.syncSuccess(
          res.packId,
          res.latestVersion,
          res.activeEntryCount,
        );
      }
      _searchBlockedByExpired = false;
      _searchBlockedByNoUnlocked = false;
    } on KbException catch (err) {
      _errorMessage = KbPackS.errorForCode(err.code, err.message);
    } on Object catch (err) {
      _errorMessage = err.toString();
    } finally {
      _busyPackId = null;
      _notify();
    }
    await refresh(clearMessages: false);
  }

  /// Unlocks an already installed pack using its stored secure lease.
  Future<void> unlockPack(String packId) async {
    _busyPackId = packId;
    _errorMessage = null;
    _statusMessage = null;
    _notify();

    try {
      await engine.unlock(packId);
      _statusMessage = KbPackS.packUnlockedNotice(packId);
      _searchBlockedByExpired = false;
      _searchBlockedByNoUnlocked = false;
    } on KbException catch (err) {
      _errorMessage = KbPackS.errorForCode(err.code, err.message);
    } on Object catch (err) {
      _errorMessage = err.toString();
    } finally {
      _busyPackId = null;
      _notify();
    }
    await refresh(clearMessages: false);
  }

  /// Locks [packId], wiping its in-memory SQLite index and cached DEK.
  Future<void> lockPack(String packId, {bool revokeLease = false}) async {
    _busyPackId = packId;
    _errorMessage = null;
    _statusMessage = null;
    _notify();

    try {
      await engine.lock(packId, revokeLease: revokeLease);
      _searchHits = _searchHits
          .where((KbSearchHit h) => h.packId != packId)
          .toList(growable: false);
      _statusMessage = KbPackS.packLockedNotice(packId);
    } on KbException catch (err) {
      _errorMessage = KbPackS.errorForCode(err.code, err.message);
    } on Object catch (err) {
      _errorMessage = err.toString();
    } finally {
      _busyPackId = null;
      _notify();
    }
    await refresh(clearMessages: false);
  }

  /// Searches across all currently unlocked encrypted KB packs using
  /// [KbPackEngine.search], explicitly reporting when no pack is unlocked or
  /// when leases have expired.
  Future<List<KbSearchHit>> search(String rawQuery, {int limit = 10}) async {
    final String query = rawQuery.trim();
    _lastQuery = query;
    _hasSearched = true;
    _searchBlockedByNoUnlocked = false;
    _searchBlockedByExpired = false;
    _errorMessage = null;

    if (query.isEmpty) {
      _searchHits = const <KbSearchHit>[];
      _errorMessage = KbPackS.searchEmptyQuery;
      _notify();
      return const <KbSearchHit>[];
    }

    _searching = true;
    _notify();

    try {
      // Ensure local state reflects installed packs even if refresh wasn't run yet.
      if (_packs.isEmpty && engine.listInstalledPacks().isNotEmpty) {
        await refresh(clearMessages: false);
      }

      final List<KbPackItemView> unlocked = _packs
          .where((KbPackItemView p) => p.state == KbPackState.unlocked)
          .toList(growable: false);

      if (unlocked.isEmpty) {
        _searchHits = const <KbSearchHit>[];
        if (hasExpiredPacks) {
          _searchBlockedByExpired = true;
        } else {
          _searchBlockedByNoUnlocked = true;
        }
        return const <KbSearchHit>[];
      }

      final List<KbSearchHit> merged = <KbSearchHit>[];
      int expiredDuringSearch = 0;

      for (final KbPackItemView pack in unlocked) {
        try {
          final List<KbSearchHit> hits =
              await engine.search(pack.packId, query, limit: limit);
          merged.addAll(hits);
        } on KbException catch (err) {
          if (err.code == 'LEASE_EXPIRED') {
            expiredDuringSearch += 1;
            continue;
          }
          if (err.code == 'PACK_LOCKED') {
            continue;
          }
          rethrow;
        }
      }

      if (expiredDuringSearch > 0) {
        // Re-sync pack state chips because expired packs auto-locked during search.
        await refresh(clearMessages: false);
      }

      if (merged.isEmpty && expiredDuringSearch == unlocked.length) {
        _searchHits = const <KbSearchHit>[];
        _searchBlockedByExpired = true;
        return const <KbSearchHit>[];
      }

      merged.sort((KbSearchHit a, KbSearchHit b) {
        final int byScore = b.score.compareTo(a.score);
        if (byScore != 0) {
          return byScore;
        }
        return a.entryId.compareTo(b.entryId);
      });

      _searchHits = List<KbSearchHit>.unmodifiable(merged.take(limit));
      return _searchHits;
    } on KbException catch (err) {
      _searchHits = const <KbSearchHit>[];
      if (err.code == 'LEASE_EXPIRED') {
        _searchBlockedByExpired = true;
      } else {
        _errorMessage = KbPackS.errorForCode(err.code, err.message);
      }
      return const <KbSearchHit>[];
    } on Object catch (err) {
      _searchHits = const <KbSearchHit>[];
      _errorMessage = err.toString();
      return const <KbSearchHit>[];
    } finally {
      _searching = false;
      _notify();
    }
  }

  // ---------------------------------------------------------------------------
  // Direct HTTP fallback for POST /api/v1/entitlements/redeem
  // ---------------------------------------------------------------------------

  Future<EntitlementStatus> _redeemViaHttp(String code) async {
    final String? rawBase = serverBaseUrl?.trim();
    if (rawBase == null || rawBase.isEmpty) {
      throw const KbException('BAD_INPUT', KbPackS.serverNotConfigured);
    }
    final String normalizedBase = _normalizeBaseUrl(rawBase);
    final Uri uri = Uri.parse('$normalizedBase/api/v1/entitlements/redeem');

    final Map<String, String> headers = <String, String>{
      'Accept': 'application/json',
      'Content-Type': 'application/json',
    };
    if (accessTokenProvider != null) {
      final String? token = (await accessTokenProvider!())?.trim();
      if (token != null && token.isNotEmpty) {
        headers['Authorization'] = 'Bearer $token';
      }
    }

    final bool ownsClient = httpClient == null;
    final http.Client client = httpClient ?? http.Client();
    try {
      final http.Response resp = await client
          .post(
            uri,
            headers: headers,
            body: jsonEncode(<String, dynamic>{'code': code}),
          )
          .timeout(const Duration(seconds: 20));
      return _parseRedeemResponse(resp);
    } on KbException {
      rethrow;
    } on TimeoutException {
      throw const KbException('NETWORK_ERROR', 'Request timed out');
    } on Object catch (err) {
      throw KbException('NETWORK_ERROR', '$err');
    } finally {
      if (ownsClient) {
        client.close();
      }
    }
  }

  static String _normalizeBaseUrl(String raw) {
    final String trimmed = raw.trim().replaceAll(RegExp(r'/+$'), '');
    if (trimmed.endsWith('/api/v1')) {
      return trimmed.substring(0, trimmed.length - '/api/v1'.length);
    }
    return trimmed;
  }

  static EntitlementStatus _parseRedeemResponse(http.Response resp) {
    final String body = utf8.decode(resp.bodyBytes, allowMalformed: true);
    Map<String, dynamic>? decoded;
    if (body.trim().isNotEmpty) {
      try {
        final Object? parsed = jsonDecode(body);
        if (parsed is Map<String, dynamic>) {
          decoded = parsed;
        }
      } on FormatException {
        decoded = null;
      }
    }

    if (resp.statusCode < 200 ||
        resp.statusCode >= 300 ||
        decoded?['ok'] == false) {
      final Object? errObj = decoded?['error'];
      String? code;
      String? message;
      if (errObj is Map<String, dynamic>) {
        code = errObj['code'] as String?;
        message = errObj['message'] as String?;
      }
      code ??= decoded?['code'] as String?;
      message ??= decoded?['message'] as String?;
      if (code == null || code.isEmpty) {
        if (resp.statusCode == 401) {
          code = 'UNAUTHORIZED';
        } else if (resp.statusCode == 403) {
          code = 'ENTITLEMENT_EXPIRED';
        } else if (resp.statusCode >= 500) {
          code = 'SERVER_ERROR';
        } else {
          code = 'BAD_INPUT';
        }
      }
      throw KbException(code, message ?? 'HTTP ${resp.statusCode}');
    }

    final Object? data = decoded?['data'];
    if (data is Map<String, dynamic>) {
      return EntitlementStatus.fromJson(data);
    }
    if (decoded != null &&
        (decoded.containsKey('plan_code') || decoded.containsKey('active'))) {
      return EntitlementStatus.fromJson(decoded);
    }
    throw const KbException('SERVER_ERROR', 'Malformed redeem response');
  }

  KbPackItemView? _findPack(String packId) {
    for (final KbPackItemView pack in _packs) {
      if (pack.packId == packId) {
        return pack;
      }
    }
    return null;
  }

  static String _formatDate(DateTime dt) {
    final String m = dt.month.toString().padLeft(2, '0');
    final String d = dt.day.toString().padLeft(2, '0');
    return '${dt.year}-$m-$d';
  }
}

/// UI panel for redeeming commercial KB entitlements, inspecting/syncing/locking
/// encrypted packs, and searching unlocked local packs.
class KbPackPanel extends StatefulWidget {
  const KbPackPanel({
    super.key,
    required this.controller,
    this.autoRefresh = true,
    this.signedIn,
    this.onRequestSignIn,
  });

  final KbPackController controller;
  final bool autoRefresh;
  final bool? signedIn;
  final VoidCallback? onRequestSignIn;

  @override
  State<KbPackPanel> createState() => _KbPackPanelState();
}

class _KbPackPanelState extends State<KbPackPanel> {
  final TextEditingController _codeController = TextEditingController();
  final TextEditingController _searchController = TextEditingController();

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    if (widget.autoRefresh) {
      unawaited(widget.controller.refresh());
    }
  }

  @override
  void didUpdateWidget(covariant KbPackPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      if (widget.autoRefresh) {
        unawaited(widget.controller.refresh());
      }
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    _codeController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _onControllerChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _handleRedeem() async {
    final EntitlementStatus? status =
        await widget.controller.redeem(_codeController.text);
    if (status != null && mounted) {
      _codeController.clear();
    }
  }

  Future<void> _handleSearch() async {
    await widget.controller.search(_searchController.text);
  }

  @override
  Widget build(BuildContext context) {
    final YunongTokens tokens = context.tokens;
    final ThemeData theme = Theme.of(context);
    final KbPackController ctrl = widget.controller;

    return SingleChildScrollView(
      child: CenteredContentColumn(
        maxWidth: 880,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            if (widget.signedIn == false && widget.onRequestSignIn != null) ...<Widget>[
              _buildSignInPrompt(tokens),
              const SizedBox(height: 16),
            ],
            _buildRedeemSection(tokens, theme, ctrl),
            const SizedBox(height: 16),
            _buildPacksSection(tokens, theme, ctrl),
            const SizedBox(height: 16),
            _buildSearchSection(tokens, theme, ctrl),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }

  Widget _buildSignInPrompt(YunongTokens tokens) {
    return Container(
      key: const Key('kb_sign_in_banner'),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        color: tokens.surface,
        borderRadius: BorderRadius.circular(tokens.radiusM),
        border: Border.all(color: tokens.hairline),
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.account_circle_outlined, size: 22, color: tokens.accent),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  KbPackS.signInToSyncTitle,
                  style: TextStyle(
                    color: tokens.ink,
                    fontSize: tokens.bodySize,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  KbPackS.signInToSyncSubtitle,
                  style: TextStyle(
                    color: tokens.inkSoft,
                    fontSize: tokens.metaSize,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 12),
          FilledButton.tonal(
            key: const Key('kb_sign_in_cta'),
            onPressed: widget.onRequestSignIn,
            child: const Text(KbPackS.signInToSyncButton),
          ),
        ],
      ),
    );
  }

  Widget _buildRedeemSection(
    YunongTokens tokens,
    ThemeData theme,
    KbPackController ctrl,
  ) {
    final EntitlementStatus? ent = ctrl.entitlement;
    return SurfaceSection(
      title: KbPackS.sectionRedeemTitle,
      subtitle: KbPackS.sectionRedeemSubtitle,
      trailing: ent != null
          ? StatusPill(
              label: ent.active
                  ? (ent.planCode.isNotEmpty
                      ? '${KbPackS.entitlementActive} · ${ent.planCode}'
                      : KbPackS.entitlementActive)
                  : KbPackS.entitlementInactive,
              tone: ent.active ? StatusTone.accent : StatusTone.warning,
            )
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const Key('kb_redeem_input'),
                  controller: _codeController,
                  enabled: !ctrl.redeeming,
                  style: TextStyle(color: tokens.ink, fontSize: tokens.bodySize),
                  decoration: InputDecoration(
                    hintText: KbPackS.redeemHint,
                    hintStyle: TextStyle(color: tokens.inkFaint),
                    isDense: true,
                    filled: true,
                    fillColor: tokens.canvas,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 11,
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(tokens.radiusS),
                      borderSide: BorderSide(color: tokens.controlBorder),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(tokens.radiusS),
                      borderSide: BorderSide(color: tokens.focusRing),
                    ),
                  ),
                  onSubmitted: (_) => _handleRedeem(),
                ),
              ),
              const SizedBox(width: 10),
              FilledButton(
                key: const Key('kb_redeem_button'),
                style: FilledButton.styleFrom(
                  backgroundColor: tokens.ctaBg,
                  foregroundColor: tokens.ctaFg,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 12,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(tokens.radiusS),
                  ),
                ),
                onPressed: ctrl.redeeming ? null : _handleRedeem,
                child: Text(
                  ctrl.redeeming ? KbPackS.redeeming : KbPackS.redeemButton,
                ),
              ),
            ],
          ),
          if (ctrl.statusMessage != null) ...<Widget>[
            const SizedBox(height: 12),
            _BannerNote(
              tokens: tokens,
              text: ctrl.statusMessage!,
              background: tokens.accentWash,
              foreground: tokens.ink,
              border: tokens.hairline,
            ),
          ],
          if (ctrl.errorMessage != null) ...<Widget>[
            const SizedBox(height: 12),
            _BannerNote(
              tokens: tokens,
              text: ctrl.errorMessage!,
              background: theme.colorScheme.error.withValues(alpha: 0.08),
              foreground: theme.colorScheme.error,
              border: theme.colorScheme.error.withValues(alpha: 0.35),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPacksSection(
    YunongTokens tokens,
    ThemeData theme,
    KbPackController ctrl,
  ) {
    return SurfaceSection(
      title: KbPackS.sectionPacksTitle,
      subtitle: KbPackS.sectionPacksSubtitle,
      trailing: IconButton(
        key: const Key('kb_refresh_button'),
        tooltip: KbPackS.refreshTooltip,
        visualDensity: VisualDensity.compact,
        onPressed:
            ctrl.loading ? null : () => ctrl.refresh(clearMessages: true),
        icon: Icon(
          Icons.refresh,
          size: 19,
          color: tokens.inkSoft,
        ),
      ),
      child: ctrl.loading && ctrl.packs.isEmpty
          ? const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
            )
          : ctrl.packs.isEmpty
              ? const EmptyStateView(
                  icon: Icons.inventory_2_outlined,
                  title: KbPackS.noPacksTitle,
                  subtitle: KbPackS.noPacksInstalled,
                )
              : Column(
                  children: <Widget>[
                    for (int i = 0; i < ctrl.packs.length; i++) ...<Widget>[
                      if (i > 0) Divider(height: 24, color: tokens.hairline),
                      RepaintBoundary(
                        child: _buildPackRow(tokens, theme, ctrl, ctrl.packs[i]),
                      ),
                    ],
                  ],
                ),
    );
  }

  Widget _buildPackRow(
    YunongTokens tokens,
    ThemeData theme,
    KbPackController ctrl,
    KbPackItemView pack,
  ) {
    final bool busy = ctrl.busyPackId == pack.packId;
    final Duration? remaining = pack.remainingLeaseAt(ctrl.now);
    final String leaseLabel = _formatLeaseLabel(pack.state, remaining);
    final bool isExpired = pack.state == KbPackState.expired;
    final bool isUnlocked = pack.state == KbPackState.unlocked;
    final bool isLocked = pack.state == KbPackState.locked;

    return Row(
      key: Key('kb_pack_card_${pack.packId}'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Text(
                    pack.displayTitle,
                    style: TextStyle(
                      fontSize: tokens.bodySize,
                      fontWeight: tokens.strongWeight,
                      color: tokens.ink,
                    ),
                  ),
                  Text(
                    KbPackS.versionBadge(pack.version),
                    style: TextStyle(
                      fontSize: tokens.metaSize,
                      color: tokens.inkSoft,
                    ),
                  ),
                  StatusPill(
                    label: _stateLabel(pack.state),
                    tone: _stateTone(pack.state),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 10,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Text(
                    pack.packId,
                    style: TextStyle(
                      fontSize: tokens.metaSize,
                      color: tokens.inkFaint,
                    ),
                  ),
                  Text(
                    leaseLabel,
                    style: TextStyle(
                      fontSize: tokens.metaSize + 0.5,
                      color: isExpired ? tokens.warnFg : tokens.inkSoft,
                      fontWeight:
                          isExpired ? FontWeight.w600 : FontWeight.normal,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(width: 12),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: <Widget>[
            OutlinedButton(
              key: Key('kb_sync_${pack.packId}'),
              style: OutlinedButton.styleFrom(
                foregroundColor: tokens.ink,
                side: BorderSide(color: tokens.controlBorder),
                visualDensity: VisualDensity.compact,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(tokens.radiusS),
                ),
              ),
              onPressed: busy ? null : () => ctrl.syncPack(pack.packId),
              child: const Text(KbPackS.actionSync),
            ),
            if (isLocked)
              OutlinedButton(
                key: Key('kb_unlock_${pack.packId}'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: tokens.accent,
                  side: BorderSide(color: tokens.accent.withValues(alpha: 0.5)),
                  visualDensity: VisualDensity.compact,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(tokens.radiusS),
                  ),
                ),
                onPressed: busy ? null : () => ctrl.unlockPack(pack.packId),
                child: const Text(KbPackS.actionUnlock),
              ),
            OutlinedButton(
              key: Key('kb_lock_${pack.packId}'),
              style: OutlinedButton.styleFrom(
                foregroundColor: tokens.inkSoft,
                side: BorderSide(color: tokens.hairline),
                visualDensity: VisualDensity.compact,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(tokens.radiusS),
                ),
              ),
              onPressed: (!isUnlocked || busy)
                  ? null
                  : () => ctrl.lockPack(pack.packId),
              child: const Text(KbPackS.actionLock),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildSearchSection(
    YunongTokens tokens,
    ThemeData theme,
    KbPackController ctrl,
  ) {
    return SurfaceSection(
      title: KbPackS.sectionSearchTitle,
      subtitle: KbPackS.sectionSearchSubtitle,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  key: const Key('kb_search_input'),
                  controller: _searchController,
                  enabled: !ctrl.searching,
                  style: TextStyle(color: tokens.ink, fontSize: tokens.bodySize),
                  decoration: InputDecoration(
                    hintText: KbPackS.searchHint,
                    hintStyle: TextStyle(color: tokens.inkFaint),
                    isDense: true,
                    filled: true,
                    fillColor: tokens.canvas,
                    prefixIcon:
                        Icon(Icons.search, size: 18, color: tokens.inkSoft),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 11,
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(tokens.radiusS),
                      borderSide: BorderSide(color: tokens.controlBorder),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(tokens.radiusS),
                      borderSide: BorderSide(color: tokens.focusRing),
                    ),
                  ),
                  onSubmitted: (_) => _handleSearch(),
                ),
              ),
              const SizedBox(width: 10),
              FilledButton(
                key: const Key('kb_search_button'),
                style: FilledButton.styleFrom(
                  backgroundColor: tokens.ctaBg,
                  foregroundColor: tokens.ctaFg,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 12,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(tokens.radiusS),
                  ),
                ),
                onPressed: ctrl.searching ? null : _handleSearch,
                child: const Text(KbPackS.searchButton),
              ),
            ],
          ),
          const SizedBox(height: 14),
          if (ctrl.searchBlockedByExpired)
            _BannerNote(
              tokens: tokens,
              text: KbPackS.leaseExpiredSearchNotice,
              background: tokens.warnBg,
              foreground: tokens.warnFg,
              border: tokens.warnLine,
            )
          else if (ctrl.searchBlockedByNoUnlocked ||
              (!ctrl.hasUnlockedPacks && !ctrl.hasSearched))
            _BannerNote(
              tokens: tokens,
              text: ctrl.hasExpiredPacks
                  ? KbPackS.leaseExpiredSearchNotice
                  : KbPackS.noUnlockedPacksNotice,
              background: tokens.warnBg,
              foreground: tokens.warnFg,
              border: tokens.warnLine,
            )
          else if (ctrl.searching)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
            )
          else if (ctrl.hasSearched && ctrl.searchHits.isEmpty)
            const EmptyStateView(
              icon: Icons.search_off_rounded,
              title: KbPackS.noSearchHitsTitle,
              subtitle: KbPackS.noSearchHits,
            )
          else if (ctrl.searchHits.isNotEmpty)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  KbPackS.searchHitCount(ctrl.searchHits.length),
                  style: TextStyle(
                    fontSize: tokens.metaSize,
                    color: tokens.inkSoft,
                  ),
                ),
                const SizedBox(height: 10),
                for (int i = 0; i < ctrl.searchHits.length; i++) ...<Widget>[
                  if (i > 0) Divider(height: 22, color: tokens.hairline),
                  RepaintBoundary(
                    child: _buildHitRow(tokens, ctrl.searchHits[i]),
                  ),
                ],
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildHitRow(YunongTokens tokens, KbSearchHit hit) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              Text(
                hit.title.isNotEmpty ? hit.title : hit.entryId,
                style: TextStyle(
                  fontSize: tokens.bodySize,
                  fontWeight: tokens.strongWeight,
                  color: tokens.ink,
                ),
              ),
              StatusPill(
                label: KbPackS.packAttribution(hit.packId),
                tone: StatusTone.neutral,
                showDot: false,
              ),
              if (hit.category.isNotEmpty)
                Text(
                  hit.category,
                  style: TextStyle(
                    fontSize: tokens.metaSize,
                    color: tokens.inkFaint,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            hit.snippet,
            style: TextStyle(
              fontSize: tokens.bodySize - 0.5,
              color: tokens.bodyText,
              height: 1.55,
            ),
          ),
          if (hit.sourceRef.isNotEmpty) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              hit.sourceRef,
              style: TextStyle(
                fontSize: tokens.metaSize,
                color: tokens.inkFaint,
              ),
            ),
          ],
        ],
      ),
    );
  }

  static StatusTone _stateTone(KbPackState state) {
    switch (state) {
      case KbPackState.unlocked:
        return StatusTone.accent;
      case KbPackState.expired:
        return StatusTone.warning;
      case KbPackState.signatureInvalid:
        return StatusTone.danger;
      case KbPackState.locked:
      case KbPackState.uninstalled:
        return StatusTone.neutral;
    }
  }

  static String _stateLabel(KbPackState state) {
    switch (state) {
      case KbPackState.unlocked:
        return KbPackS.statusUnlocked;
      case KbPackState.locked:
        return KbPackS.statusLocked;
      case KbPackState.expired:
        return KbPackS.statusExpired;
      case KbPackState.uninstalled:
        return KbPackS.statusUninstalled;
      case KbPackState.signatureInvalid:
        return KbPackS.statusSignatureInvalid;
    }
  }

  static String _formatLeaseLabel(KbPackState state, Duration? remaining) {
    if (state == KbPackState.expired) {
      return KbPackS.leaseExpired;
    }
    if (remaining == null) {
      return KbPackS.leaseNone;
    }
    if (remaining <= Duration.zero) {
      return KbPackS.leaseExpired;
    }
    final int totalMinutes = remaining.inMinutes;
    if (totalMinutes >= 24 * 60) {
      final int days = totalMinutes ~/ (24 * 60);
      final int hours = (totalMinutes % (24 * 60)) ~/ 60;
      return KbPackS.leaseRemainingDays(days, hours);
    }
    if (totalMinutes >= 60) {
      final int hours = totalMinutes ~/ 60;
      final int mins = totalMinutes % 60;
      return KbPackS.leaseRemainingHours(hours, mins);
    }
    return KbPackS.leaseRemainingMinutes(totalMinutes < 1 ? 1 : totalMinutes);
  }
}

class _BannerNote extends StatelessWidget {
  const _BannerNote({
    required this.tokens,
    required this.text,
    required this.background,
    required this.foreground,
    required this.border,
  });

  final YunongTokens tokens;
  final String text;
  final Color background;
  final Color foreground;
  final Color border;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(tokens.radiusS),
        border: Border.all(color: border, width: tokens.borderWidth),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: tokens.bodySize - 1,
          color: foreground,
          height: 1.45,
        ),
      ),
    );
  }
}
