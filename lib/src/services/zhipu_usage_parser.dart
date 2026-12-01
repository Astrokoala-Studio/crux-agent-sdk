import 'dart:convert';

import '../models/coding_plan_usage.dart';

/// Zhipu publishes model and tool quotas as ordered rows in data.limits.
CodingPlanUsage parseZhipuUsageResponse(
  String body, {
  String providerName = 'zhipu',
}) {
  final dynamic decoded;
  try {
    decoded = jsonDecode(body);
  } on FormatException catch (e) {
    throw CodingPlanUsageError(
      CodingPlanUsageErrorKind.parse,
      'Invalid JSON: ${e.message}',
    );
  }
  if (decoded is! Map<String, dynamic>) {
    throw const CodingPlanUsageError(
      CodingPlanUsageErrorKind.parse,
      'Response root is not a JSON object',
    );
  }

  final code = decoded['code'];
  if (code is num && code != 200 && code != 0) {
    throw CodingPlanUsageError(
      CodingPlanUsageErrorKind.parse,
      'Zhipu quota API returned code=$code: '
      '${decoded['msg'] ?? decoded['message'] ?? 'unknown error'}',
    );
  }
  final data = decoded['data'];
  if (data is! Map<String, dynamic>) {
    throw const CodingPlanUsageError(
      CodingPlanUsageErrorKind.parse,
      'Missing data block in Zhipu quota response',
    );
  }

  final limitsRaw = data['limits'];
  if (limitsRaw is! List) {
    throw const CodingPlanUsageError(
      CodingPlanUsageErrorKind.parse,
      'Missing data.limits array',
    );
  }
  final windows = <CodingPlanWindow>[];
  for (final (index, row) in limitsRaw.indexed) {
    if (row is! Map || row.isEmpty) continue;
    final resource = row['type']?.toString();
    final wireUnit = row['unit']?.toString();
    final periodUnit = switch (wireUnit) {
      '3' => 'hour',
      '5' => 'month',
      '6' => 'week',
      null => null,
      _ => QuotaPeriod.normalize(wireUnit),
    };
    // Older responses omit number for these three established quotas.
    final amount =
        quotaNumber(row['number']) ??
        switch ((resource, wireUnit)) {
          ('TOKENS_LIMIT', '3') => 5,
          ('TOKENS_LIMIT', '6') || ('TIME_LIMIT', '5') => 1,
          _ => null,
        };
    final limit = quotaNumber(row['usage']);
    final used = quotaNumber(row['currentValue']);
    final remaining =
        quotaNumber(row['remaining']) ??
        (limit != null && used != null ? (limit - used).clamp(0, limit) : null);
    final pct = quotaNumber(row['percentage']);
    final resetMs = quotaNumber(row['nextResetTime']);
    final window = CodingPlanWindow(
      key: 'limits[$index]',
      label: row['name']?.toString(),
      resource: resource,
      unit: resource == 'TIME_LIMIT' ? 'calls' : null,
      period: periodUnit != null && amount != null && amount > 0
          ? QuotaPeriod(amount, periodUnit)
          : null,
      limit: limit,
      used: used,
      remaining: remaining,
      remainingPct: pct != null && pct <= 100
          ? 100 - pct
          : limit != null && limit > 0 && remaining != null
          ? (100 * remaining / limit).clamp(0, 100)
          : null,
      resetsAt: resetMs == null || resetMs > 8640000000000000
          ? null
          : DateTime.fromMillisecondsSinceEpoch(resetMs.toInt(), isUtc: true),
      appliesToModel: resource == 'TOKENS_LIMIT',
    );
    if (window.hasData ||
        window.period != null ||
        resource != null ||
        window.label != null)
      windows.add(window);
  }
  if (windows.isEmpty && limitsRaw.isNotEmpty) {
    throw const CodingPlanUsageError(
      CodingPlanUsageErrorKind.parse,
      'No quota rows',
    );
  }
  final tier = data['level']?.toString().trim() ?? '';
  return CodingPlanUsage.fromWindows(
    providerName: providerName,
    modelName: tier.isEmpty
        ? providerName
        : 'ZHIPU ${tier[0].toUpperCase()}${tier.substring(1)}',
    windows: windows,
    fetchedAt: DateTime.now().toUtc(),
  );
}
