/// No bundled relay. A direct link does not contact any relay service.
const defaultLinkRelays = <String>[];

/// Normalize only the addresses provided by the user.
List<String> linkRelays([List<String> custom = defaultLinkRelays]) =>
    filterActiveRelays(custom);

List<String> filterActiveRelays(Iterable<String> urls) =>
    {for (final url in urls) ?parseRelayUrl(url)}.toList();

/// [text] as a relay URL (`https://host[:port]`, a bare host taken as
/// https), or null when it is not one.
String? parseRelayUrl(String text) {
  var value = text.trim();
  if (value.isEmpty || value.contains(RegExp(r'\s'))) return null;
  if (!value.contains('://')) value = 'https://$value';
  final Uri uri;
  try {
    uri = Uri.parse(value);
  } on FormatException {
    return null;
  }
  if ((uri.scheme != 'https' && uri.scheme != 'http') || uri.host.isEmpty) {
    return null;
  }
  if (uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) return null;
  if (uri.path.isNotEmpty && uri.path != '/') return null;
  final port = uri.hasPort ? ':${uri.port}' : '';
  final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
  return '${uri.scheme}://$host$port';
}
