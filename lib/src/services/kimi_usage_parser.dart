import 'dart:convert';

import '../models/coding_plan_usage.dart';
import 'coding_plan_usage_parser.dart';

/// Kimi returns detailed sliding windows, a weekly summary, and (on newer
/// endpoints) a duration-keyed map. The map can repeat the detailed counters.
CodingPlanUsage parseKimiUsageResponse(
  String body, {
  String providerName = 'kimi',
}) {
  final Object? payload;
  try {
    payload = jsonDecode(body);
  } on FormatException {
    throw const CodingPlanUsageError(
      CodingPlanUsageErrorKind.parse,
      'Invalid quota response',
    );
  }
  if (payload is! Map<String, dynamic>) {
    throw const CodingPlanUsageError(
      CodingPlanUsageErrorKind.parse,
      'Invalid quota object',
    );
  }
  final now = DateTime.now().toUtc();
  final windows = <CodingPlanWindow>[];
  final limits = payload['limits'];
  if (limits is List) {
    for (final (index, row) in limits.indexed) {
      if (row is! Map<String, dynamic>) continue;
      final key = 'limits[$index]';
      final window = _parseRow(row, key, now, _period(row['window']));
      if (!window.hasData && window.period == null && window.label == null)
        continue;
      windows.add(window);
    }
  }
  final summary = payload['usage'];
  if (summary is Map<String, dynamic>) {
    // Kimi documents this named/top-level summary as the weekly quota when
    // there is no explicit period. An explicit period always takes precedence.
    final period = _period(summary['window']) ?? const QuotaPeriod(1, 'week');
    final window = _parseRow(summary, 'usage', now, period);
    if (window.hasData || summary['window'] is Map || window.label != null) {
      _addView(windows, window);
    }
  }
  final usages = payload['usages'];
  if (usages is Map<String, dynamic>) {
    for (final entry in usages.entries) {
      final row = entry.value;
      if (row is! Map<String, dynamic>) continue;
      final keyPeriod = _periodFromKey(entry.key);
      final period = _period(row['window']) ?? keyPeriod;
      final window = _parseRow(
        row,
        entry.key,
        now,
        period,
        fallbackLabel: period == null ? entry.key : null,
      );
      if (window.hasData || window.period != null || window.label != null) {
        if (_samePeriod(keyPeriod, period)) {
          _addView(windows, window);
        } else {
          windows.add(window);
        }
      }
    }
  }
  if (windows.isEmpty &&
      !(limits is List && limits.isEmpty) &&
      !(usages is Map && usages.isEmpty)) {
    if (payload.containsKey('usage') ||
        payload.containsKey('usages') ||
        (limits is List && limits.isNotEmpty)) {
      throw const CodingPlanUsageError(
        CodingPlanUsageErrorKind.parse,
        'No quota measurements',
      );
    }
    return parseCodingPlanUsageResponse(body, providerName: providerName);
  }
  return CodingPlanUsage.fromWindows(
    providerName: providerName,
    modelName: summary is Map
        ? summary['name']?.toString() ?? providerName
        : providerName,
    windows: windows,
    fetchedAt: now,
  );
}

QuotaPeriod? _period(dynamic raw) {
  if (raw is! Map) return null;
  final amount = num.tryParse('${raw['duration']}');
  final unit = raw['timeUnit'] ?? raw['time_unit'];
  if (amount == null || !amount.isFinite || amount <= 0 || unit == null)
    return null;
  return QuotaPeriod(amount, QuotaPeriod.normalize(unit.toString()));
}

QuotaPeriod? _periodFromKey(String key) {
  final match = RegExp(r'^limit_(\d+)(s|m|h|d|w|mo|y)$').firstMatch(key);
  if (match == null) return null;
  const units = {
    's': 'second',
    'm': 'minute',
    'h': 'hour',
    'd': 'day',
    'w': 'week',
    'mo': 'month',
    'y': 'year',
  };
  return QuotaPeriod(int.parse(match[1]!), units[match[2]]!);
}

CodingPlanWindow _parseRow(
  Map<String, dynamic> row,
  String key,
  DateTime now,
  QuotaPeriod? period, {
  String? fallbackLabel,
}) {
  final detail = row['detail'] is Map ? row['detail'] as Map : row;
  num? number(String field) => quotaNumber(detail[field] ?? row[field]);
  final limit = number('limit');
  final used = number('used');
  final remaining =
      number('remaining') ??
      (limit != null && used != null ? (limit - used).clamp(0, limit) : null);
  final ratio = number('used_ratio');
  final pct = limit != null && limit > 0 && remaining != null
      ? 100 * remaining / limit
      : ratio != null
      ? 100 * (1 - ratio)
      : null;
  DateTime? resetsAt;
  for (final field in ['reset_at', 'resetAt', 'reset_time', 'resetTime']) {
    resetsAt = DateTime.tryParse('${detail[field] ?? row[field]}')?.toUtc();
    if (resetsAt != null) break;
  }
  if (resetsAt == null) {
    for (final field in ['reset_in', 'resetIn', 'ttl', 'window']) {
      final seconds = number(field);
      if (seconds != null) {
        resetsAt = now.add(Duration(milliseconds: (seconds * 1000).round()));
        break;
      }
    }
  }
  return CodingPlanWindow(
    key: key,
    label: row['name']?.toString() ?? fallbackLabel,
    period: period,
    limit: limit,
    used: used,
    remaining: remaining,
    remainingPct: pct?.clamp(0, 100),
    resetsAt: resetsAt,
    resource: row['resource']?.toString(),
    unit: detail['unit']?.toString(),
  );
}

bool _samePeriod(QuotaPeriod? p, QuotaPeriod? q) {
  if (p == null || q == null) return false;
  return p.duration != null
      ? p.duration == q.duration
      : p.unit == q.unit && p.amount == q.amount;
}

// Kimi samples the detail counters and compatibility ratios independently.
// Their reset timestamps and measurements are not part of the pool identity.
// Never fold two detailed rows together or guess which pool an ambiguous view means.
void _addView(List<CodingPlanWindow> windows, CodingPlanWindow view) {
  bool agrees(String? a, String? b) => a == null || b == null || a == b;
  bool compatible(CodingPlanWindow w) =>
      _samePeriod(w.period, view.period) &&
      agrees(w.label, view.label) &&
      agrees(w.resource, view.resource) &&
      agrees(w.unit, view.unit);

  final candidates = windows.indexed
      .where((entry) => compatible(entry.$2))
      .toList();
  if (candidates.length != 1) {
    windows.add(view);
    return;
  }
  final (index, w) = candidates.single;
  windows[index] = CodingPlanWindow(
    key: w.key,
    label: w.label ?? view.label,
    resource: w.resource ?? view.resource,
    unit: w.unit ?? view.unit,
    period: w.period,
    limit: w.limit ?? view.limit,
    used: w.used ?? view.used,
    remaining: w.remaining ?? view.remaining,
    remainingPct: w.remainingPct ?? view.remainingPct,
    resetsAt: w.resetsAt ?? view.resetsAt,
  );
}
