import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../models/coding_plan_usage.dart';
import '../../models/provider_config.dart';
import '../codex_oauth.dart';
import 'deepseek_provider.dart';
import 'coding_plan_provider.dart';

/// Codex reports account-wide and additional per-model buckets in both snake
/// and camel case. Durations are explicit and may differ between plans.
CodingPlanUsage parseCodexCodingPlanUsage(
  Map<String, dynamic> root, {
  DateTime? now,
}) {
  final fetchedAt = (now ?? DateTime.now()).toUtc();
  final windows = <CodingPlanWindow>[];
  final keys = <String>{};
  void collect(Object? data, String bucket, {required bool appliesToModel}) {
    if (data is List) {
      for (final (index, item) in data.indexed) {
        if (item is! Map) continue;
        final id = (item['limit_id'] ?? item['limitId'] ?? item['limit_name'])
            ?.toString();
        collect(
          item,
          id ?? '$bucket[$index]',
          appliesToModel: appliesToModel && (id == null || id == bucket),
        );
      }
      return;
    }
    if (data is! Map) return;
    final nested =
        data['rate_limit'] ?? data['rateLimits'] ?? data['rate_limits'];
    if (nested is Map) {
      collect(nested, bucket, appliesToModel: appliesToModel);
      return;
    }
    void add(String slot, Map raw) {
      final key = '$bucket.$slot';
      if (!keys.add(key)) return;
      final minutes = quotaNumber(
        raw['window_minutes'] ??
            raw['windowMinutes'] ??
            raw['windowDurationMins'],
      );
      final seconds = quotaNumber(
        raw['limit_window_seconds'] ?? raw['limitWindowSeconds'],
      );
      final period = minutes != null && minutes > 0
          ? QuotaPeriod(minutes, 'minute')
          : seconds != null && seconds > 0
          ? QuotaPeriod(seconds, 'second')
          : null;
      final usedPct = quotaNumber(raw['used_percent'] ?? raw['usedPercent']);
      final epoch = quotaNumber(
        raw['resets_at'] ??
            raw['resetsAt'] ??
            raw['reset_at'] ??
            raw['resetAt'],
      );
      final after = quotaNumber(
        raw['reset_after_seconds'] ?? raw['resetAfterSeconds'],
      );
      final at = epoch != null && epoch <= 8640000000000
          ? DateTime.fromMillisecondsSinceEpoch(
              (epoch * 1000).round(),
              isUtc: true,
            )
          : after != null
          ? fetchedAt.add(Duration(seconds: after.round()))
          : null;
      windows.add(
        CodingPlanWindow(
          key: key,
          label: period == null ? slot : null,
          resource: bucket,
          period: period,
          remainingPct: usedPct == null ? null : (100 - usedPct).clamp(0, 100),
          resetsAt: at,
          appliesToModel: appliesToModel,
        ),
      );
    }

    if (data.containsKey('used_percent') || data.containsKey('usedPercent')) {
      add('window', data);
    }
    for (final entry in data.entries) {
      final raw = entry.value;
      if (raw is! Map) continue;
      final slot = entry.key.toString().replaceFirst(RegExp(r'_window$'), '');
      if (slot == 'primary' ||
          slot == 'secondary' ||
          raw.containsKey('used_percent') ||
          raw.containsKey('usedPercent') ||
          raw.containsKey('windowDurationMins') ||
          raw.containsKey('limit_window_seconds')) {
        add(slot, raw);
      } else if (raw.containsKey('primary') ||
          raw.containsKey('primary_window') ||
          raw.containsKey('secondary') ||
          raw.containsKey('secondary_window')) {
        collect(raw, slot, appliesToModel: appliesToModel && slot == bucket);
      }
    }
  }

  final primary =
      root['rate_limit'] ?? root['rate_limits'] ?? root['rateLimits'];
  final defaultId = primary is Map
      ? (primary['limit_id'] ?? primary['limitId'] ?? 'codex').toString()
      : 'codex';
  collect(primary, defaultId, appliesToModel: true);
  final byId = root['rateLimitsByLimitId'];
  if (byId is Map) {
    for (final entry in byId.entries) {
      if (entry.value is Map)
        collect(
          entry.value as Map,
          entry.key.toString(),
          appliesToModel: entry.key == defaultId,
        );
    }
  }
  collect(root['additional_rate_limits'], 'additional', appliesToModel: false);
  if (windows.isEmpty) {
    throw const CodingPlanUsageError(
      CodingPlanUsageErrorKind.parse,
      'Codex usage response has no rate-limit windows',
    );
  }
  return CodingPlanUsage.fromWindows(
    providerName: 'codex',
    modelName: 'codex',
    windows: windows,
    fetchedAt: fetchedAt,
  );
}

/// ChatGPT Codex provider.
///
/// This mirrors OpenCode's Codex auth plugin at the HTTP boundary: requests
/// use the OpenAI Responses input-item format but are sent to ChatGPT's Codex
/// backend with an OAuth access token in the normal Bearer slot. The backend
/// does not accept the sampling knobs or caller-selected output cap that the
/// public API accepts, so they are deliberately omitted.
///
/// Configure the current ChatGPT OAuth access token with
/// `/provider codex <token>`. Crux persists it as a provider credential; its
/// normal API-key environment override is `CRUX_API_KEY_CODEX`.
class CodexProvider extends DeepSeekProvider with CodingPlanProvider {
  String? _accountId;

  @override
  String get name => 'codex';

  @override
  WireFamily get wire => WireFamily.responsesApi;

  @override
  AuthStyle get authStyle => AuthStyle.bearer;

  /// Codex reuses DeepSeek's Responses API request implementation, but the
  /// inherited provider also carries DeepSeek's `/user/balance` machinery.
  /// ChatGPT Codex exposes subscription quota windows instead, which this
  /// class surfaces through [CodingPlanProvider]. Keep the credit capability
  /// disabled so the UI never renders a DeepSeek balance cell or polls that
  /// endpoint with a Codex OAuth credential.
  @override
  bool get isCreditBalance => false;

  @override
  String canonicalModelId(String modelId) => switch (modelId) {
    'gpt-5.5-codex' || 'gpt-5.6-codex' => 'gpt-5.6-sol',
    _ => modelId,
  };

  /// Crux's five-level UI maps cleanly to the Responses API's effort names.
  /// `max` maps to the strongest Codex level while preserving compatibility
  /// with models that treat it as an alias for `high`.
  @override
  String mapEffort(String? effort) {
    switch (effort) {
      case 'low':
        return 'low';
      case 'normal':
        return 'medium';
      case 'max':
        return 'xhigh';
      case 'high':
      default:
        return 'high';
    }
  }

  @override
  Map<String, String> requestHeaders({String? userId}) {
    final headers = <String, String>{
      'originator': 'crux',
      'User-Agent': 'crux',
      // Keep a stable identifier across one Crux chat. The standard chat
      // executor supplies its install-scoped session id as `userId`.
      'session-id': userId ?? 'crux-auxiliary',
    };
    final accountId = _accountId;
    if (accountId != null && accountId.isNotEmpty) {
      headers['ChatGPT-Account-Id'] = accountId;
    }
    return headers;
  }

  @override
  Future<String> resolveApiKey(String apiKey) async {
    final credential = CodexCredential.decode(apiKey);
    _accountId =
        credential?.accountId ??
        (credential == null
            ? CodexCredential.extractAccountId(apiKey)
            : CodexCredential.extractAccountId(credential.accessToken));
    if (credential == null ||
        credential.expiresAt.isAfter(
          DateTime.now().add(const Duration(minutes: 2)),
        )) {
      return credential?.accessToken ?? apiKey;
    }
    final refreshed = await CodexOAuth.refresh(
      credential.refreshToken,
      accountId: _accountId,
    );
    final refreshedCredential = CodexCredential.decode(refreshed)!;
    _accountId =
        refreshedCredential.accountId ??
        CodexCredential.extractAccountId(refreshedCredential.accessToken) ??
        _accountId;
    // The provider service persists the encoded credential. A refreshed token
    // remains valid for this request; the next device login replaces storage.
    return refreshedCredential.accessToken;
  }

  String? _credential;

  @override
  void startCodingPlanPolling({
    required String apiKey,
    Duration? interval,
    String? baseUrl,
  }) {
    _credential = apiKey;
    super.startCodingPlanPolling(
      apiKey: apiKey,
      interval: interval,
      baseUrl: baseUrl,
    );
  }

  @override
  void stopCodingPlanPolling() {
    super.stopCodingPlanPolling();
    _credential = null;
  }

  /// ChatGPT exposes Codex subscription limits as used percentages. Convert
  /// the primary window and (when available) secondary window into the
  /// generic CodingPlanUsage surface used by Crux's toolbar and home widget.
  @override
  Future<CodingPlanUsage> getCodingPlanUsage() async {
    final raw = _credential;
    if (raw == null) {
      throw const CodingPlanUsageError(
        CodingPlanUsageErrorKind.noApiKey,
        'Codex is not signed in',
      );
    }
    final token = await resolveApiKey(raw);
    return _readRateLimitsFromLegacyEndpoint(token);
  }

  Future<CodingPlanUsage> _readRateLimitsFromLegacyEndpoint(
    String token,
  ) async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(
        Uri.parse('https://chatgpt.com/backend-api/wham/usage'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      // Usage is scoped to the same ChatGPT workspace as Responses calls.
      // Omitting ChatGPT-Account-Id here can make this endpoint return a
      // default/empty quota view even though the chat request is correctly
      // rate-limited for the signed-in workspace.
      for (final entry in requestHeaders().entries) {
        request.headers.set(entry.key, entry.value);
      }
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      final body = await response.transform(utf8.decoder).join();
      if (response.statusCode != 200) {
        throw CodingPlanUsageError(
          CodingPlanUsageErrorKind.network,
          'Codex usage request failed (HTTP ${response.statusCode})',
        );
      }
      return parseCodexCodingPlanUsage(
        jsonDecode(body) as Map<String, dynamic>,
      );
    } on TimeoutException {
      throw const CodingPlanUsageError(
        CodingPlanUsageErrorKind.network,
        'Codex usage request timed out',
      );
    } finally {
      client.close(force: true);
    }
  }

  @override
  Map<String, dynamic> buildRequestBody(
    String modelId,
    List<Map<String, dynamic>> messages, {
    String thinkingMode = 'enabled',
    String? reasoningEffort,
    int? thinkingBudget,
    int? maxTokens,
    double temperature = 0,
    double topP = 1.0,
    List<Map<String, dynamic>>? tools,
    String? userId,
  }) {
    final body = super.buildRequestBody(
      modelId,
      messages,
      thinkingMode: thinkingMode,
      reasoningEffort: reasoningEffort,
      thinkingBudget: thinkingBudget,
      maxTokens: maxTokens,
      temperature: temperature,
      topP: topP,
      tools: tools,
      userId: userId,
    );
    // ChatGPT's Codex backend requires stateless Responses requests. This is
    // deliberately Codex-only: public OpenAI API providers retain their own
    // storage policy.
    body['store'] = false;
    body
      ..remove('temperature')
      ..remove('top_p')
      ..remove('max_output_tokens')
      ..remove('user');
    return body;
  }
}
