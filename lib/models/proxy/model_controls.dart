part of 'model_proxy.dart';

/// Keep the service tier and fixed/long-running effort semantics identical
/// for app-server and OMP native Responses. Do not modify SDK tool IDs,
/// summary preferences or encrypted response items.
bool _responsesControls(
  Map<String, Object?> body,
  ProviderProtocol protocol,
  String model,
  String? effort,
  bool fast,
) {
  body.remove('service_tier');
  if (fast) body['service_tier'] = 'priority';
  if (effort == null) return true;
  if (effort == 'none') {
    body.remove('reasoning');
  } else if (effort == 'persistent') {
    if (protocol != ProviderProtocol.openaiResponses || !isAstraModel(model)) {
      return false;
    }
    applyResponsesEffort(body, model, effort);
  } else {
    body['reasoning'] = {
      if (body['reasoning'] case final Map previous) ...previous,
      'effort': effort,
    };
  }
  return true;
}

/// An absent effort does not mean "off" on DeepSeek V4. Only issue
/// these vendor-specific fields for the corresponding API family.
/// https://api-docs.deepseek.com/guides/thinking_mode
void _deepSeekControls(
  Map<String, Object?> body,
  String model,
  String? effort, {
  bool messages = false,
}) {
  if (effort == null ||
      effort.isEmpty ||
      !RegExp(
        r'(^|[/._:-])deepseek[-_.:]?v4([/._:-]|$)',
        caseSensitive: false,
      ).hasMatch(model)) {
    return;
  }
  final level = switch (effort) {
    'none' || 'off' => 'off',
    'minimal' || 'low' => 'low',
    'medium' || 'high' || 'xhigh' => 'high',
    'max' || 'ultra' => 'max',
    _ => null,
  };
  if (level == null) return;
  body['thinking'] = {'type': level == 'off' ? 'disabled' : 'enabled'};
  if (messages) {
    final output = <String, Object?>{
      if (body['output_config'] case final Map<String, Object?> config)
        ...config,
    }..remove('effort');
    if (level != 'off') output['effort'] = level;
    if (output.isEmpty) {
      body.remove('output_config');
    } else {
      body['output_config'] = output;
    }
    return;
  }
  if (level == 'off') {
    body.remove('reasoning_effort');
  } else {
    body['reasoning_effort'] = level;
  }
}
