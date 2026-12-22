import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../domain/recording_diagnostic.dart';

/// Lector de filas de grabación para el diagnóstico G5.
///
/// Ejecuta únicamente un SELECT sobre la instancia [Database] ya abierta por
/// la app: no abre una segunda conexión, no crea archivos, no ejecuta
/// migraciones y nunca cierra la instancia compartida. El diseño Rev 3.5
/// proponía copiar la BD con `VACUUM INTO` antes de leerla; el encargo de
/// Félix manda «solo SELECT» reutilizando la instancia existente, y esa
/// instrucción prevalece sobre el diseño. Una contención con una escritura
/// concurrente se propaga como error y el informe lo declara NO_VERIFICABLE
/// en lugar de reintentar de forma invasiva.
class RecordingDiagnosticReader {
  const RecordingDiagnosticReader(this._db);

  final Database _db;

  Future<List<DiagnosticRow>> readAll() async {
    final rows = await _db.query(
      'recordings',
      columns: const <String>[
        'id',
        'match_id',
        'stream_session_id',
        'file_path',
        'file_name',
        'resolution',
        'fps',
        'video_bitrate_bps',
        'duration_ms',
        'size_bytes',
        'status',
        'created_at_ms',
        'updated_at_ms',
      ],
      orderBy: 'created_at_ms ASC, id ASC',
    );
    return rows
        .map(
          (Map<String, Object?> r) => DiagnosticRow(
            id: r['id']! as int,
            matchId: r['match_id'] as int?,
            streamSessionId: r['stream_session_id'] as int?,
            filePath: r['file_path']! as String,
            fileName: r['file_name']! as String,
            resolution: r['resolution']! as String,
            fps: r['fps']! as int,
            videoBitrateBps: r['video_bitrate_bps']! as int,
            durationMs: r['duration_ms'] as int?,
            sizeBytes: r['size_bytes'] as int?,
            status: r['status']! as String,
            createdAtMs: r['created_at_ms']! as int,
            updatedAtMs: r['updated_at_ms']! as int,
          ),
        )
        .toList();
  }
}

/// Lee las filas registradas (solo SELECT en producción).
typedef DiagnosticRowsReader = Future<List<DiagnosticRow>> Function();

/// Lista la carpeta canónica con tamaños reales (solo lectura).
typedef DiagnosticDirLister = Future<List<DiagnosticFileEntry>> Function(
    String dirPath);

/// Tamaño de un archivo concreto; null si no existe, lanza si no se puede
/// medir.
typedef DiagnosticFileStat = Future<int?> Function(String path);

/// Lee un archivo de texto (sidecar); lanza si no se puede leer.
typedef DiagnosticTextReader = Future<String> Function(String path);

/// Servicio del diagnóstico de grabaciones (encargo G5).
///
/// Solo lectura por construcción: SELECT sobre la instancia existente,
/// listado y `length()` de archivos, y lectura del sidecar. Nunca escribe,
/// renombra ni borra; nunca llama a `getRecordingsDir` (la ruta canónica ya
/// viene resuelta desde el arranque y resolverla de nuevo escribiría sondas);
/// y nunca toca el servicio de streaming ni el motor, así que no puede
/// materializar `previewEngine` ni disparar la reconciliación.
class RecordingDiagnosticService {
  RecordingDiagnosticService({
    required DiagnosticRowsReader readRows,
    required String recordingsDirPath,
    DiagnosticDirLister? listDir,
    DiagnosticFileStat? statFile,
    DiagnosticTextReader? readTextFile,
    int Function()? nowMs,
  })  : _readRows = readRows,
        _recordingsDirPath = recordingsDirPath,
        _listDir = listDir ?? _defaultListDir,
        _statFile = statFile ?? _defaultStatFile,
        _readTextFile = readTextFile ?? _defaultReadTextFile,
        _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final DiagnosticRowsReader _readRows;
  final String _recordingsDirPath;
  final DiagnosticDirLister _listDir;
  final DiagnosticFileStat _statFile;
  final DiagnosticTextReader _readTextFile;
  final int Function() _nowMs;

  String get recordingsDirPath => _recordingsDirPath;

  Future<RecordingDiagnosticReport> run() async {
    final generatedAtMs = _nowMs();

    final List<DiagnosticRow> rows;
    try {
      rows = await _readRows();
    } catch (e) {
      return RecordingDiagnosticReport(
        generatedAtMs: generatedAtMs,
        recordingsDirPath: _recordingsDirPath,
        results: const <RecordingDiagnosticResult>[],
        orphanGroups: const <OrphanFileGroup>[],
        unexpectedFiles: const <DiagnosticFileEntry>[],
        transientFiles: const <DiagnosticFileEntry>[],
        globalError: '$e',
      );
    }

    final List<DiagnosticFileEntry> entries;
    try {
      entries = await _listDir(_recordingsDirPath);
    } catch (e) {
      final results = rows
          .map(
            (row) => classifyRecording(
              row: row,
              canonicalDirPath: _recordingsDirPath,
              files: const <DiagnosticFileEntry>[],
              sidecar: const SidecarInfo.absent(),
              finalSizeAtRegisteredPath: null,
              registeredPathIsExpected: true,
              ioErrors: const <String>[],
              inventoryAvailable: false,
              nowMs: generatedAtMs,
            ),
          )
          .toList();
      return RecordingDiagnosticReport(
        generatedAtMs: generatedAtMs,
        recordingsDirPath: _recordingsDirPath,
        results: _sorted(results),
        orphanGroups: const <OrphanFileGroup>[],
        unexpectedFiles: const <DiagnosticFileEntry>[],
        transientFiles: const <DiagnosticFileEntry>[],
        inventoryError: '$e',
      );
    }

    // Agrupar el inventario por id de grabación; el resto son observaciones.
    final byRecordingId = <String, List<DiagnosticFileEntry>>{};
    final unexpected = <DiagnosticFileEntry>[];
    final transient = <DiagnosticFileEntry>[];
    for (final entry in entries) {
      final parsed = parseDiagnosticFileName(entry.name);
      if (parsed.kind == DiagnosticFileKind.writeTest) {
        transient.add(entry);
      } else if (entry.isDirectory ||
          parsed.kind == DiagnosticFileKind.unexpected ||
          parsed.recordingId == null) {
        unexpected.add(entry);
      } else {
        byRecordingId
            .putIfAbsent(parsed.recordingId!, () => <DiagnosticFileEntry>[])
            .add(entry);
      }
    }

    final results = <RecordingDiagnosticResult>[];
    final knownIds = <String>{};
    for (final row in rows) {
      final recordingId = row.recordingId;
      if (recordingId != null) knownIds.add(recordingId);
      final files = recordingId == null
          ? const <DiagnosticFileEntry>[]
          : (byRecordingId[recordingId] ?? const <DiagnosticFileEntry>[]);
      final ioErrors = <String>[];

      // Sidecar: leer solo si está en el inventario; un error de lectura es
      // NO_VERIFICABLE, un JSON corrupto es METADATOS_INCONSISTENTES.
      var sidecar = const SidecarInfo.absent();
      final sidecarEntry = files.where(
        (f) =>
            parseDiagnosticFileName(f.name).kind ==
            DiagnosticFileKind.sidecar,
      );
      if (sidecarEntry.isNotEmpty) {
        final entry = sidecarEntry.first;
        try {
          final raw =
              await _readTextFile(p.join(_recordingsDirPath, entry.name));
          sidecar = parseSidecarJson(raw);
        } catch (e) {
          ioErrors.add('${entry.name}: no se pudo leer ($e)');
          sidecar = SidecarInfo(
            present: true,
            parseable: false,
            parseError: 'No se pudo leer el sidecar.',
          );
        }
      }

      // Final en la ruta registrada cuando no es la ruta esperada (legacy).
      final expectedFinalPath = p.join(_recordingsDirPath, row.fileName);
      final registeredPathIsExpected = row.filePath == expectedFinalPath;
      int? finalSizeAtRegisteredPath;
      if (!registeredPathIsExpected) {
        try {
          finalSizeAtRegisteredPath = await _statFile(row.filePath);
        } catch (e) {
          ioErrors.add('${row.filePath}: no se pudo medir ($e)');
        }
      }

      results.add(
        classifyRecording(
          row: row,
          canonicalDirPath: _recordingsDirPath,
          files: files,
          sidecar: sidecar,
          finalSizeAtRegisteredPath: finalSizeAtRegisteredPath,
          registeredPathIsExpected: registeredPathIsExpected,
          ioErrors: ioErrors,
          inventoryAvailable: true,
          nowMs: generatedAtMs,
        ),
      );
    }

    final orphanGroups = <OrphanFileGroup>[
      for (final entry in byRecordingId.entries)
        if (!knownIds.contains(entry.key))
          OrphanFileGroup(
            recordingId: entry.key,
            files: [...entry.value]
              ..sort((a, b) => a.name.compareTo(b.name)),
          ),
    ]..sort((a, b) => a.recordingId.compareTo(b.recordingId));
    unexpected.sort((a, b) => a.name.compareTo(b.name));
    transient.sort((a, b) => a.name.compareTo(b.name));

    return RecordingDiagnosticReport(
      generatedAtMs: generatedAtMs,
      recordingsDirPath: _recordingsDirPath,
      results: _sorted(results),
      orphanGroups: orphanGroups,
      unexpectedFiles: unexpected,
      transientFiles: transient,
    );
  }

  List<RecordingDiagnosticResult> _sorted(
      List<RecordingDiagnosticResult> results) {
    return [...results]..sort((a, b) {
        final bySeverity =
            b.classification.severity.compareTo(a.classification.severity);
        if (bySeverity != 0) return bySeverity;
        final byCreated = b.row.createdAtMs.compareTo(a.row.createdAtMs);
        if (byCreated != 0) return byCreated;
        return b.row.id.compareTo(a.row.id);
      });
  }

  static Future<List<DiagnosticFileEntry>> _defaultListDir(
      String dirPath) async {
    final entries = <DiagnosticFileEntry>[];
    await for (final entity
        in Directory(dirPath).list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (entity is Directory) {
        entries.add(DiagnosticFileEntry(name: name, isDirectory: true));
      } else if (entity is File) {
        try {
          entries.add(
            DiagnosticFileEntry(name: name, sizeBytes: await entity.length()),
          );
        } catch (e) {
          entries.add(
            DiagnosticFileEntry(name: name, error: 'No se pudo medir: $e'),
          );
        }
      } else {
        entries.add(
          DiagnosticFileEntry(
            name: name,
            error: 'Entrada no seguida (enlace u otro tipo).',
          ),
        );
      }
    }
    return entries;
  }

  static Future<int?> _defaultStatFile(String path) async {
    final file = File(path);
    if (!await file.exists()) return null;
    return file.length();
  }

  static Future<String> _defaultReadTextFile(String path) =>
      File(path).readAsString();
}
