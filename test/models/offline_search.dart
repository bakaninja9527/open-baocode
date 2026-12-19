import 'package:bao_websearch/bao_websearch.dart';

/// A deterministic search engine with no outbound network access.
class OfflineSearch extends WebSearch {
  OfflineSearch() : super(engines: const []);

  final queries = <String>[];

  @override
  Future<List<SearchHit>> search(
    String query, {
    List<String> allowedDomains = const [],
    List<String> blockedDomains = const [],
  }) async {
    queries.add(query);
    throw const SearchException('fixture offline');
  }
}
