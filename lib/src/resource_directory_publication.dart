import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:path/path.dart' as p;

class ResourceDirectoryPublication {
  ResourceDirectoryPublication._(this._scope, this._resourceRoots);

  static final generic = ResourceDirectoryPublication._('generic', const [
    ['offline_resources', 'translation'],
    ['offline_resources', 'ocr'],
  ]);
  static final speech = ResourceDirectoryPublication._('speech', const [
    ['sherpa_onnx'],
  ]);

  static const _recordRoot = '.uni-model-publications';
  static const _workPrefix = '.uni-model-publication-';
  static const _recordFileName = 'record.json';
  static final _transactionName = RegExp(r'^transaction-[a-zA-Z0-9_-]+$');

  final String _scope;
  final List<List<String>> _resourceRoots;
  Future<void> _tail = Future<void>.value();

  static bool isWorkDirectory(String path) =>
      p.basename(path).toLowerCase().startsWith(_workPrefix);

  Future<T> run<T>(Future<T> Function() operation) {
    final next = _tail.then((_) => operation());
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  // Call under run() so a live transaction is never mistaken for an orphan.
  Future<void> recover(
    Directory support, {
    Directory? destination,
    bool requireRecovery = false,
  }) async {
    final root = await _realDirectoryPath(support, [_recordRoot, _scope]);
    if (root == null) return;
    await for (final entry in root.list(followLinks: false)) {
      if (entry is! Directory ||
          !_transactionName.hasMatch(p.basename(entry.path))) {
        continue;
      }
      try {
        final publication = await _readPublication(support, entry);
        if (publication == null ||
            (destination != null &&
                !p.equals(publication.destination.path, destination.path))) {
          continue;
        }
        final recovered = await _recover(publication);
        if (!recovered && requireRecovery) {
          throw FileSystemException(
            'The offline resource publication paths conflict.',
            publication.destination.path,
          );
        }
      } on FileSystemException catch (error, stackTrace) {
        _logRecoveryError(error, stackTrace);
        if (requireRecovery) rethrow;
      }
    }
  }

  // All three directory paths share a parent, so each rename is atomic.
  Future<void> replace({
    required Directory support,
    required Directory destination,
    required Future<void> Function(Directory) populate,
  }) async {
    final parts = p.split(p.relative(destination.path, from: support.path));
    if (!_isManagedDestination(parts)) {
      throw FileSystemException(
        'Invalid offline resource publication path.',
        destination.path,
      );
    }

    await recover(support, destination: destination, requireRecovery: true);
    final parentParts = parts.take(parts.length - 1);
    final parent = await _realDirectoryPath(support, parentParts, create: true);
    if (parent == null) {
      throw FileSystemException(
        'The offline resource parent is not a directory.',
        destination.parent.path,
      );
    }
    final destinationType = await _type(destination.path);
    if (!_isDirectoryOrMissing(destinationType)) {
      throw FileSystemException(
        'The offline resource destination is not a directory.',
        destination.path,
      );
    }

    final root = await _realDirectoryPath(
      support,
      [_recordRoot, _scope],
      create: true,
    );
    if (root == null) {
      throw const FileSystemException(
        'Invalid offline resource publication record root.',
      );
    }
    final recordDirectory = await root.createTemp('transaction-');
    final publication = _Publication(
      recordDirectory: recordDirectory,
      destination: destination,
      hadDestination: destinationType == FileSystemEntityType.directory,
    );
    if (await _type(publication.staging.path) != FileSystemEntityType.notFound ||
        await _type(publication.backup.path) != FileSystemEntityType.notFound) {
      await recordDirectory.delete();
      throw FileSystemException(
        'Offline resource publication work paths already exist.',
        destination.path,
      );
    }

    final pending = File(p.join(recordDirectory.path, 'record.writing'));
    await pending.writeAsString(
      jsonEncode({
        'schemaVersion': 1,
        'destination': parts.join('/'),
        'hadDestination': publication.hadDestination,
      }),
      flush: true,
    );
    await pending.rename(publication.record.path);

    try {
      await publication.staging.create();
      await populate(publication.staging);
      if (await _type(destination.path) != destinationType) {
        throw FileSystemException(
          'The offline resource destination changed during preparation.',
          destination.path,
        );
      }
      if (publication.hadDestination) {
        await destination.rename(publication.backup.path);
      }
      await publication.staging.rename(destination.path);
    } finally {
      try {
        await _recover(publication);
      } on FileSystemException catch (error, stackTrace) {
        _logRecoveryError(error, stackTrace);
      }
    }
  }

  Future<_Publication?> _readPublication(
    Directory support,
    Directory recordDirectory,
  ) async {
    final record = File(p.join(recordDirectory.path, _recordFileName));
    if (await _type(record.path) != FileSystemEntityType.file) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(await record.readAsString());
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, dynamic> || decoded['schemaVersion'] != 1) {
      return null;
    }
    final relativePath = decoded['destination'];
    final hadDestination = decoded['hadDestination'];
    if (relativePath is! String || hadDestination is! bool) return null;
    final parts = relativePath.split('/');
    if (!_isManagedDestination(parts)) return null;
    if (await _realDirectoryPath(support, parts.take(parts.length - 1)) == null) {
      return null;
    }
    return _Publication(
      recordDirectory: recordDirectory,
      destination: Directory(p.joinAll([support.path, ...parts])),
      hadDestination: hadDestination,
    );
  }

  Future<bool> _recover(_Publication publication) async {
    final destinationType = await _type(publication.destination.path);
    final stagingType = await _type(publication.staging.path);
    final backupType = await _type(publication.backup.path);
    if (!_isDirectoryOrMissing(destinationType) ||
        !_isDirectoryOrMissing(stagingType) ||
        !_isDirectoryOrMissing(backupType)) {
      return false;
    }
    final hasDestination = destinationType == FileSystemEntityType.directory;
    final hasStaging = stagingType == FileSystemEntityType.directory;
    final hasBackup = backupType == FileSystemEntityType.directory;

    if (hasBackup && !publication.hadDestination) return false;
    if (publication.hadDestination && !hasDestination) {
      if (!hasBackup) return false;
      // Restore first so another interruption during cleanup is recoverable.
      await publication.backup.rename(publication.destination.path);
    } else if (hasBackup) {
      if (hasStaging) return false;
      // Publication consumed staging in the destination rename.
      await publication.backup.delete(recursive: true);
    }
    if (hasStaging) {
      await publication.staging.delete(recursive: true);
    }
    await publication.record.delete();
    await publication.recordDirectory.delete();
    return true;
  }

  bool _isManagedDestination(List<String> parts) {
    if (!parts.every(_isSafeDirectoryName)) return false;
    return _resourceRoots.any(
      (root) =>
          parts.length > root.length &&
          p.equals(p.joinAll(root), p.joinAll(parts.take(root.length))),
    );
  }

  static bool _isSafeDirectoryName(String part) =>
      part.isNotEmpty &&
      part != '.' &&
      part != '..' &&
      !part.contains(RegExp(r'[\\\x00]')) &&
      (!Platform.isWindows ||
          (!part.contains(':') && !part.endsWith('.') && !part.endsWith(' '))) &&
      !isWorkDirectory(part);

  static Future<Directory?> _realDirectoryPath(
    Directory support,
    Iterable<String> parts, {
    bool create = false,
  }) async {
    var directory = support;
    var type = await _type(directory.path);
    if (type == FileSystemEntityType.notFound && create) {
      await directory.create(recursive: true);
    } else if (type != FileSystemEntityType.directory) {
      return null;
    }
    for (final part in parts) {
      directory = Directory(p.join(directory.path, part));
      type = await _type(directory.path);
      if (type == FileSystemEntityType.notFound && create) {
        await directory.create();
      } else if (type != FileSystemEntityType.directory) {
        return null;
      }
    }
    return directory;
  }

  static bool _isDirectoryOrMissing(FileSystemEntityType type) =>
      type == FileSystemEntityType.directory ||
      type == FileSystemEntityType.notFound;

  static Future<FileSystemEntityType> _type(String path) =>
      FileSystemEntity.type(path, followLinks: false);

  static void _logRecoveryError(FileSystemException error, StackTrace stack) {
    developer.log(
      'Could not finish offline resource publication recovery.',
      name: 'uni_model_resources',
      level: 900,
      error: error,
      stackTrace: stack,
    );
  }
}

class _Publication {
  _Publication({
    required this.recordDirectory,
    required this.destination,
    required this.hadDestination,
  });

  final Directory recordDirectory;
  final Directory destination;
  final bool hadDestination;

  File get record => File(
    p.join(recordDirectory.path, ResourceDirectoryPublication._recordFileName),
  );
  Directory get staging => _workDirectory('staging');
  Directory get backup => _workDirectory('backup');

  Directory _workDirectory(String suffix) => Directory(
    p.join(
      destination.parent.path,
      '${ResourceDirectoryPublication._workPrefix}'
      '${p.basename(recordDirectory.path)}.$suffix',
    ),
  );
}
