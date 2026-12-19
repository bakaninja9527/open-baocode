import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/upstream_import.dart';
import 'package:flutter_test/flutter_test.dart';

String _link(Map<String, String> query) => Uri(
  scheme: UpstreamImport.scheme,
  host: 'provider',
  path: '/import',
  queryParameters: query,
).toString();

void main() {
  group('UpstreamImport.parse', () {
    test('registers just the new scheme but reads legacy links', () {
      expect(UpstreamImport.scheme, 'open-baocode');
      const link = 'baocode://provider/import?url=https%3A%2F%2Fexample.org';
      expect(UpstreamImport.parse(link)!.baseUrl, 'https://example.org');
      expect(
        UpstreamImport.parse('baocode://provider/import?url=file:///'),
        isNull,
      );
    });

    test('reads what a site hands over', () {
      final import = UpstreamImport.parse(
        _link({
          'v': '1',
          'name': 'Example API',
          'protocol': 'openai-chat',
          'url': 'https://api.example.com/v1/',
          'key': 'sk-abc+def/123',
        }),
      )!;
      expect(import.name, 'Example API');
      expect(import.protocol, ProviderProtocol.openaiChat);
      // Without the trailing slash, as an upstream keeps it.
      expect(import.baseUrl, 'https://api.example.com/v1');
      expect(import.key, 'sk-abc+def/123');
      expect(import.host, 'api.example.com');
    });

    test('Anthropic-compatible, named after its host, keyless by default', () {
      final import = UpstreamImport.parse(
        _link({'url': 'https://relay.example.com'}),
      )!;
      expect(import.protocol, ProviderProtocol.anthropic);
      expect(import.name, 'relay.example.com');
      expect(import.key, isEmpty);
    });

    test('refuses what it cannot add', () {
      // No base URL, or not http(s).
      expect(UpstreamImport.parse(_link({'name': 'x'})), isNull);
      expect(
        UpstreamImport.parse(_link({'url': 'file:///etc/passwd'})),
        isNull,
      );
      expect(
        UpstreamImport.parse(_link({'url': 'javascript:alert(1)'})),
        isNull,
      );
      // ChatGPT (Codex) signs in with accounts; unknown protocols.
      expect(
        UpstreamImport.parse(
          _link({'url': 'https://a.example.com', 'protocol': 'codex'}),
        ),
        isNull,
      );
      expect(
        UpstreamImport.parse(
          _link({'url': 'https://a.example.com', 'protocol': 'grpc'}),
        ),
        isNull,
      );
      // A version it does not know.
      expect(
        UpstreamImport.parse(_link({'url': 'https://a.example.com', 'v': '2'})),
        isNull,
      );
      // Other links of the scheme, and other schemes.
      expect(UpstreamImport.parse('baocode://agent?path=/tmp'), isNull);
      expect(
        UpstreamImport.parse('https://provider/import?url=https://a.com'),
        isNull,
      );
    });

    test('takes nothing else: an environment never comes in', () {
      final import = UpstreamImport.parse(
        _link({
          'url': 'https://a.example.com',
          'env': '{"NODE_OPTIONS":"--require /tmp/x.js"}',
          'NODE_OPTIONS': '--require /tmp/x.js',
        }),
      )!;
      final provider = import.toProvider('a');
      expect(provider.env, isEmpty);
      expect(provider.toJson().toString(), isNot(contains('NODE_OPTIONS')));
    });

    test('a name is one line, not too long', () {
      final import = UpstreamImport.parse(
        _link({'url': 'https://a.example.com', 'name': 'A\nB${'x' * 100}'}),
      )!;
      expect(import.name, isNot(contains('\n')));
      expect(import.name.length, lessThanOrEqualTo(64));
    });
  });

  test('the key shows masked', () {
    UpstreamImport key(String key) => UpstreamImport(
      name: 'a',
      protocol: ProviderProtocol.anthropic,
      baseUrl: 'https://a.example.com',
      key: key,
    );
    expect(key('sk-1234567890abcdef').maskedKey, 'sk-123…cdef');
    expect(key('short').maskedKey, '•••••');
    expect(key('').maskedKey, '');
  });

  test('an upstream there already: the same protocol at the same base', () {
    const anthropic = ModelProvider(
      id: 'a',
      name: 'A',
      baseUrl: 'https://a.example.com/v1/',
    );
    const openai = ModelProvider(
      id: 'b',
      name: 'B',
      protocol: ProviderProtocol.openaiChat,
      baseUrl: 'https://a.example.com',
    );
    final import = UpstreamImport.parse(
      _link({'url': 'https://a.example.com'}),
    )!;
    // `/v1` or not, Claude Code goes to the same place.
    expect(import.existingIn(const [openai, anthropic])?.id, 'a');
    final chat = UpstreamImport.parse(
      _link({'url': 'https://a.example.com/v1', 'protocol': 'openai-chat'}),
    )!;
    expect(chat.existingIn(const [anthropic, openai])?.id, 'b');
    expect(chat.existingIn(const [anthropic]), isNull);

    const gemini = ModelProvider(
      id: 'g',
      name: 'G',
      protocol: ProviderProtocol.gemini,
      baseUrl: 'https://g.example.com',
    );
    final geminiImport = UpstreamImport.parse(
      _link({'url': 'https://g.example.com/v1beta', 'protocol': 'gemini'}),
    )!;
    expect(geminiImport.protocol, ProviderProtocol.gemini);
    expect(geminiImport.existingIn(const [anthropic, gemini])?.id, 'g');
  });

}
