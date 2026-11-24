/// A host-owned cache for model history passed to the next turn (for example
/// as AgentRunner.initialHistory). The host supplies an immutable checkpoint
/// and a scope identifying the permissions/configuration used to build it.
class ConversationHistoryCache<K, T extends Object> {
  ConversationHistoryCache({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;
  static const idleLimit = Duration(hours: 12);
  final DateTime Function() _clock;
  final _entries = <K, ({T value, Object scope, DateTime activity})>{};

  T? read(K key, {required Object scope}) {
    final entry = _entries[key];
    if (entry == null) return null;
    if (entry.scope != scope ||
        _clock().difference(entry.activity) > idleLimit) {
      invalidateCache(key);
      return null;
    }
    return entry.value;
  }

  void save(K key, T checkpoint, {required Object scope}) {
    final now = _clock();
    _entries.removeWhere(
      (_, entry) => now.difference(entry.activity) > idleLimit,
    );
    _entries[key] = (value: checkpoint, scope: scope, activity: now);
  }

  /// Only actual conversation activity extends the idle period.
  void turnFinished(K key) {
    final entry = _entries[key];
    if (entry != null) {
      _entries[key] = (
        value: entry.value,
        scope: entry.scope,
        activity: _clock(),
      );
    }
  }

  /// Invalidate all conversations affected by the same access change.
  void invalidateWhere(bool Function(K key) matches) =>
      _entries.removeWhere((key, _) => matches(key));

  /// The host rebuilds from its authoritative, currently accessible history
  /// on the next cache miss. Durable messages and provider caches are separate.
  void invalidateCache(K key) => _entries.remove(key);
}
