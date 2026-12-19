part of 'omp_session.dart';

extension _OmpContext on OmpSession {
  void _readNativeContext(OmpFrame state) {
    if (state['sessionId'] case final String id) {
      if (_nativeId != null && _nativeId != id) {
        throw StateError('Oh My Pi changed sessions.');
      }
      _nativeId = id;
    }
    if (state['contextUsage']
        case {'tokens': final num used, 'contextWindow': final num limit}
        when used >= 0 && limit > 0) {
      _used = used.toInt();
      _window = limit.toInt();
    }
    final sections = state['systemPrompt'];
    if (sections is List) {
      final combined = sections.whereType<String>().join('\n\n');
      _nativePrompt = runtime!
          .redact(combined)
          .replaceAll(endpoint.baseUrl, '[local channel]');
    }
  }

  Future<void> _syncAfterCompact() async {
    if (!_refreshUsage || runtime == null || _closed) return;
    final generation = _usageGeneration;
    final state = await _rpc('get_state');
    if (_closed || generation != _usageGeneration) return;
    _readNativeContext(state);
    _refreshUsage = false;
  }

  void _compacted(OmpFrame frame) {
    _system('status', {'status': null});
    final manual = frame['type'] == 'manual_compaction_end';
    if (frame['skipped'] == true ||
        frame['willRetry'] == true ||
        frame['aborted'] == true) {
      return;
    }
    final error = frame['errorMessage'] ?? frame['error'];
    if (error != null) {
      _turnError = _safe(error);
      return;
    }
    final result = frame['result'];
    if (result is! Map) return;
    final before = result['tokensBefore'];
    _usageGeneration++;
    _refreshUsage = true;
    // The last request still describes the uncompressed transcript. The
    // native count (or a newer live turn) wins over any late stats reply.
    _used = 0;
    _usage = const {};
    _system('compact_boundary', {
      'uuid': newUuid(),
      'compact_metadata': {
        'trigger': manual ? 'manual' : 'auto',
        if (before is int) 'pre_tokens': before,
        'context_window': _window ?? launch.autocompact ?? 200000,
      },
    });
  }

  Future<void> _manualCompact(String turn, String instructions) async {
    try {
      await _rpc('compact', {
        if (instructions.isNotEmpty) 'customInstructions': instructions,
      });
    } on Object catch (error) {
      if (turn != _turn || _closed || _stopping) return;
      final note = _safe(error);
      if (note.contains('Nothing to compact') ||
          note.contains('Already compacted')) {
        _system('informational', {
          'uuid': newUuid(),
          'level': 'notice',
          'content': note,
        });
      } else {
        _turnError = note;
      }
    } finally {
      if (turn == _turn && !_closed) {
        _promptDone = _settled = true;
        _settle();
      }
    }
  }
}
