import 'dart:convert';
import 'dart:io';
import 'package:crux_agent_sdk/crux_agent_sdk.dart';
import 'package:crux_agent_sdk/src/services/llm_provider.dart';
import 'package:crux_agent_sdk/src/services/kimi_usage_parser.dart';
import 'package:crux_agent_sdk/src/services/coding_plan_usage_parser.dart';
import 'package:crux_agent_sdk/src/services/providers/codex_provider.dart';
import 'package:crux_agent_sdk/src/services/zhipu_usage_parser.dart';

var count = 0;
void check(bool ok, String name) {
  if (!ok) throw StateError(name);
  count++;
  print('PASS $name');
}

Future<void> main() async {
  const capFields = {
    'max_tokens',
    'max_completion_tokens',
    'max_output_tokens',
  };
  for (final (type, model, field) in [
    ('kimi', 'k3.1-pro', 'max_completion_tokens'),
    ('zhipu', 'glm-5.4', 'max_tokens'),
    ('openai_compatible', 'chat', 'max_completion_tokens'),
    ('responses', 'chat', 'max_output_tokens'),
    ('anthropic_compatible', 'claude', 'max_tokens'),
    ('minimax', 'MiniMax-M3', 'max_tokens'),
  ]) {
    final provider = resolveProvider(type).provider;
    final unset = provider.buildRequestBody(model, []);
    check(
      !unset.keys.any(capFields.contains),
      '$type omits an unset output cap',
    );
    final configured = provider.buildRequestBody(model, [], maxTokens: 1234);
    check(
      configured[field] == 1234 &&
          configured.keys.where(capFields.contains).length == 1,
      '$type sends only the configured output cap',
    );
  }
  final oa = resolveProvider('openai').provider;
  var body = oa.buildRequestBody(
    'gpt-4.1',
    [],
    userId: 'private',
    maxTokens: 700,
  );
  check(
    !body.containsKey('thinking') &&
        !body.containsKey('user_id') &&
        !body.containsKey('reasoning_effort'),
    'OpenAI standard fields',
  );
  body = oa.buildRequestBody(
    'gpt-5.4',
    [],
    reasoningEffort: 'low',
    maxTokens: 800,
  );
  check(
    body['reasoning_effort'] == 'low' &&
        !body.containsKey('temperature') &&
        body['max_completion_tokens'] == 800,
    'OpenAI reasoning',
  );
  final ds = resolveProvider('deepseek_chat').provider;
  body = ds.buildRequestBody(
    'deepseek-flash',
    [],
    reasoningEffort: 'low',
    maxTokens: 900,
  );
  check(
    body['max_tokens'] == 900 &&
        body['reasoning_effort'] == 'low' &&
        !body.containsKey('temperature'),
    'DeepSeek current thinking',
  );
  body = ds.buildRequestBody(
    'deepseek-flash',
    [],
    thinkingMode: 'disabled',
    temperature: .4,
  );
  check(
    body['temperature'] == .4 &&
        (body['thinking'] as Map)['type'] == 'disabled',
    'DeepSeek nonthinking',
  );
  final kimi = resolveProvider('kimi').provider;
  body = kimi.buildRequestBody('k3-256k', [], maxTokens: 1234);
  check(
    body['model'] == 'k3-256k' &&
        body['max_completion_tokens'] == 1234 &&
        body['temperature'] == 1,
    'Kimi ID and output cap',
  );
  check(
    kimi.requestHeaders()['User-Agent']!.startsWith('Crux-Agent-SDK'),
    'honest client identity',
  );
  try {
    kimi.buildRequestBody('k3.1-pro', [], thinkingMode: 'disabled');
    throw StateError('accepted off');
  } on ArgumentError {
    count++;
  }
  final z = resolveProvider('zhipu').provider;
  body = z.buildRequestBody(
    'glm-5.3',
    [],
    maxTokens: 950,
    reasoningEffort: 'low',
  );
  check(
    body['max_tokens'] == 950 &&
        !body.containsKey('user_id') &&
        body['reasoning_effort'] == 'low',
    'GLM fields',
  );
  final short = {
    'window': {'duration': 300, 'timeUnit': 'MINUTE'},
    'detail': {'limit': 100, 'used': 20},
  };
  var usage = parseKimiUsageResponse(
    jsonEncode({
      'limits': [short],
    }),
  );
  check(
    usage.hasIntervalWindow &&
        !usage.hasWeeklyWindow &&
        usage.intervalRemainingPct == 80,
    'Kimi no invented weekly',
  );
  usage = parseKimiUsageResponse(
    jsonEncode({
      'usage': {'name': 'Weekly', 'limit': 100, 'used': 30},
    }),
  );
  check(
    !usage.hasIntervalWindow &&
        usage.hasWeeklyWindow &&
        usage.weeklyRemainingPct == 70,
    'Kimi summary only',
  );
  usage = parseKimiUsageResponse(
    jsonEncode({
      'limits': [short],
      'usage': {'limit': 100, 'used': 30},
    }),
  );
  check(
    usage.intervalRemainingPct == 80 && usage.weeklyRemainingPct == 70,
    'Kimi two windows',
  );
  final reset = DateTime.now().toUtc().add(const Duration(hours: 2));
  usage = parseKimiUsageResponse(
    jsonEncode({
      'usage': {
        'limit': '100',
        'used': '4',
        'resetTime': reset.toIso8601String(),
      },
      'limits': [
        {
          'window': {'duration': 300, 'timeUnit': 'TIME_UNIT_MINUTE'},
          'detail': {
            'limit': '100',
            'used': '17',
            'resetTime': reset.toIso8601String(),
          },
        },
        {
          'window': {'duration': 18000, 'timeUnit': 'UNKNOWN'},
          'detail': {'limit': '100', 'used': '98'},
        },
      ],
    }),
  );
  check(
    usage.hasIntervalWindow &&
        usage.intervalRemainingPct == 83 &&
        usage.hasWeeklyWindow &&
        usage.weeklyRemainingPct == 96 &&
        usage.intervalRemains!.inMinutes >= 119 &&
        usage.weeklyRemains!.inMinutes >= 119,
    'Kimi protobuf duration and resetTime in both windows',
  );
  usage = parseZhipuUsageResponse(
    jsonEncode({
      'code': 200,
      'data': {
        'limits': [
          {'type': 'TOKENS_LIMIT', 'unit': 3, 'percentage': 100},
        ],
      },
    }),
  );
  check(
    usage.hasIntervalWindow &&
        !usage.hasWeeklyWindow &&
        usage.intervalRemainingPct == 0,
    'GLM missing versus depleted',
  );
  final partial = parseKimiUsageResponse(
    '{"usage":{"limit":100}}',
  ).windows.single;
  check(
    partial.limit == 100 &&
        partial.remainingPct == null &&
        partial.remaining == null,
    'Kimi partial counters stay unknown',
  );
  usage = parseKimiUsageResponse(
    jsonEncode({
      'limits': [
        {
          'name': 'Text',
          'window': {'duration': 1, 'timeUnit': 'DAY'},
          'detail': {'limit': 100},
          'resetTime': reset.toIso8601String(),
        },
        {
          'name': 'Images',
          'window': {'duration': 1, 'timeUnit': 'DAY'},
          'detail': {'remaining': 0},
        },
      ],
      'usages': {
        'limit_1d': {'name': 'Text', 'used_ratio': 0.25},
        'limit_2h': {'used_ratio': 0.5},
      },
    }),
  );
  check(
    usage.windows.length == 3 &&
        !usage.hasIntervalWindow &&
        !usage.hasWeeklyWindow &&
        usage.windows.first.remainingPct == 75 &&
        usage.windows.first.resetsAt == reset &&
        usage.windows[1].remaining == 0 &&
        usage.windows.last.period?.duration == const Duration(hours: 2),
    'Kimi merges named alternate views and preserves same-period independent pools',
  );
  final detail5h = {
    'window': {'duration': 300, 'timeUnit': 'TIME_UNIT_MINUTE'},
    'detail': {
      'limit': '100',
      'remaining': '83',
      'resetTime': reset.toIso8601String(),
    },
  };
  final alias5h = {
    'used_ratio': 0.165,
    'reset_time': reset.add(const Duration(seconds: 2)).toIso8601String(),
  };
  usage = parseKimiUsageResponse(
    jsonEncode({
      'limits': [detail5h],
      'usage': {'limit': '100', 'remaining': '50'},
      'usages': {
        'limit_5h': alias5h,
        'limit_7d': {'used_ratio': 0.5},
      },
    }),
  );
  check(
    usage.windows.length == 2 &&
        usage.windows.first.remainingPct == 83 &&
        usage.windows.first.resetsAt == reset,
    'Kimi 83% detail and 83.5% alternate view sampled two seconds later describe one window',
  );
  usage = parseKimiUsageResponse(
    jsonEncode({
      'limits': [
        {...detail5h, 'resource': 'text'},
      ],
      'usages': {
        'limit_5h': {...alias5h, 'resource': 'image'},
      },
    }),
  );
  check(
    usage.windows.length == 2 &&
        usage.windows.map((w) => w.resource).join(',') == 'text,image',
    'Independent same-period Kimi resources survive compatibility reconciliation',
  );
  usage = parseZhipuUsageResponse(
    jsonEncode({
      'data': {
        'limits': [
          {
            'type': 'TIME_LIMIT',
            'unit': 5,
            'number': 1,
            'usage': 4000,
            'currentValue': 4000,
            'remaining': 0,
            'percentage': 100,
            'nextResetTime': reset.millisecondsSinceEpoch,
          },
          {'type': 'TOKENS_LIMIT', 'unit': 3, 'number': 2, 'percentage': 25},
          {
            'type': 'OTHER_POOL',
            'unit': 17,
            'number': 2,
            'name': 'New resource',
          },
        ],
      },
    }),
  );
  final monthly = usage.windows.first.toJson();
  check(
    usage.windows.length == 3 &&
        !usage.hasIntervalWindow &&
        !usage.hasWeeklyWindow &&
        monthly['unit'] == 'calls' &&
        monthly['limit'] == 4000 &&
        monthly['remaining'] == 0 &&
        monthly['appliesToModel'] == false &&
        !monthly.containsKey('durationMs') &&
        (monthly['resetsAt'] as String).endsWith('Z') &&
        usage.windows[1].appliesToModel &&
        usage.windows[1].period?.duration == const Duration(hours: 2) &&
        usage.windows[1].remainingPct == 75 &&
        usage.windows.last.period?.unit == '17' &&
        usage.windows.last.remainingPct == null,
    'GLM preserves order, monthly calls, actual period sizes and unknown enum',
  );
  usage = parseZhipuUsageResponse(
    '{"data":{"limits":[{"type":"TOKENS_LIMIT","unit":3}]}}',
  );
  check(
    usage.windows.single.remainingPct == null && !usage.hasIntervalWindow,
    'GLM missing percentage cannot imply exhaustion',
  );
  usage = parseCodingPlanUsageResponse(
    jsonEncode({
      'model_remains': [
        {'model_name': 'video', 'current_interval_remaining_percent': 0},
        {
          'model_name': 'general',
          'current_interval_remaining_percent': 42,
          'current_monthly_remaining_percent': 31,
          'monthly_remains_time': 3000,
        },
      ],
    }),
    providerName: 'minimax',
    preferredModelName: 'general',
  );
  check(
    usage.windows.length == 3 &&
        usage.intervalRemainingPct == 42 &&
        !usage.hasWeeklyWindow &&
        !usage.windows.first.appliesToModel &&
        usage.windows.last.period?.unit == 'month' &&
        usage.windows.last.resetsAt?.difference(usage.fetchedAt) ==
            const Duration(seconds: 3),
    'MiniMax retains every model pool and projects the preferred model',
  );
  usage = parseCodingPlanUsageResponse(
    '{"weekly_remaining_percent":42}',
    providerName: 'minimax',
  );
  check(
    usage.windows.length == 1 &&
        usage.weeklyRemainingPct == 42 &&
        !usage.hasIntervalWindow,
    'MiniMax flat weekly-only shape',
  );
  usage = parseCodexCodingPlanUsage({
    'rateLimitsByLimitId': {
      'codex': {
        'primary': {'usedPercent': 20, 'windowDurationMins': 300},
      },
      'images': {
        'secondary': {'usedPercent': 100, 'windowDurationMins': 1440},
      },
      'new_pool': {
        'primary': {'usedPercent': 30},
      },
    },
  });
  check(
    usage.windows.length == 3 &&
        usage.intervalRemainingPct == 80 &&
        !usage.hasWeeklyWindow &&
        usage.windows[1].resource == 'images' &&
        !usage.windows[1].appliesToModel &&
        usage.windows.last.period == null,
    'Codex includes additional resources and unmeasured periods',
  );
  usage = parseZhipuUsageResponse('{"data":{"limits":[]}}');
  check(
    usage.windows.isEmpty && !usage.hasIntervalWindow && !usage.hasWeeklyWindow,
    'Empty provider list has no invented usage',
  );
  usage = CodingPlanUsage(
    providerName: 'legacy',
    modelName: 'legacy',
    intervalRemainingPct: 0,
    weeklyRemainingPct: 17,
    hasIntervalWindow: false,
    fetchedAt: reset,
  );
  check(
    usage.windows.single.remainingPct == 17 &&
        usage.windows.single.period?.unit == 'week',
    'Legacy SDK constructor preserves reported windows',
  );
  final server = await HttpServer.bind('127.0.0.1', 0);
  var status = 200,
      payload =
          '{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"12.50","granted_balance":"0","topped_up_balance":"12.50"}]}';
  String? auth, path;
  var requests = 0;
  server.listen((r) async {
    requests++;
    auth = r.headers.value('authorization');
    path = r.uri.path;
    r.response.statusCode = status;
    if (status == 302)
      r.response.headers.set(
        'location',
        'http://127.0.0.1:${server.port}/leak',
      );
    r.response.write(payload);
    await r.response.close();
  });
  ProviderConfig config(String type) => ProviderConfig(
    name: type,
    type: type,
    wireFamily: WireFamily.openaiCompatible,
    endpointUrl: 'http://127.0.0.1:${server.port}/v1',
    models: [],
  );
  const client = ProviderAccountClient();
  try {
    final balance =
        await client.fetch(
              provider: config('deepseek_chat'),
              apiKey: 'synthetic',
            )
            as CreditBalance;
    check(
      balance.primaryBalance!.totalBalance == '12.50' &&
          auth == 'Bearer synthetic' &&
          path == '/user/balance',
      'balance HTTP transport',
    );
    payload = jsonEncode({
      'limits': [short],
    });
    await client.fetch(provider: config('kimi'), apiKey: 'synthetic');
    check(
      path == '/v1/usages' && auth == 'Bearer synthetic',
      'Kimi usage transport',
    );
    payload =
        '{"code":200,"data":{"limits":[{"type":"TOKENS_LIMIT","unit":6,"percentage":12}]}}';
    await client.fetch(provider: config('zhipu'), apiKey: 'synthetic');
    check(
      path == '/api/monitor/usage/quota/limit' && auth == 'synthetic',
      'GLM raw authentication',
    );
    for (final code in [401, 404, 429, 302]) {
      status = code;
      final before = requests;
      try {
        await client.fetch(provider: config('kimi'), apiKey: 'synthetic');
        throw StateError('accepted HTTP error');
      } on AccountQueryError catch (e) {
        check(
          e.status == code &&
              requests == before + 1 &&
              !e.toString().contains('synthetic'),
          'HTTP $code safe error / no redirect',
        );
      }
    }
    status = 200;
    payload = 'not-json-secret';
    try {
      await client.fetch(provider: config('kimi'), apiKey: 'synthetic');
      throw StateError('accepted malformed');
    } on AccountQueryError catch (e) {
      check(
        e.code == 'invalid_response' && !e.toString().contains('secret'),
        'sanitized parse failure',
      );
    }
    try {
      await client.fetch(provider: config('openai'), apiKey: 'synthetic');
      throw StateError('invented billing');
    } on AccountQueryError catch (e) {
      check(e.code == 'unsupported', 'OpenAI billing unsupported');
    }
  } finally {
    await server.close(force: true);
  }
  print('PASS $count provider/account checks');
}
