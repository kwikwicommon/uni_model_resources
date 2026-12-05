import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:uni_model_resources/src/resource_directory_publication.dart';
import 'package:uni_model_resources/uni_model_resources.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory support;
  late ModelManager manager;

  setUp(() async {
    final scratch = await Directory(
      p.absolute(p.join('.local', 'test')),
    ).create(recursive: true);
    root = await scratch.createTemp('resource-publication-');
    support = await Directory(p.join(root.path, 'support')).create();
    manager = ModelManager(
      applicationSupportDirectoryProvider: () async => support,
    );
  });

  tearDown(() => root.delete(recursive: true));

  for (final kind in [
    OfflineResourceKind.translation,
    OfflineResourceKind.speechAsr,
  ]) {
    group(kind.name, () {
      final old = _manifest(kind, '1', 'old');
      final replacement = _manifest(kind, '2', 'new');
      for (final interruption in [
        'before moving old',
        'after moving old',
        'after publishing',
      ]) {
        test('recovers $interruption on startup', () async {
          final fixture = await _interruptedPublication(support, old);
          switch (interruption) {
            case 'before moving old':
              await _writeInstalled(fixture.destination, old, 'old');
              await _writeInstalled(fixture.staging, replacement, 'new');
            case 'after moving old':
              await _writeInstalled(fixture.backup, old, 'old');
              await _writeInstalled(fixture.staging, replacement, 'new');
            case 'after publishing':
              await _writeInstalled(fixture.backup, old, 'old');
              await _writeInstalled(fixture.destination, replacement, 'new');
          }

          final published = interruption == 'after publishing';
          await manager.recoverInterruptedPublications();
          await manager.recoverInterruptedPublications();

          expect(
            await _contents(fixture.destination),
            published ? 'new' : 'old',
          );
          final status = await manager.inspectResource(
            published ? replacement : old,
          );
          expect(status.isInstalled, isTrue);
          expect(
            status.installedVersion,
            published ? replacement.version : old.version,
          );
          expect(await fixture.recordDirectory.exists(), isFalse);
          expect(await fixture.staging.exists(), isFalse);
          expect(await fixture.backup.exists(), isFalse);
        });
      }

      test('restores an owned backup on inspection even without staging', () async {
        final fixture = await _interruptedPublication(support, old);
        await _writeInstalled(fixture.backup, old, 'old');

        final status = await manager.inspectResource(old);

        expect(status.isInstalled, isTrue);
        expect(status.installedVersion, old.version);
        expect(await _contents(fixture.destination), 'old');
        expect(await fixture.recordDirectory.exists(), isFalse);
      });

      test('discards staging from an interrupted first import', () async {
        final fixture = await _interruptedPublication(
          support,
          replacement,
          hadDestination: false,
        );
        await _writeInstalled(fixture.staging, replacement, 'new');

        await manager.recoverInterruptedPublications();

        expect(await fixture.destination.exists(), isFalse);
        expect(await fixture.staging.exists(), isFalse);
        expect(await fixture.recordDirectory.exists(), isFalse);
        expect(manager.installJobs, isEmpty);
      });

      test(
        'preserves the record if both previous directory paths are missing',
        () async {
          final fixture = await _interruptedPublication(support, old);
          final source = Directory(p.join(root.path, 'source'));
          await _writeInstalled(source, replacement, 'new');

          await manager.recoverInterruptedPublications();
          await expectLater(
            manager.importDirectory(
              sourceDirectory: source,
              manifest: replacement,
            ),
            throwsA(isA<OfflineResourceServiceException>()),
          );

          expect(await fixture.recordDirectory.exists(), isTrue);
          expect(await fixture.destination.exists(), isFalse);
        },
      );
    });
  }

  test('ignores work directories without records and unsafe records', () async {
    final model = _manifest(OfflineResourceKind.translation, '1', 'old');
    final fixture = await _interruptedPublication(
      support,
      model,
      destinationOverride: 'offline_resources/translation/../../unmanaged',
    );
    final unrecorded = Directory(
      p.join(
        fixture.destination.parent.path,
        '.uni-model-publication-transaction-orphan.backup',
      ),
    );
    final legacy = Directory('${fixture.destination.path}.backup.301');
    await _writeInstalled(unrecorded, model, 'old');
    await _writeInstalled(legacy, model, 'old');
    await _writeInstalled(fixture.backup, model, 'old');

    await manager.recoverInterruptedPublications();

    expect(ModelManager.isPublicationWorkDirectory(unrecorded.path), isTrue);
    expect(ModelManager.isPublicationWorkDirectory(fixture.destination.path), isFalse);
    expect(await _contents(unrecorded), 'old');
    expect(await _contents(legacy), 'old');
    expect(await _contents(fixture.backup), 'old');
    expect(await fixture.destination.exists(), isFalse);
  });

  test('ignores a publication with a linked work directory', () async {
    final model = _manifest(OfflineResourceKind.translation, '1', 'old');
    final fixture = await _interruptedPublication(support, model);
    await _writeInstalled(fixture.backup, model, 'old');
    final foreign = Directory(p.join(root.path, 'foreign'));
    await _writeInstalled(foreign, model, 'foreign');
    final link = await Link(fixture.staging.path).create(foreign.path);

    await manager.recoverInterruptedPublications();

    expect(await link.exists(), isTrue);
    expect(await _contents(foreign), 'foreign');
    expect(await _contents(fixture.backup), 'old');
    expect(await fixture.recordDirectory.exists(), isTrue);
    expect(await fixture.destination.exists(), isFalse);
  }, skip: Platform.isWindows);

  test(
    'startup and the speech registry wait for an active publication',
    () async {
      final manifest = _manifest(OfflineResourceKind.speechAsr, '1', 'new');
      final destination = Directory(
        await manager.resolveResourceDirectoryPath(manifest),
      );
      final populated = Completer<Directory>();
      final allowSwitch = Completer<void>();
      final publisher = ResourceDirectoryPublication.speech;
      final registry = SherpaModelRegistry(
        applicationSupportDirectoryProvider: () async => support,
      );
      final publishing = publisher.run(() async {
        try {
          await publisher.replace(
            support: support,
            destination: destination,
            populate: (stage) async {
              await _writeInstalled(stage, manifest, 'new');
              populated.complete(stage);
              await allowSwitch.future;
            },
          );
        } catch (error, stackTrace) {
          if (!populated.isCompleted) {
            populated.completeError(error, stackTrace);
            return;
          }
          rethrow;
        }
      });
      final stage = await populated.future;
      var recovered = false;
      var inspected = false;
      final recovering = manager.recoverInterruptedPublications().then((_) {
        recovered = true;
      });
      final inspecting = registry.listInstalledSpeechResourceManifests().then(
        (manifests) {
          inspected = true;
          return manifests;
        },
      );

      try {
        await Future<void>.delayed(Duration.zero);
        expect(recovered, isFalse);
        expect(inspected, isFalse);
        expect(await stage.exists(), isTrue);
      } finally {
        allowSwitch.complete();
        await publishing;
      }
      await recovering;
      expect((await inspecting).single.resourceId, manifest.resourceId);
      expect(await _contents(destination), 'new');
      expect(await stage.exists(), isFalse);
    },
  );
}

OfflineResourceManifest _manifest(
  OfflineResourceKind kind,
  String version,
  String contents,
) {
  return OfflineResourceManifest(
    resourceId: 'test-model',
    kind: kind,
    title: 'Test model',
    version: version,
    directoryName: kind == OfflineResourceKind.translation
        ? 'nested/test-model'
        : 'test-model',
    languageCodes: const {'en'},
    files: [
      OfflineResourceFileManifest(
        path: 'model.bin',
        sizeBytes: contents.length,
        sha256: sha256.convert(utf8.encode(contents)).toString(),
      ),
    ],
  );
}

Future<void> _writeInstalled(
  Directory directory,
  OfflineResourceManifest manifest,
  String contents,
) async {
  await directory.create(recursive: true);
  await File(p.join(directory.path, 'model.bin')).writeAsString(contents);
  await File(
    p.join(directory.path, SpeechModelManager.metadataFileName),
  ).writeAsString(
    jsonEncode({
      'resourceId': manifest.resourceId,
      'kind': manifest.kind.name,
      'version': manifest.version,
      'manifest': manifest.toJson(),
    }),
  );
}

Future<String> _contents(Directory directory) =>
    File(p.join(directory.path, 'model.bin')).readAsString();

Future<_PublicationFixture> _interruptedPublication(
  Directory support,
  OfflineResourceManifest manifest, {
  bool hadDestination = true,
  String? destinationOverride,
}) async {
  final speech = manifest.kind == OfflineResourceKind.speechAsr;
  final scope = speech ? 'speech' : 'generic';
  final relative = speech
      ? 'sherpa_onnx/${manifest.directoryName}'
      : 'offline_resources/${manifest.kind.name}/${manifest.directoryName}';
  final destination = Directory(p.joinAll([support.path, ...relative.split('/')]));
  final records = await Directory(
    p.join(
      support.path,
      '.uni-model-publications',
      scope,
      'transaction-interrupted',
    ),
  ).create(recursive: true);
  await File(p.join(records.path, 'record.json')).writeAsString(jsonEncode({
    'schemaVersion': 1,
    'destination': destinationOverride ?? relative,
    'hadDestination': hadDestination,
  }));
  return _PublicationFixture(
    destination: destination,
    recordDirectory: records,
    staging: Directory(
      p.join(
        destination.parent.path,
        '.uni-model-publication-transaction-interrupted.staging',
      ),
    ),
    backup: Directory(
      p.join(
        destination.parent.path,
        '.uni-model-publication-transaction-interrupted.backup',
      ),
    ),
  );
}

class _PublicationFixture {
  const _PublicationFixture({
    required this.destination,
    required this.recordDirectory,
    required this.staging,
    required this.backup,
  });

  final Directory destination;
  final Directory recordDirectory;
  final Directory staging;
  final Directory backup;
}
