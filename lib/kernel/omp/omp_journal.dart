part of 'omp_session.dart';

/// Scope a native background process to the original call even if the
/// originating agent has retired, the user has moved on, or another
/// subagent reuses the same raw tool id.
class _OmpJob {
  _OmpJob(this.handle, this.owner, this.nativeId, this.call);
  final String handle;
  final String owner;
  final String nativeId;
  final _OmpCall call;
  final String task = 'omp-job-${newUuid()}';
  bool announced = false;
  OmpFrame? result;
  Timer? timer;
}

extension _OmpEvidence on OmpSession {
  void _journalNotice(String raw) {
    if (raw.length > 512 * 1024) return;
    final Object? event;
    try {
      event = jsonDecode(raw);
    } on FormatException {
      return;
    }
    if (event is! OmpFrame) return;
    if (event['type'] == 'terminal') {
      _terminalNotice(event);
      return;
    }
    final owner = event['actor'];
    final native = event['call'];
    final handle = event['handle'];
    if (owner is! String || native is! String || native.isEmpty) return;
    final status = event['status'];
    if (handle is String && status != 'running') {
      final job = _jobs[handle];
      if (job == null ||
          job.owner != owner ||
          job.nativeId != native ||
          event['tool'] != 'bash') {
        return;
      }
      job.result = event;
      if (job.announced) _completeJob(job);
      return;
    }
    final child = _agents[owner];
    if (owner != 'Main' && child == null) return;
    final call = _calls[_key(native, child)];
    if (call == null ||
        !call.approved ||
        call.raw != event['tool'] ||
        (!call.shell && !call.editing)) {
      return;
    }
    if (status == 'running') {
      if (!call.shell ||
          handle is! String ||
          handle.isEmpty ||
          handle.length > 100 ||
          _jobs.containsKey(handle) ||
          call.job != null) {
        return;
      }
      call.job = _jobs[handle] = _OmpJob(handle, owner, native, call);
    } else {
      call.evidence ??= event;
    }
  }

  void _nativeEvidence(_OmpCall call, OmpFrame? data, {bool failed = false}) {
    if (data == null) return;
    final changes = data['changes'];
    if ((changes is! List || changes.isEmpty) && data['partial'] != true) {
      return;
    }
    _system('open_bao_changes', {
      'kind': 'omp_journal',
      'tool_use_id': call.id,
      'parent_tool_use_id': ?call.parent,
      if (data['thread'] is String) 'threadId': data['thread'],
      if (data['nativeTurn'] is String) 'turnId': data['nativeTurn'],
      'partial': data['partial'] == true,
      'failed': failed || data['status'] != 'completed',
      'changes': changes is List ? changes : const [],
    });
  }

  void _announceJob(_OmpJob job) {
    if (job.announced) return;
    job.announced = true;
    _system('task_started', {
      'task_id': job.task,
      'tool_use_id': job.call.id,
      'parent_tool_use_id': ?job.call.parent,
      'task_type': 'local_bash',
      'is_backgrounded': true,
      'stoppable': true,
      'description': 'Oh My Pi · Shell',
    });
    if (job.result != null) _completeJob(job);
  }

  void _completeJob(_OmpJob job) {
    if (_jobs.remove(job.handle) == null) return;
    job.timer?.cancel();
    final state = switch (job.result?['status']) {
      'completed' => 'completed',
      'cancelled' => 'stopped',
      _ => 'failed',
    };
    _system('task_notification', {
      'task_id': job.task,
      'tool_use_id': job.call.id,
      'parent_tool_use_id': ?job.call.parent,
      'status': state,
    });
    _nativeEvidence(job.call, job.result, failed: state != 'completed');
  }

  void _finishJobs({required bool closing}) {
    for (final job in _jobs.values.toList()) {
      if (closing || job.result != null) {
        _completeJob(job);
      } else {
        // Native settlement can race the final journal flush. Do not leave
        // a stale job running forever if OMP did not confirm the outcome.
        job.timer ??= Timer(
          const Duration(seconds: 5),
          () => _completeJob(job),
        );
      }
    }
  }
}
