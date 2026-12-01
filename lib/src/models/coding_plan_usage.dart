/// A period reported by the provider. Calendar periods keep their own units.
class QuotaPeriod {
  final num amount;
  final String unit;
  const QuotaPeriod(this.amount, this.unit);

  Duration? get duration {
    final scale = switch (unit) {
      'second' => 1000,
      'minute' => 60000,
      'hour' => 3600000,
      'day' => 86400000,
      'week' => 604800000,
      _ => null,
    };
    if (scale == null || amount <= 0) return null;
    return Duration(milliseconds: (amount * scale).round());
  }

  static String normalize(String value) {
    final unit = value
        .replaceFirst(RegExp('^TIME_UNIT_', caseSensitive: false), '')
        .toLowerCase();
    for (final name in [
      'second',
      'minute',
      'hour',
      'day',
      'week',
      'month',
      'year',
    ]) {
      if (unit == name || unit == '${name}s') return name;
    }
    return value;
  }
}

/// One independent quota reported by a subscription. A count of zero is data;
/// a missing counter, reset, or period remains null.
class CodingPlanWindow {
  final String key;
  final String? label;
  final String? resource;
  final String? unit;
  final QuotaPeriod? period;
  final DateTime? resetsAt;
  final num? limit;
  final num? used;
  final num? remaining;
  final num? remainingPct;
  final bool appliesToModel;

  const CodingPlanWindow({
    required this.key,
    this.label,
    this.resource,
    this.unit,
    this.period,
    this.resetsAt,
    this.limit,
    this.used,
    this.remaining,
    this.remainingPct,
    this.appliesToModel = true,
  });

  bool get hasData =>
      limit != null ||
      used != null ||
      remaining != null ||
      remainingPct != null ||
      resetsAt != null;

  Map<String, Object?> toJson() => {
    'key': key,
    if (label != null) 'label': label,
    if (resource != null) 'resource': resource,
    if (unit != null) 'unit': unit,
    if (period != null)
      'period': {'amount': period!.amount, 'unit': period!.unit},
    if (period?.duration != null)
      'durationMs': period!.duration!.inMilliseconds,
    if (resetsAt != null) 'resetsAt': resetsAt!.toUtc().toIso8601String(),
    if (limit != null) 'limit': limit,
    if (used != null) 'used': used,
    if (remaining != null) 'remaining': remaining,
    if (remainingPct != null) 'remainingPct': remainingPct,
    'appliesToModel': appliesToModel,
  };
}

/// Providers may encode quota counters as JSON numbers or decimal strings.
num? quotaNumber(Object? value) {
  final n = value is num
      ? value
      : value is String
      ? num.tryParse(value)
      : null;
  return n != null && n.isFinite && n >= 0 ? n : null;
}

/// All quota windows in provider order, plus historical 5h/weekly projections.
class CodingPlanUsage {
  final List<CodingPlanWindow>? _windows;

  /// A legacy caller can still construct a snapshot from the original fields.
  /// Only the legacy constructor needs this conversion.
  List<CodingPlanWindow> get windows =>
      _windows ??
      [
        if (hasIntervalWindow)
          CodingPlanWindow(
            key: 'interval',
            period: const QuotaPeriod(5, 'hour'),
            remainingPct: intervalRemainingPct,
            resetsAt: intervalRemains == null
                ? null
                : fetchedAt.add(intervalRemains!),
          ),
        if (hasWeeklyWindow)
          CodingPlanWindow(
            key: 'weekly',
            period: const QuotaPeriod(1, 'week'),
            remainingPct: weeklyRemainingPct,
            resetsAt: weeklyRemains == null
                ? null
                : fetchedAt.add(weeklyRemains!),
          ),
      ];

  /// Provider name this snapshot is for (e.g. `"minimax"`).
  final String providerName;

  /// The `model_name` field from the API row we picked (e.g. `"general"`).
  /// Useful for diagnostics and hover hints; not displayed directly.
  final String modelName;

  /// Percentage of the 5-hour rolling window remaining (0–100).
  ///
  /// Read only when [hasIntervalWindow] is true. Some providers/plans expose
  /// only a longer window, in which case this retained placeholder value lets
  /// the common snapshot shape stay non-null without inventing a 5-hour limit.
  final int intervalRemainingPct;

  /// Whether the provider actually returned a short (normally five-hour)
  /// window. Defaults to true for existing providers that always return one.
  final bool hasIntervalWindow;

  /// Percentage of the weekly window remaining (0–100).
  final int weeklyRemainingPct;

  /// Whether the provider actually returned a long (normally weekly) window.
  final bool hasWeeklyWindow;

  /// Time until the 5-hour window resets. Sourced from the
  /// `remains_time` field on the API row (milliseconds).
  /// `null` when the provider didn't return a countdown.
  final Duration? intervalRemains;

  /// Time until the weekly window resets. Sourced from the
  /// `weekly_remains_time` field on the API row (milliseconds).
  /// `null` when the provider didn't return a countdown.
  final Duration? weeklyRemains;

  /// When this snapshot was fetched.
  final DateTime fetchedAt;

  const CodingPlanUsage({
    List<CodingPlanWindow>? windows,
    required this.providerName,
    required this.modelName,
    required this.intervalRemainingPct,
    required this.weeklyRemainingPct,
    required this.fetchedAt,
    this.hasIntervalWindow = true,
    this.hasWeeklyWindow = true,
    this.intervalRemains,
    this.weeklyRemains,
  }) : _windows = windows;

  /// Keep the historical two-field accessors for clients that still use them.
  /// They refer only to a reported five-hour or seven-day model quota.
  factory CodingPlanUsage.fromWindows({
    required String providerName,
    required String modelName,
    required List<CodingPlanWindow> windows,
    required DateTime fetchedAt,
  }) {
    CodingPlanWindow? matching(Duration period) {
      for (final w in windows) {
        if (w.appliesToModel &&
            w.remainingPct != null &&
            w.period?.duration == period)
          return w;
      }
      return null;
    }

    final short = matching(const Duration(hours: 5));
    final week = matching(const Duration(days: 7));
    return CodingPlanUsage(
      providerName: providerName,
      modelName: modelName,
      fetchedAt: fetchedAt,
      windows: List.unmodifiable(windows),
      hasIntervalWindow: short != null,
      hasWeeklyWindow: week != null,
      intervalRemainingPct: short?.remainingPct?.round() ?? 0,
      weeklyRemainingPct: week?.remainingPct?.round() ?? 0,
      intervalRemains: short?.resetsAt?.difference(fetchedAt),
      weeklyRemains: week?.resetsAt?.difference(fetchedAt),
    );
  }

  @override
  String toString() =>
      'CodingPlanUsage($providerName/$modelName: '
      '5h=$intervalRemainingPct% 1w=$weeklyRemainingPct%)';

  /// Format the 5h window's remaining time as a short human label
  /// (e.g. `"4h 32m"`, `"23m 15s"`, `"<1s"`). Returns `null` when
  /// the snapshot has no countdown (e.g. provider didn't return
  /// `remains_time`).
  String? formatIntervalRemains() => intervalRemains == null
      ? null
      : formatCodingPlanRemains(intervalRemains!);

  /// Format the weekly window's remaining time as a short human
  /// label (e.g. `"6d 4h"`, `"18h 32m"`). Returns `null` when
  /// the snapshot has no countdown.
  String? formatWeeklyRemains() =>
      weeklyRemains == null ? null : formatCodingPlanRemains(weeklyRemains!);
}

/// Format a [Duration] as a compact countdown label. The pair of
/// units is chosen by magnitude so the label stays a similar width
/// for short and long windows:
///
///   * `>= 1 day`  →  `"6d 4h"`   (or `"7d"` when 0 hours left)
///   * `>= 1 hour` →  `"4h 32m"`  (or `"5h"` when 0 minutes left)
///   * `>= 1 min`  →  `"23m 15s"` (or `"32m"` when 0 seconds left)
///   * `>= 1 s`    →  `"45s"`
///   * `else`      →  `"<1s"`
///
/// Public so the hover-countdown ticker in
/// [CodingPlanUsageDisplay] can format decremented durations that
/// aren't anchored to a snapshot's `intervalRemains` /
/// `weeklyRemains` fields. The instance methods
/// [CodingPlanUsage.formatIntervalRemains] and
/// [CodingPlanUsage.formatWeeklyRemains] delegate here.
String formatCodingPlanRemains(Duration d) {
  if (d.isNegative) return '<1s';
  if (d.inDays >= 1) {
    final hours = d.inHours - d.inDays * 24;
    return hours > 0 ? '${d.inDays}d ${hours}h' : '${d.inDays}d';
  }
  if (d.inHours >= 1) {
    final minutes = d.inMinutes - d.inHours * 60;
    return minutes > 0 ? '${d.inHours}h ${minutes}m' : '${d.inHours}h';
  }
  if (d.inMinutes >= 1) {
    final seconds = d.inSeconds - d.inMinutes * 60;
    return seconds > 0 ? '${d.inMinutes}m ${seconds}s' : '${d.inMinutes}m';
  }
  if (d.inSeconds >= 1) return '${d.inSeconds}s';
  return '<1s';
}

/// Reason a [CodingPlanUsageService] couldn't return a snapshot.
/// Kept narrow so the UI can pick a different placeholder for each.
enum CodingPlanUsageErrorKind {
  /// Provider has no `[quota]` table in its TOML config.
  notConfigured,

  /// Provider has a `[quota]` config but no API key is set.
  noApiKey,

  /// The HTTP call failed (timeout, connection refused, non-2xx, etc.).
  network,

  /// The response couldn't be parsed.
  parse,
}

class CodingPlanUsageError {
  final CodingPlanUsageErrorKind kind;
  final String message;

  const CodingPlanUsageError(this.kind, this.message);

  @override
  String toString() => 'CodingPlanUsageError(${kind.name}: $message)';
}
