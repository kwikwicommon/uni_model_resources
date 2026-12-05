import 'dart:developer' as developer;
import 'dart:io';

import 'package:uni_model_resources/src/offline_resource_models.dart';
import 'package:uni_model_resources/src/speech_model_manager.dart';

class SpeechResourceAdapter {
  SpeechResourceAdapter({SpeechModelManager? speechModelManager})
    : _speechModelManager = speechModelManager ?? SpeechModelManager();

  final SpeechModelManager _speechModelManager;

  Future<void> recoverInterruptedPublications() =>
      _speechModelManager.recoverInterruptedPublications();

  Future<OfflineResourceStatus> inspectResource(
    OfflineResourceManifest manifest,
  ) => inspectResourceWith(manifest, (status) async => status);

  Future<T> inspectResourceWith<T>(
    OfflineResourceManifest manifest,
    Future<T> Function(OfflineResourceStatus) operation,
  ) {
    return _speechModelManager.inspectResourceManifestWith(
      manifest,
      (status) => operation(_resourceStatus(manifest, status)),
    );
  }

  OfflineResourceStatus _resourceStatus(
    OfflineResourceManifest manifest,
    SpeechManagedModelStatus speechStatus,
  ) {
    final files = speechStatus.files
        .map(
          (fileStatus) => OfflineResourceFileStatus(
            file: _findFileManifest(manifest, fileStatus.file.path),
            path: fileStatus.path,
            exists: fileStatus.exists,
            sizeMatches: fileStatus.sizeMatches,
            hashMatches: fileStatus.hashMatches,
          ),
        )
        .toList(growable: false);

    return OfflineResourceStatus(
      manifest: manifest,
      directoryPath: speechStatus.directoryPath,
      files: files,
    );
  }

  /// Publishes the verified resource files and their full installed manifest.
  Future<void> installFromDirectory({
    required Directory sourceDirectory,
    required OfflineResourceManifest manifest,
  }) async {
    await _speechModelManager.importResourceDirectory(
      sourceDirectory: sourceDirectory,
      manifest: manifest,
      overwrite: true,
    );
    final speechManifest = _speechModelManager
        .speechManifestFromOfflineResource(manifest);
    try {
      await _speechModelManager.cleanupDeprecatedModels(speechManifest);
    } catch (error, stackTrace) {
      developer.log(
        'Could not clean up deprecated speech models for "${manifest.resourceId}".',
        name: 'uni_model_resources',
        level: 900,
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  OfflineResourceFileManifest _findFileManifest(
    OfflineResourceManifest manifest,
    String pathValue,
  ) {
    return manifest.files.firstWhere((file) => file.path == pathValue);
  }
}
