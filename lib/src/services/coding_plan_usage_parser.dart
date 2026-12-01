import 'dart:convert';

import '../models/coding_plan_usage.dart';

/// MiniMax remains reports independent pools for each model or modality.
CodingPlanUsage parseCodingPlanUsageResponse(
  String body, {
  required String providerName,
  String? preferredModelName,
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

  final entries = decoded['model_remains'] ?? decoded['data'];
  final rows = entries is List
      ? entries.whereType<Map<String, dynamic>>().toList()
      : entries == null
      ? [decoded]
      : <Map<String, dynamic>>[];
  if (entries is List && entries.isEmpty) {
    return CodingPlanUsage.fromWindows(
      providerName: providerName,
      modelName: preferredModelName ?? providerName,
      windows: const [],
      fetchedAt: DateTime.now().toUtc(),
    );
  }
  if (rows.isEmpty) {
    throw const CodingPlanUsageError(
      CodingPlanUsageErrorKind.parse,
      'No model quota rows',
    );
  }
  final preferred =
      rows.where((r) => r['model_name'] == preferredModelName).firstOrNull ??
      rows.first;
  final now = DateTime.now().toUtc();
  final windows = <CodingPlanWindow>[];
  final counterField = RegExp(
    r'^(?:current_)?(.+)_(remaining_percent|total_count|remaining_count|used_count)$',
  );
  for (final (index, row) in rows.indexed) {
    final fields = <String, Map<String, Object?>>{};
    for (final entry in row.entries) {
      final match = counterField.firstMatch(entry.key);
      if (match != null) {
        (fields[match[1]!] ??= {})[match[2]!] = entry.value;
      } else if (entry.key == 'remains_time' ||
          entry.key.endsWith('_remains_time')) {
        final scope = entry.key == 'remains_time'
            ? 'interval'
            : entry.key.substring(0, entry.key.length - '_remains_time'.length);
        (fields[scope] ??= {})['remains_time'] = entry.value;
      }
    }
    for (final entry in fields.entries) {
      final data = entry.value;
      final period = switch (entry.key) {
        'interval' => const QuotaPeriod(5, 'hour'),
        'hourly' => const QuotaPeriod(1, 'hour'),
        'daily' => const QuotaPeriod(1, 'day'),
        'weekly' => const QuotaPeriod(1, 'week'),
        'monthly' => const QuotaPeriod(1, 'month'),
        _ => null,
      };
      final ms = quotaNumber(data['remains_time']);
      final limit = quotaNumber(data['total_count']);
      final used = quotaNumber(data['used_count']);
      final remaining = quotaNumber(data['remaining_count']);
      final pct =
          quotaNumber(data['remaining_percent']) ??
          (remaining != null && limit != null && limit > 0
              ? 100 * remaining / limit
              : null);
      windows.add(
        CodingPlanWindow(
          key: 'rows[$index].${entry.key}',
          label: period == null ? entry.key : null,
          resource: row['model_name']?.toString(),
          period: period,
          limit: limit,
          used: used,
          remaining: remaining,
          remainingPct: pct?.clamp(0, 100),
          resetsAt: ms == null
              ? null
              : now.add(Duration(milliseconds: ms.round())),
          appliesToModel: identical(row, preferred),
        ),
      );
    }
  }
  if (windows.isEmpty) {
    throw const CodingPlanUsageError(
      CodingPlanUsageErrorKind.parse,
      'No model quota fields',
    );
  }
  return CodingPlanUsage.fromWindows(
    providerName: providerName,
    modelName: preferred['model_name']?.toString() ?? 'unknown',
    windows: windows,
    fetchedAt: now,
  );
}
