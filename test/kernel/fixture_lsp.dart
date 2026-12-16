// A local executable for the OMP smoke test. Models and language servers
// see only the disposable project. Nothing from the host SDK is queried.
import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  final trace = File.fromUri(
    File(Platform.resolvedExecutable).parent.uri.resolve('lsp-calls.txt'),
  );
  void mark(String step) =>
      trace.writeAsStringSync('$step\n', mode: FileMode.append, flush: true);
  mark('started');
  final buffer = <int>[];
  await for (final data in stdin) {
    buffer.addAll(data);
    while (true) {
      final head = latin1.decode(buffer);
      final i = head.indexOf('\r\n\r\n');
      if (i < 0) break;
      final len = int.parse(
        RegExp(
          r'content-length:\s*(\d+)',
          caseSensitive: false,
        ).firstMatch(head.substring(0, i))![1]!,
      );
      if (buffer.length < i + 4 + len) break;
      final msg =
          jsonDecode(utf8.decode(buffer.sublist(i + 4, i + 4 + len))) as Map;
      buffer.removeRange(0, i + 4 + len);
      final method = msg['method'];
      if (method == 'exit') return;
      if (method == 'textDocument/didOpen') mark('opened');
      if (msg['id'] == null) continue;
      if (method == 'textDocument/hover') mark('hover');
      final result = switch (method) {
        'initialize' => {
          'capabilities': {'textDocumentSync': 1, 'hoverProvider': true},
        },
        'textDocument/hover' => {
          'contents': {'kind': 'plaintext', 'value': 'LOCAL_SYMBOL_DETAIL'},
        },
        _ => null,
      };
      final reply = utf8.encode(
        jsonEncode({'jsonrpc': '2.0', 'id': msg['id'], 'result': result}),
      );
      stdout.add([
        ...ascii.encode('Content-Length: ${reply.length}\r\n\r\n'),
        ...reply,
      ]);
      await stdout.flush();
    }
  }
}
