import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:transmiti2/core/db/app_database.dart';
import 'package:transmiti2/features/testing/application/recording_diagnostic_service.dart';
import 'package:transmiti2/features/testing/domain/recording_diagnostic.dart';

/// Pruebas del diagnóstico de grabaciones G5 (solo lectura).
/// Todo ocurre en directorios temporales y una BD de prueba: nunca se usan
/// ni se modifican grabaciones reales.
void main() {
  sqfliteFfiInit();

  late Directory root;
  late Directory recordingsDir;
  Database? db;

  const nowMs = 100000;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('transmiti2_g5_');
    recordingsDir = Directory(p.join(root.path, 'recordings'));
    await recordingsDir.create(recursive: true);
  });

  tearDown(() async {
    await db?.close();
    db = null;
    await root.delete(recursive: true);
  });

  Future<void> writeBytes(String name, int size) async {
    await File(p.join(recordingsDir.path, name))
        .writeAsBytes(List<int>.filled(size, 7));
  }

  Map<String, Object?> segmentEntry(
    String id,
    int index, {
    String status = 'ready',
    int? durationMs = 30000,
    int? sizeBytes = 500,
    bool staging = false,
  }) {
    final base = '${id}_seg${index.toString().padLeft(3, '0')}';
    return <String, Object?>{
      'index': index,
      'fileName': staging ? '$base.tmp.mp4' : '$base.mp4',
      'status': status,
      'durationMs': durationMs,
      'sizeBytes': sizeBytes,
    };
  }

  Future<void> writeSidecar(String id, Map<String, Object?> extra) async {
    final map = <String, Object?>{
      'recordingId': id,
      'matchId': null,
      'width': 1280,
      'height': 720,
      'fps': 30,
      'bitrateBps': 2500000,
      'rotationDegrees': 0,
      'encoderName': 'test-encoder',
      'profile': 'baseline',
      'bitrateMode': 'cbr',
      'audioEnabled': true,
      'audioSampleRate': 48000,
      'audioChannels': 1,
      'audioEncoderName': 'test-aac',
      ...extra,
    };
    await File(p.join(recordingsDir.path, '$id.json'))
        .writeAsString(jsonEncode(map));
  }

  Map<String, Object?> mergedExtra({
    String mergedStatus = 'ready',
    int mergedSizeBytes = 1000,
    int mergedDurationMs = 60000,
    required List<Map<String, Object?>> segments,
    List<int> mergedSegments = const <int>[0],
    List<int> skippedSegments = const <int>[],
  }) {
    return <String, Object?>{
      'mergedAtMs': 5000,
      'mergedDurationMs': mergedDurationMs,
      'mergedSizeBytes': mergedSizeBytes,
      'mergedStatus': mergedStatus,
      'mergedReason': null,
      'mergedSegments': mergedSegments,
      'skippedSegments': skippedSegments,
      'audioGapSegments': <int>[],
      'segments': segments,
    };
  }

  DiagnosticRow row(
    String id, {
    String status = 'ready',
    int? durationMs = 60000,
    int? sizeBytes = 1000,
    String? filePath,
    int createdAtMs = 1000,
    int updatedAtMs = 2000,
  }) {
    return DiagnosticRow(
      id: 1,
      matchId: null,
      streamSessionId: null,
      filePath: filePath ?? p.join(recordingsDir.path, '${id}_final.mp4'),
      fileName: '${id}_final.mp4',
      resolution: '720p',
      fps: 30,
      videoBitrateBps: 2500000,
      durationMs: durationMs,
      sizeBytes: sizeBytes,
      status: status,
      createdAtMs: createdAtMs,
      updatedAtMs: updatedAtMs,
    );
  }

  RecordingDiagnosticService service(
    List<DiagnosticRow> rows, {
    DiagnosticDirLister? listDir,
    DiagnosticFileStat? statFile,
    DiagnosticTextReader? readTextFile,
  }) {
    return RecordingDiagnosticService(
      readRows: () async => rows,
      recordingsDirPath: recordingsDir.path,
      listDir: listDir,
      statFile: statFile,
      readTextFile: readTextFile,
      nowMs: () => nowMs,
    );
  }

  test('MP4 existente con tamaño correcto: CONSISTENTE', () async {
    const id = 'rec_20261121_120000_ab12';
    await writeBytes('${id}_final.mp4', 1000);
    await writeBytes('${id}_seg000.mp4', 900);
    await writeSidecar(
      id,
      mergedExtra(segments: [
        segmentEntry(id, 0, durationMs: 60000, sizeBytes: 900),
      ]),
    );

    final report = await service([row(id)]).run();

    expect(report.globalError, isNull);
    expect(report.results, hasLength(1));
    final result = report.results.single;
    expect(result.classification, RecordingConsistency.consistente);
    expect(result.finalPresent, isTrue);
    expect(result.physicalSizeBytes, 1000);
    expect(result.segmentFileNames, ['${id}_seg000.mp4']);
    expect(result.sidecarPresent, isTrue);
  });

  test('MP4 ausente con fusión registrada: ARCHIVO_AUSENTE', () async {
    const id = 'rec_20261121_120100_ab12';
    await writeBytes('${id}_seg000.mp4', 900);
    await writeSidecar(
      id,
      mergedExtra(segments: [
        segmentEntry(id, 0, durationMs: 60000, sizeBytes: 900),
      ]),
    );

    final report = await service([row(id)]).run();

    final result = report.results.single;
    expect(result.classification, RecordingConsistency.archivoAusente);
    expect(result.finalPresent, isFalse);
    expect(
      result.findings.any((f) => f.message.contains('fusión exitosa')),
      isTrue,
    );
  });

  test('tamaño físico distinto del registrado: TAMAÑO_DIFERENTE', () async {
    const id = 'rec_20261121_120200_ab12';
    await writeBytes('${id}_final.mp4', 999);
    await writeBytes('${id}_seg000.mp4', 900);
    await writeSidecar(
      id,
      mergedExtra(segments: [
        segmentEntry(id, 0, durationMs: 60000, sizeBytes: 900),
      ]),
    );

    final report = await service([row(id)]).run();

    expect(
      report.results.single.classification,
      RecordingConsistency.tamanoDiferente,
    );
  });

  test('segmentos legacy sin final con sumas exactas: CONSISTENTE',
      () async {
    const id = 'rec_20261121_120300_ab12';
    await writeBytes('${id}_seg000.mp4', 600);
    await writeBytes('${id}_seg001.mp4', 400);
    // Sidecar anterior a la fusión: sin claves merged*.
    await writeSidecar(id, <String, Object?>{
      'segments': [
        segmentEntry(id, 0, durationMs: 30000, sizeBytes: 600),
        segmentEntry(id, 1, durationMs: 30000, sizeBytes: 400),
      ],
    });

    final report = await service([row(id)]).run();

    final result = report.results.single;
    expect(result.classification, RecordingConsistency.consistente);
    expect(result.physicalSizeBytes, 1000);
    expect(result.physicalSizeLabel, contains('utilizables'));
    expect(
      result.findings.any((f) => f.message.contains('anterior a la fusión')),
      isTrue,
    );
  });

  test('segmento listado en el sidecar ausente en disco: '
      'SEGMENTOS_INCOMPLETOS', () async {
    const id = 'rec_20261121_120400_ab12';
    await writeBytes('${id}_seg000.mp4', 600);
    await writeSidecar(id, <String, Object?>{
      'segments': [
        segmentEntry(id, 0, durationMs: 30000, sizeBytes: 600),
        segmentEntry(id, 1, durationMs: 30000, sizeBytes: 400),
      ],
    });

    final report = await service([row(id)]).run();

    expect(
      report.results.single.classification,
      RecordingConsistency.segmentosIncompletos,
    );
  });

  test('sidecar ausente habiendo final: METADATOS_INCONSISTENTES', () async {
    const id = 'rec_20261121_120500_ab12';
    await writeBytes('${id}_final.mp4', 1000);

    final report = await service([row(id)]).run();

    final result = report.results.single;
    expect(
      result.classification,
      RecordingConsistency.metadatosInconsistentes,
    );
    expect(result.sidecarPresent, isFalse);
  });

  test('sidecar con JSON corrupto: METADATOS_INCONSISTENTES', () async {
    const id = 'rec_20261121_120600_ab12';
    await writeBytes('${id}_final.mp4', 1000);
    await File(p.join(recordingsDir.path, '$id.json'))
        .writeAsString('{esto no es json');

    final report = await service([row(id)]).run();

    final result = report.results.single;
    expect(
      result.classification,
      RecordingConsistency.metadatosInconsistentes,
    );
    expect(result.sidecarPresent, isTrue);
    expect(result.sidecarParseable, isFalse);
  });

  test('registro SQLite sin archivo: ARCHIVO_AUSENTE (SELECT real)',
      () async {
    const id = 'rec_20261121_120700_ab12';
    final opened = await AppDatabase.open(
      path: p.join(root.path, 'test.db'),
      factory: databaseFactoryFfi,
      targetVersion: AppDatabase.version,
    );
    db = opened;
    await opened.insert('recordings', <String, Object?>{
      'file_path': p.join(recordingsDir.path, '${id}_final.mp4'),
      'file_name': '${id}_final.mp4',
      'duration_ms': 60000,
      'size_bytes': 1000,
      'status': 'ready',
      'created_at_ms': 1000,
      'updated_at_ms': 2000,
    });

    final diagnostic = RecordingDiagnosticService(
      readRows: RecordingDiagnosticReader(opened).readAll,
      recordingsDirPath: recordingsDir.path,
      nowMs: () => nowMs,
    );
    final report = await diagnostic.run();

    expect(report.globalError, isNull);
    final result = report.results.single;
    expect(result.recordingId, id);
    expect(result.classification, RecordingConsistency.archivoAusente);
    expect(result.row.streamSessionId, isNull);
  });

  test('nombres inesperados y huérfanos se listan sin romper el informe',
      () async {
    const id = 'rec_20261121_120800_ab12';
    await writeBytes('${id}_final.mp4', 1000);
    await writeBytes('${id}_seg000.mp4', 900);
    await writeSidecar(
      id,
      mergedExtra(segments: [
        segmentEntry(id, 0, durationMs: 60000, sizeBytes: 900),
      ]),
    );
    await writeBytes('notas.txt', 10);
    await writeBytes('foto.jpg', 20);
    await Directory(p.join(recordingsDir.path, 'carpeta')).create();
    await writeBytes('rec_20261120_090000_zz99_seg000.mp4', 123);
    await writeBytes('.write-test-1234.tmp', 0);

    final report = await service([row(id)]).run();

    expect(
      report.results.single.classification,
      RecordingConsistency.consistente,
    );
    expect(
      report.unexpectedFiles.map((f) => f.name),
      containsAll(<String>['notas.txt', 'foto.jpg', 'carpeta']),
    );
    expect(report.orphanGroups, hasLength(1));
    expect(
      report.orphanGroups.single.recordingId,
      'rec_20261120_090000_zz99',
    );
    expect(report.transientFiles.map((f) => f.name),
        ['.write-test-1234.tmp']);
  });

  test('error al listar la carpeta: NO_VERIFICABLE', () async {
    const id = 'rec_20261121_120900_ab12';
    final report = await service(
      [row(id)],
      listDir: (_) async => throw const FileSystemException('sin permiso'),
    ).run();

    expect(report.inventoryError, isNotNull);
    expect(
      report.results.single.classification,
      RecordingConsistency.noVerificable,
    );
  });

  test('error al leer el sidecar: NO_VERIFICABLE', () async {
    const id = 'rec_20261121_121000_ab12';
    await writeBytes('${id}_final.mp4', 1000);
    await writeSidecar(
      id,
      mergedExtra(segments: [
        segmentEntry(id, 0, durationMs: 60000, sizeBytes: 900),
      ]),
    );

    final report = await service(
      [row(id)],
      readTextFile: (_) async =>
          throw const FileSystemException('sin permiso'),
    ).run();

    expect(
      report.results.single.classification,
      RecordingConsistency.noVerificable,
    );
  });

  test('base de datos no disponible: error global sin resultados', () async {
    final diagnostic = RecordingDiagnosticService(
      readRows: () async => throw StateError('BD cerrada'),
      recordingsDirPath: recordingsDir.path,
      nowMs: () => nowMs,
    );

    final report = await diagnostic.run();

    expect(report.globalError, isNotNull);
    expect(report.results, isEmpty);
  });

  test('lector sobre BD cerrada: error global sin resultados', () async {
    final opened = await AppDatabase.open(
      path: p.join(root.path, 'test.db'),
      factory: databaseFactoryFfi,
      targetVersion: AppDatabase.version,
    );
    await opened.close();

    final diagnostic = RecordingDiagnosticService(
      readRows: RecordingDiagnosticReader(opened).readAll,
      recordingsDirPath: recordingsDir.path,
      nowMs: () => nowMs,
    );
    final report = await diagnostic.run();

    expect(report.globalError, isNotNull);
    expect(report.results, isEmpty);
  });

  test('el diagnóstico no modifica archivos ni SQLite', () async {
    const id = 'rec_20261121_121100_ab12';
    await writeBytes('${id}_seg000.mp4', 600);
    await writeBytes('${id}_seg001.mp4', 400);
    await writeSidecar(id, <String, Object?>{
      'segments': [
        segmentEntry(id, 0, durationMs: 30000, sizeBytes: 600),
        segmentEntry(id, 1, durationMs: 30000, sizeBytes: 400),
      ],
    });
    final opened = await AppDatabase.open(
      path: p.join(root.path, 'test.db'),
      factory: databaseFactoryFfi,
      targetVersion: AppDatabase.version,
    );
    db = opened;
    await opened.insert('recordings', <String, Object?>{
      'file_path': p.join(recordingsDir.path, '${id}_final.mp4'),
      'file_name': '${id}_final.mp4',
      'duration_ms': 60000,
      'size_bytes': 1000,
      'status': 'ready',
      'created_at_ms': 1000,
      'updated_at_ms': 2000,
    });

    Future<Map<String, List<int>>> snapshotFiles() async {
      final snapshot = <String, List<int>>{};
      await for (final entity
          in recordingsDir.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          snapshot[p.relative(entity.path, from: recordingsDir.path)] =
              await entity.readAsBytes();
        }
      }
      return snapshot;
    }

    final filesBefore = await snapshotFiles();
    final rowsBefore = await opened.query('recordings');

    final diagnostic = RecordingDiagnosticService(
      readRows: RecordingDiagnosticReader(opened).readAll,
      recordingsDirPath: recordingsDir.path,
      nowMs: () => nowMs,
    );
    final report = await diagnostic.run();
    expect(report.results, hasLength(1));

    final filesAfter = await snapshotFiles();
    final rowsAfter = await opened.query('recordings');
    expect(filesAfter.keys.toSet(), filesBefore.keys.toSet());
    for (final name in filesBefore.keys) {
      expect(filesAfter[name], filesBefore[name], reason: name);
    }
    expect(rowsAfter, rowsBefore);
  });

  test('forma de la grabación de referencia sin evidencia de fusión: '
      'CONSISTENTE con nota', () async {
    // Sintético con la forma de rec_20261123_220142_eb9f: fila ready con
    // duración/tamaño, sin final, segmentos completos y claves merged*
    // presentes pero nulas. No son datos reales.
    const id = 'rec_20261123_220142_eb9f';
    await writeBytes('${id}_seg000.mp4', 20000);
    await writeBytes('${id}_seg001.mp4', 20000);
    await writeBytes('${id}_seg002.mp4', 8129);
    await writeSidecar(id, <String, Object?>{
      'mergedAtMs': null,
      'mergedDurationMs': null,
      'mergedSizeBytes': null,
      'mergedStatus': null,
      'mergedReason': null,
      'mergedSegments': <int>[],
      'skippedSegments': <int>[],
      'audioGapSegments': <int>[],
      'segments': [
        segmentEntry(id, 0, durationMs: 60000, sizeBytes: 20000),
        segmentEntry(id, 1, durationMs: 60000, sizeBytes: 20000),
        segmentEntry(id, 2, durationMs: 24043, sizeBytes: 8129),
      ],
    });

    final report = await service([
      row(id, durationMs: 144043, sizeBytes: 48129),
    ]).run();

    final result = report.results.single;
    expect(result.classification, RecordingConsistency.consistente);
    expect(result.physicalSizeBytes, 48129);
    expect(
      result.findings.any((f) => f.message.contains('sin evidencia')),
      isTrue,
    );
  });

  test('misma forma pero con fusión registrada: ARCHIVO_AUSENTE', () async {
    const id = 'rec_20261123_220142_eb9f';
    await writeBytes('${id}_seg000.mp4', 20000);
    await writeBytes('${id}_seg001.mp4', 20000);
    await writeBytes('${id}_seg002.mp4', 8129);
    await writeSidecar(
      id,
      mergedExtra(
        mergedSizeBytes: 48129,
        mergedDurationMs: 144043,
        mergedSegments: const <int>[0, 1, 2],
        segments: [
          segmentEntry(id, 0, durationMs: 60000, sizeBytes: 20000),
          segmentEntry(id, 1, durationMs: 60000, sizeBytes: 20000),
          segmentEntry(id, 2, durationMs: 24043, sizeBytes: 8129),
        ],
      ),
    );

    final report = await service([
      row(id, durationMs: 144043, sizeBytes: 48129),
    ]).run();

    expect(
      report.results.single.classification,
      RecordingConsistency.archivoAusente,
    );
  });

  test('deleted sin archivos: CONSISTENTE; con archivos: '
      'METADATOS_INCONSISTENTES', () async {
    const goneId = 'rec_20261121_121200_ab12';
    const keptId = 'rec_20261121_121300_ab12';
    await writeBytes('${keptId}_seg000.mp4', 500);

    final report = await service([
      row(goneId, status: 'deleted'),
      row(keptId, status: 'deleted'),
    ]).run();

    final byId = {
      for (final r in report.results) r.recordingId: r.classification,
    };
    expect(byId[goneId], RecordingConsistency.consistente);
    expect(byId[keptId], RecordingConsistency.metadatosInconsistentes);
  });

  test('finalizing con staging: CONSISTENTE; ready solo con staging: '
      'SEGMENTOS_INCOMPLETOS', () async {
    const mergingId = 'rec_20261121_121400_ab12';
    const stagingOnlyId = 'rec_20261121_121500_ab12';
    await writeBytes('${mergingId}_seg000.mp4', 900);
    await writeBytes('${mergingId}_final.tmp.mp4', 950);
    await writeSidecar(mergingId, <String, Object?>{
      'mergedAtMs': null,
      'mergedDurationMs': null,
      'mergedSizeBytes': null,
      'mergedStatus': null,
      'mergedReason': null,
      'mergedSegments': <int>[],
      'skippedSegments': <int>[],
      'audioGapSegments': <int>[],
      'segments': [
        segmentEntry(mergingId, 0, durationMs: 60000, sizeBytes: 900),
      ],
    });
    await writeBytes('${stagingOnlyId}_seg000.tmp.mp4', 500);
    await writeSidecar(stagingOnlyId, <String, Object?>{
      'segments': [
        segmentEntry(stagingOnlyId, 0,
            status: 'pending', durationMs: null, sizeBytes: null,
            staging: true),
      ],
    });

    final report = await service([
      row(mergingId, status: 'finalizing'),
      row(stagingOnlyId),
    ]).run();

    final byId = {
      for (final r in report.results) r.recordingId: r.classification,
    };
    expect(byId[mergingId], RecordingConsistency.consistente);
    expect(byId[stagingOnlyId], RecordingConsistency.segmentosIncompletos);
  });

  test('fusión partial con fila ready: CONSISTENTE con nota', () async {
    const id = 'rec_20261121_121600_ab12';
    await writeBytes('${id}_final.mp4', 1000);
    await writeBytes('${id}_seg000.mp4', 900);
    await writeBytes('${id}_seg001.mp4', 100);
    await writeSidecar(
      id,
      mergedExtra(
        mergedStatus: 'partial',
        segments: [
          segmentEntry(id, 0, durationMs: 60000, sizeBytes: 900),
          segmentEntry(id, 1,
              status: 'corrupt', durationMs: 0, sizeBytes: 100),
        ],
        skippedSegments: const <int>[1],
      ),
    );

    final report = await service([row(id)]).run();

    final result = report.results.single;
    // El segmento corrupt certificado sí es un hallazgo de segmentos; la
    // fusión partial en sí no degrada la clasificación.
    expect(
      result.classification,
      RecordingConsistency.segmentosIncompletos,
    );
    expect(
      result.findings.any((f) => f.message.contains('colapso por diseño')),
      isTrue,
    );
  });

  test('final presente sin registro de fusión: METADATOS_INCONSISTENTES',
      () async {
    const id = 'rec_20261121_121700_ab12';
    await writeBytes('${id}_final.mp4', 1000);
    await writeBytes('${id}_seg000.mp4', 900);
    await writeSidecar(id, <String, Object?>{
      'segments': [
        segmentEntry(id, 0, durationMs: 60000, sizeBytes: 900),
      ],
    });

    final report = await service([row(id)]).run();

    expect(
      report.results.single.classification,
      RecordingConsistency.metadatosInconsistentes,
    );
  });

  test('ruta registrada legacy con final en la canónica: CONSISTENTE',
      () async {
    const id = 'rec_20261121_121800_ab12';
    await writeBytes('${id}_final.mp4', 1000);
    await writeBytes('${id}_seg000.mp4', 900);
    await writeSidecar(
      id,
      mergedExtra(segments: [
        segmentEntry(id, 0, durationMs: 60000, sizeBytes: 900),
      ]),
    );
    final legacyPath =
        p.join(root.path, 'app_flutter', 'recordings', '${id}_final.mp4');

    final report = await service([row(id, filePath: legacyPath)]).run();

    final result = report.results.single;
    expect(result.classification, RecordingConsistency.consistente);
    expect(result.finalInCanonicalDir, isTrue);
    expect(result.finalAtRegisteredPath, isFalse);
  });

  test('final solo en la ruta registrada legacy: '
      'METADATOS_INCONSISTENTES', () async {
    const id = 'rec_20261121_121900_ab12';
    final legacyDir = Directory(p.join(root.path, 'app_flutter', 'recordings'));
    await legacyDir.create(recursive: true);
    await File(p.join(legacyDir.path, '${id}_final.mp4'))
        .writeAsBytes(List<int>.filled(1000, 7));
    await writeBytes('${id}_seg000.mp4', 900);
    await writeSidecar(
      id,
      mergedExtra(segments: [
        segmentEntry(id, 0, durationMs: 60000, sizeBytes: 900),
      ]),
    );

    final report = await service([
      row(id, filePath: p.join(legacyDir.path, '${id}_final.mp4')),
    ]).run();

    final result = report.results.single;
    expect(
      result.classification,
      RecordingConsistency.metadatosInconsistentes,
    );
    expect(result.finalPresent, isTrue);
    expect(result.finalInCanonicalDir, isFalse);
  });

  test('corrupt con restos parciales: CONSISTENTE con nota', () async {
    const id = 'rec_20261121_122000_ab12';
    await writeBytes('${id}_seg000.mp4', 500);
    await writeSidecar(id, <String, Object?>{
      'mergedAtMs': 5000,
      'mergedDurationMs': null,
      'mergedSizeBytes': null,
      'mergedStatus': 'failed',
      'mergedReason': 'sin_segmentos_utilizables',
      'mergedSegments': <int>[],
      'skippedSegments': <int>[],
      'audioGapSegments': <int>[],
      'segments': [
        segmentEntry(id, 0,
            status: 'partial', durationMs: 30000, sizeBytes: 500),
      ],
    });

    final report = await service([
      row(id, status: 'corrupt', durationMs: 30000, sizeBytes: 500),
    ]).run();

    expect(
      report.results.single.classification,
      RecordingConsistency.consistente,
    );
  });

  test('parseSidecarJson distingue clave ausente de clave nula', () {
    final legacy = parseSidecarJson('{"recordingId":"rec_x","segments":[]}');
    expect(legacy.parseable, isTrue);
    expect(legacy.hasMergedKeys, isFalse);
    expect(legacy.mergedStatus, isNull);

    final postMerge = parseSidecarJson(
        '{"recordingId":"rec_x","mergedStatus":null,"segments":[]}');
    expect(postMerge.parseable, isTrue);
    expect(postMerge.hasMergedKeys, isTrue);
    expect(postMerge.mergedStatus, isNull);

    final broken = parseSidecarJson('{roto');
    expect(broken.present, isTrue);
    expect(broken.parseable, isFalse);
  });

  test('parseDiagnosticFileName reconoce los formatos del motor', () {
    expect(
      parseDiagnosticFileName('rec_a_seg003.mp4').kind,
      DiagnosticFileKind.segment,
    );
    expect(
      parseDiagnosticFileName('rec_a_seg003.tmp.mp4').kind,
      DiagnosticFileKind.segmentStaging,
    );
    expect(
      parseDiagnosticFileName('rec_a_final.mp4').kind,
      DiagnosticFileKind.finalFile,
    );
    expect(
      parseDiagnosticFileName('rec_a_final.tmp.mp4').kind,
      DiagnosticFileKind.finalStaging,
    );
    expect(
      parseDiagnosticFileName('rec_a.json').kind,
      DiagnosticFileKind.sidecar,
    );
    expect(
      parseDiagnosticFileName('rec_a.json.tmp').kind,
      DiagnosticFileKind.sidecarStaging,
    );
    expect(
      parseDiagnosticFileName('rec_a_seg008.tmp.mp4.quarantine-123-1.mp4')
          .kind,
      DiagnosticFileKind.quarantine,
    );
    expect(
      parseDiagnosticFileName('.write-test-abc.tmp').kind,
      DiagnosticFileKind.writeTest,
    );
    expect(
      parseDiagnosticFileName('notas.txt').kind,
      DiagnosticFileKind.unexpected,
    );
    expect(
      parseDiagnosticFileName('rec_a_seg003.mp4').segmentIndex,
      3,
    );
  });
}
