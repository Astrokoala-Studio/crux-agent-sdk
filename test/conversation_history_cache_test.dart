import 'package:crux_agent_sdk/crux_agent_sdk.dart';

void main() {
  var now = DateTime.utc(2026);
  final cache = ConversationHistoryCache<String, String>(clock: () => now);
  String? read([String scope = 'member']) => cache.read('chat', scope: scope);
  void check(bool condition) {
    if (!condition) throw StateError('Unexpected conversation cache state');
  }

  cache.save('chat', 'first', scope: 'member');
  now = now.add(const Duration(hours: 1));
  cache.turnFinished('chat');
  now = now.add(const Duration(hours: 12));
  check(read() == 'first');
  now = now.add(const Duration(microseconds: 1));
  check(read() == null);
  cache.save('chat', 'second', scope: 'member');
  check(read('revoked') == null && read() == null);
  cache.save('chat', 'third', scope: 'member');
  cache.invalidateCache('chat');
  cache.turnFinished('chat');
  check(read() == null);
}
