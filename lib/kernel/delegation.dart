/// Capabilities are assigned by the workspace. Tool arguments are never
/// consulted when determining the role of the caller.
class Delegation {
  const Delegation(this.id, {this.review = false});
  static const key = 'delegatedSession';
  static const readOnly = 'frozenReview';
  static const keys = {key, readOnly};
  final String id;
  final bool review;
  Map<String, String> get settings => {key: id, if (review) readOnly: 'true'};

  static Delegation? from(Map<String, String> settings) {
    final id = settings[key];
    if (id == null && !settings.containsKey(readOnly)) return null;
    return Delegation(id ?? '', review: settings.containsKey(readOnly));
  }

  // Do not expose a second cross-session control plane to a worker.
  // Native subagents/tools remain under their engine's own policies.
  bool allows(String name) => review
      ? name == 'session_changes'
      : !const {
          'session_new',
          'session_send',
          'session_stop',
          'session_rename',
        }.contains(name);
}
