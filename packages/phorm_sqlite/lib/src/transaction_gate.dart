import 'dart:async';
import 'dart:collection';

/// Keeps a transaction apart from everything that does not belong to it.
///
/// A connection has one transaction at a time, so a statement sent while
/// somebody else's is open becomes part of it — and is lost if that one rolls
/// back. Single statements pass the gate together; a transaction passes alone.
/// Whoever came first goes first.
class TransactionGate {
  final _waiting = Queue<({bool alone, Completer<void> turn})>();
  int _inside = 0;
  bool _closed = false;

  /// Runs [action] when no transaction is open or ahead in the queue.
  Future<T> together<T>(Future<T> Function() action) async {
    if (_closed || _waiting.isNotEmpty) {
      await _queue(alone: false);
    } else {
      _inside++;
    }
    try {
      return await action();
    } finally {
      _inside--;
      _admit();
    }
  }

  /// Runs [action] with nothing else inside.
  Future<T> alone<T>(Future<T> Function() action) async {
    if (_closed || _inside > 0 || _waiting.isNotEmpty) {
      await _queue(alone: true);
    } else {
      _closed = true;
    }
    try {
      return await action();
    } finally {
      _closed = false;
      _admit();
    }
  }

  Future<void> _queue({required bool alone}) {
    final turn = Completer<void>();
    _waiting.add((alone: alone, turn: turn));
    return turn.future;
  }

  void _admit() {
    while (_waiting.isNotEmpty && !_closed) {
      if (_waiting.first.alone) {
        if (_inside > 0) return;
        _closed = true;
      } else {
        _inside++;
      }
      _waiting.removeFirst().turn.complete();
    }
  }
}

/// An open transaction, or a savepoint inside one.
class TransactionScope {
  TransactionScope(this.parent);

  /// The transaction this one is nested in.
  final TransactionScope? parent;

  /// Set to false once it is committed or rolled back.
  bool isOpen = true;

  /// Keeps its nested transactions apart from each other and from its own
  /// statements.
  final gate = TransactionGate();

  /// How deep it is nested: 0 for the outermost.
  late final int depth = parent == null ? 0 : parent!.depth + 1;

  /// Whether this is [other] or is nested in it.
  bool isWithin(TransactionScope other) =>
      identical(this, other) || (parent?.isWithin(other) ?? false);
}
