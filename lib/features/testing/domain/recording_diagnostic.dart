import 'dart:convert';

import 'package:path/path.dart' as p;

/// Diagnóstico de grabaciones ESTRICTAMENTE de solo lectura (encargo G5).
///
/// Este archivo es lógica pura: no toca disco, no toca SQLite y no conoce el
/// motor de grabación. Recibe filas ya leídas con SELECT, un inventario de
/// archivos ya listado y sidecars ya leídos, y clasifica cada grabación.
///
/// Garantías por construcción:
/// - Ninguna función de este archivo escribe, renombra ni borra nada.
/// - Nunca se declara una grabación reproducible: solo se constata existencia
///   física, tamaños y correspondencia entre fila, sidecar y segmentos.
/// - Las clasificaciones son hechos constatados con motivo obligatorio, no
///   veredictos históricos: la ausencia de `_final.mp4` sin evidencia de
///   fusión NO se marca como corrupción (grabaciones legacy anteriores a la
///   fusión, o nunca fusionadas, no tienen final por diseño).
///
/// Predicados de clasificación (clase principal única por precedencia
/// determinista; todos los hallazgos se listan, ninguno se oculta):
///
/// Precedencia: ARCHIVO_AUSENTE > NO_VERIFICABLE > TAMAÑO_DIFERENTE >
/// SEGMENTOS_INCOMPLETOS > METADATOS_INCONSISTENTES > CONSISTENTE.
///
/// - ARCHIVO_AUSENTE: no hay ningún archivo físico de la grabación (ni final,
///   ni segmentos, ni staging) con fila distinta de `deleted`; o el sidecar
///   registra una fusión exitosa (`mergedStatus` ready/partial) pero el
///   `_final.mp4` no existe ni en la carpeta canónica ni en la ruta registrada.
/// - NO_VERIFICABLE: un error de lectura (listado, stat o lectura del sidecar)
///   impide verificar; nunca se inventa el dato que falta.
/// - TAMAÑO_DIFERENTE: el tamaño físico difiere del registrado comparando
///   contra la referencia correcta: con fusión registrada, final contra
///   `size_bytes` y contra `mergedSizeBytes` (igualdades exactas, el código
///   copia los valores sin redondeo); sin fusión (legacy), suma de segmentos
///   utilizables contra `size_bytes`; y cada segmento contra su `sizeBytes`
///   del sidecar. Las sumas de segmentos y las medidas del fusionado difieren
///   por diseño y nunca se comparan entre sí.
/// - SEGMENTOS_INCOMPLETOS: el sidecar lista segmentos que no están en disco,
///   huecos o duplicados en la secuencia de índices, índices de
///   `mergedSegments` inexistentes, segmento certificado `corrupt`, o fila
///   `ready` con solo staging (segmentos nunca cerrados). Un segmento
///   `partial` es utilizable con reservas: nota, no corrupción.
/// - METADATOS_INCONSISTENTES: `file_name` fuera del patrón `<id>_final.mp4`,
///   basename de `file_path` distinto de `file_name`, sidecar ausente o no
///   parseable habiendo archivos, `recordingId` del sidecar distinto del id
///   del nombre de archivo, final presente sin registro de fusión o con
///   fusión registrada como fallida, fusión fallida con fila `ready`,
///   staging de fusión huérfano con fila `ready`, duración/tamaño nulos en
///   fila `ready`, `updated_at_ms < created_at_ms`, suma de duraciones
///   utilizables distinta de `duration_ms` sin fusión, archivos en disco no
///   listados en el sidecar, final solo en la ruta registrada legacy y no en
///   la carpeta canónica, fila `deleted` con archivos presentes, fila
///   `corrupt` con final íntegro y fusión exitosa registrada, huella de
///   sidecar reconstruido sin base, o `finalizing` antigua sin staging.
/// - CONSISTENTE: ningún hallazgo de los anteriores. Incluye estados por
///   diseño con nota explícita: legacy sin final con segmentos completos y
///   sumas exactas; `recording`/`finalizing` en curso; `corrupt` con restos
///   parciales; `deleted` sin archivos; fusión `partial` con fila `ready`
///   (colapso por diseño); ruta registrada legacy obsoleta con el final
///   correcto en la carpeta canónica.

/// Clasificación principal de una grabación diagnosticada.
enum RecordingConsistency {
  consistente,
  archivoAusente,
  tamanoDiferente,
  segmentosIncompletos,
  metadatosInconsistentes,
  noVerificable,
}

extension RecordingConsistencyLabel on RecordingConsistency {
  /// Nombre exacto exigido por el encargo G5.
  String get wireName => switch (this) {
        RecordingConsistency.consistente => 'CONSISTENTE',
        RecordingConsistency.archivoAusente => 'ARCHIVO_AUSENTE',
        RecordingConsistency.tamanoDiferente => 'TAMAÑO_DIFERENTE',
        RecordingConsistency.segmentosIncompletos => 'SEGMENTOS_INCOMPLETOS',
        RecordingConsistency.metadatosInconsistentes =>
          'METADATOS_INCONSISTENTES',
        RecordingConsistency.noVerificable => 'NO_VERIFICABLE',
      };

  /// Severidad para precedencia y ordenación (mayor = peor hecho conocido).
  int get severity => switch (this) {
        RecordingConsistency.archivoAusente => 5,
        RecordingConsistency.noVerificable => 4,
        RecordingConsistency.tamanoDiferente => 3,
        RecordingConsistency.segmentosIncompletos => 2,
        RecordingConsistency.metadatosInconsistentes => 1,
        RecordingConsistency.consistente => 0,
      };
}

/// Fila de la tabla `recordings` tal como la lee el SELECT del diagnóstico.
/// Incluye `stream_session_id`, que el modelo del repositorio no expone.
class DiagnosticRow {
  const DiagnosticRow({
    required this.id,
    required this.matchId,
    required this.streamSessionId,
    required this.filePath,
    required this.fileName,
    required this.resolution,
    required this.fps,
    required this.videoBitrateBps,
    required this.durationMs,
    required this.sizeBytes,
    required this.status,
    required this.createdAtMs,
    required this.updatedAtMs,
  });

  final int id;
  final int? matchId;
  final int? streamSessionId;
  final String filePath;
  final String fileName;
  final String resolution;
  final int fps;
  final int videoBitrateBps;
  final int? durationMs;
  final int? sizeBytes;

  /// recording | finalizing | ready | corrupt | deleted.
  final String status;
  final int createdAtMs;
  final int updatedAtMs;

  /// Id de grabación derivado de `file_name` (`<id>_final.mp4`).
  /// Null si el nombre no sigue el patrón: eso ya es un hallazgo.
  String? get recordingId {
    const suffix = '_final.mp4';
    if (!fileName.endsWith(suffix)) return null;
    final id = fileName.substring(0, fileName.length - suffix.length);
    return id.isEmpty ? null : id;
  }
}

/// Entrada del inventario físico de la carpeta canónica de grabaciones.
class DiagnosticFileEntry {
  const DiagnosticFileEntry({
    required this.name,
    this.sizeBytes,
    this.isDirectory = false,
    this.error,
  });

  /// Nombre base dentro de la carpeta canónica.
  final String name;

  /// Tamaño físico real; null si es directorio o si no se pudo medir.
  final int? sizeBytes;
  final bool isDirectory;

  /// Error de lectura al inventariar (stat/longitud). Nunca se oculta.
  final String? error;
}

/// Segmento tal como lo declara el sidecar `<id>.json`.
class SidecarSegmentInfo {
  const SidecarSegmentInfo({
    required this.index,
    required this.fileName,
    required this.status,
    required this.durationMs,
    required this.sizeBytes,
  });

  final int? index;
  final String? fileName;

  /// ready | partial | corrupt | pending | null (nunca verificado).
  final String? status;
  final int? durationMs;
  final int? sizeBytes;

  bool get isUsable => status == 'ready' || status == 'partial';
}

/// Sidecar leído en JSON crudo.
///
/// Se conserva la distinción clave ausente vs clave `null`: las claves
/// `merged*` las introdujo la fusión J1-b; un sidecar sin esas claves nunca
/// fue escrito por código con fusión (compatible legacy), y uno con las
/// claves presentes pero nulas es ambiguo. El lector tolerante del motor
/// confunde ambos casos; el diagnóstico no debe hacerlo.
class SidecarInfo {
  const SidecarInfo({
    required this.present,
    required this.parseable,
    this.rawKeys = const <String>{},
    this.recordingId,
    this.mergedStatus,
    this.mergedReason,
    this.mergedAtMs,
    this.mergedDurationMs,
    this.mergedSizeBytes,
    this.mergedSegments = const <int>[],
    this.skippedSegments = const <int>[],
    this.audioGapSegments = const <int>[],
    this.segments = const <SidecarSegmentInfo>[],
    this.width,
    this.height,
    this.fps,
    this.bitrateBps,
    this.encoderName,
    this.parseError,
  });

  const SidecarInfo.absent()
      : present = false,
        parseable = false,
        rawKeys = const <String>{},
        recordingId = null,
        mergedStatus = null,
        mergedReason = null,
        mergedAtMs = null,
        mergedDurationMs = null,
        mergedSizeBytes = null,
        mergedSegments = const <int>[],
        skippedSegments = const <int>[],
        audioGapSegments = const <int>[],
        segments = const <SidecarSegmentInfo>[],
        width = null,
        height = null,
        fps = null,
        bitrateBps = null,
        encoderName = null,
        parseError = null;

  final bool present;
  final bool parseable;
  final Set<String> rawKeys;
  final String? recordingId;

  /// ready | partial | failed | null (sin intento registrado o sin rastro).
  final String? mergedStatus;
  final String? mergedReason;
  final int? mergedAtMs;
  final int? mergedDurationMs;
  final int? mergedSizeBytes;
  final List<int> mergedSegments;
  final List<int> skippedSegments;
  final List<int> audioGapSegments;
  final List<SidecarSegmentInfo> segments;
  final int? width;
  final int? height;
  final int? fps;
  final int? bitrateBps;
  final String? encoderName;
  final String? parseError;

  /// true si el JSON crudo contiene alguna clave `merged*` (aunque sea null):
  /// el sidecar fue escrito por código con fusión.
  bool get hasMergedKeys =>
      rawKeys.any((String k) => k.startsWith('merged') || k == 'skippedSegments' || k == 'audioGapSegments');

  bool get mergeSucceeded =>
      mergedStatus == 'ready' || mergedStatus == 'partial';

  /// Huella de sidecar reconstruido sin base (historial perdido).
  bool get looksRebuiltWithoutBase =>
      parseable &&
      segments.isNotEmpty &&
      (width ?? -1) == 0 &&
      (height ?? -1) == 0 &&
      (fps ?? -1) == 0 &&
      (bitrateBps ?? -1) == 0 &&
      (encoderName == null || encoderName!.isEmpty);
}

/// Parsea el JSON crudo del sidecar sin lanzar nunca: JSON corrupto o tipos
/// inesperados producen `parseable == false` con el error registrado.
SidecarInfo parseSidecarJson(String raw) {
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (e) {
    return SidecarInfo(
      present: true,
      parseable: false,
      parseError: 'JSON no parseable: $e',
    );
  }
  if (decoded is! Map) {
    return const SidecarInfo(
      present: true,
      parseable: false,
      parseError: 'El sidecar no es un objeto JSON.',
    );
  }
  final map = decoded.cast<String, Object?>();
  int? asInt(Object? v) => v is num ? v.toInt() : null;
  String? asString(Object? v) => v is String ? v : null;
  List<int> asIntList(Object? v) => v is List
      ? v.whereType<num>().map((num n) => n.toInt()).toList()
      : const <int>[];
  final segments = <SidecarSegmentInfo>[];
  final rawSegments = map['segments'];
  if (rawSegments is List) {
    for (final entry in rawSegments) {
      if (entry is Map) {
        final m = entry.cast<String, Object?>();
        segments.add(SidecarSegmentInfo(
          index: asInt(m['index']),
          fileName: asString(m['fileName']),
          status: asString(m['status']),
          durationMs: asInt(m['durationMs']),
          sizeBytes: asInt(m['sizeBytes']),
        ));
      }
    }
  }
  return SidecarInfo(
    present: true,
    parseable: true,
    rawKeys: map.keys.toSet(),
    recordingId: asString(map['recordingId']),
    mergedStatus: asString(map['mergedStatus']),
    mergedReason: asString(map['mergedReason']),
    mergedAtMs: asInt(map['mergedAtMs']),
    mergedDurationMs: asInt(map['mergedDurationMs']),
    mergedSizeBytes: asInt(map['mergedSizeBytes']),
    mergedSegments: asIntList(map['mergedSegments']),
    skippedSegments: asIntList(map['skippedSegments']),
    audioGapSegments: asIntList(map['audioGapSegments']),
    segments: segments,
    width: asInt(map['width']),
    height: asInt(map['height']),
    fps: asInt(map['fps']),
    bitrateBps: asInt(map['bitrateBps']),
    encoderName: asString(map['encoderName']),
  );
}

/// Tipo de archivo reconocido en la carpeta canónica de grabaciones.
enum DiagnosticFileKind {
  finalFile,
  finalStaging,
  segment,
  segmentStaging,
  sidecar,
  sidecarStaging,
  quarantine,
  writeTest,
  unexpected,
}

/// Nombre de archivo interpretado según los formatos del motor.
class ParsedFileName {
  const ParsedFileName(this.kind, {this.recordingId, this.segmentIndex});

  final DiagnosticFileKind kind;
  final String? recordingId;
  final int? segmentIndex;
}

final RegExp _segmentPattern = RegExp(r'^(.+)_seg(\d{3})(\.tmp)?\.mp4$');
final RegExp _quarantinePattern =
    RegExp(r'^(.+)\.quarantine-\d+(?:-\d+)?(\..*)?$');

/// Interpreta un nombre base de la carpeta canónica. Los formatos son los de
/// `RecordingFileStore`: `<id>_segNNN.mp4`, `<id>_segNNN.tmp.mp4`,
/// `<id>_final.mp4`, `<id>_final.tmp.mp4`, `<id>.json` (atómico vía
/// `<id>.json.tmp`), cuarentenas `<base>.quarantine-<ms>[-n]<ext>` y sondas
/// `.write-test-<uuid>.tmp`. Todo lo demás es `unexpected`: se lista como
/// observación, nunca se cuenta como segmento ni sidecar.
ParsedFileName parseDiagnosticFileName(String name) {
  if (name.startsWith('.write-test-')) {
    return const ParsedFileName(DiagnosticFileKind.writeTest);
  }
  const finalSuffix = '_final.mp4';
  const finalStagingSuffix = '_final.tmp.mp4';
  if (name.endsWith(finalStagingSuffix)) {
    final id = name.substring(0, name.length - finalStagingSuffix.length);
    if (id.isNotEmpty) {
      return ParsedFileName(DiagnosticFileKind.finalStaging, recordingId: id);
    }
  }
  if (name.endsWith(finalSuffix)) {
    final id = name.substring(0, name.length - finalSuffix.length);
    if (id.isNotEmpty) {
      return ParsedFileName(DiagnosticFileKind.finalFile, recordingId: id);
    }
  }
  final segment = _segmentPattern.firstMatch(name);
  if (segment != null) {
    return ParsedFileName(
      segment.group(3) != null
          ? DiagnosticFileKind.segmentStaging
          : DiagnosticFileKind.segment,
      recordingId: segment.group(1),
      segmentIndex: int.parse(segment.group(2)!),
    );
  }
  const sidecarStagingSuffix = '.json.tmp';
  if (name.endsWith(sidecarStagingSuffix)) {
    final id = name.substring(0, name.length - sidecarStagingSuffix.length);
    if (id.isNotEmpty) {
      return ParsedFileName(DiagnosticFileKind.sidecarStaging,
          recordingId: id);
    }
  }
  if (name.endsWith('.json')) {
    final id = name.substring(0, name.length - '.json'.length);
    if (id.isNotEmpty) {
      return ParsedFileName(DiagnosticFileKind.sidecar, recordingId: id);
    }
  }
  final quarantine = _quarantinePattern.firstMatch(name);
  if (quarantine != null) {
    // La base puede ser cualquier artefacto de la grabación; se deriva el id
    // quitando sufijos conocidos si los hay.
    var base = quarantine.group(1)!;
    for (final suffix in const <String>[
      '_final.tmp.mp4',
      '_final.mp4',
      '.tmp.mp4',
      '.mp4',
      '.json.tmp',
      '.json',
    ]) {
      if (base.endsWith(suffix)) {
        base = base.substring(0, base.length - suffix.length);
        break;
      }
    }
    final segBase = RegExp(r'^(.+)_seg\d{3}$').firstMatch(base);
    return ParsedFileName(
      DiagnosticFileKind.quarantine,
      recordingId: segBase?.group(1) ?? base,
    );
  }
  return const ParsedFileName(DiagnosticFileKind.unexpected);
}

/// Hallazgo del diagnóstico. `level == null` es una nota de estado por diseño
/// (no degrada la clasificación); con nivel, participa en la precedencia.
class DiagnosticFinding {
  const DiagnosticFinding(this.message, {this.level});

  final String message;
  final RecordingConsistency? level;
}

/// Resultado del diagnóstico para una grabación registrada en SQLite.
class RecordingDiagnosticResult {
  const RecordingDiagnosticResult({
    required this.row,
    required this.recordingId,
    required this.classification,
    required this.findings,
    required this.expectedFinalPath,
    required this.finalInCanonicalDir,
    required this.finalAtRegisteredPath,
    required this.finalSizeBytes,
    required this.physicalSizeBytes,
    required this.physicalSizeLabel,
    required this.segmentFileNames,
    required this.stagingFileNames,
    required this.sidecarPresent,
    required this.sidecarParseable,
    required this.mergedStatus,
  });

  final DiagnosticRow row;
  final String? recordingId;
  final RecordingConsistency classification;
  final List<DiagnosticFinding> findings;

  /// Ruta esperada del final en la carpeta canónica.
  final String expectedFinalPath;
  final bool finalInCanonicalDir;
  final bool finalAtRegisteredPath;

  /// Tamaño físico del final presente (canónico si hay ambos); null si ausente.
  final int? finalSizeBytes;

  /// Tamaño físico principal a comparar: final, o suma de segmentos.
  final int? physicalSizeBytes;
  final String physicalSizeLabel;

  final List<String> segmentFileNames;
  final List<String> stagingFileNames;
  final bool sidecarPresent;
  final bool sidecarParseable;
  final String? mergedStatus;

  bool get finalPresent => finalInCanonicalDir || finalAtRegisteredPath;
}

/// Grupo de archivos con id de grabación pero sin fila en SQLite.
/// Observación de correspondencia: si la reconciliación ya corrió en este
/// proceso, estos huérfanos ya pudieron convertirse en filas, así que la
/// lista no es un inventario pre-reconciliación garantizado.
class OrphanFileGroup {
  const OrphanFileGroup({required this.recordingId, required this.files});

  final String recordingId;
  final List<DiagnosticFileEntry> files;
}

/// Informe completo de una ejecución del diagnóstico.
class RecordingDiagnosticReport {
  const RecordingDiagnosticReport({
    required this.generatedAtMs,
    required this.recordingsDirPath,
    required this.results,
    required this.orphanGroups,
    required this.unexpectedFiles,
    required this.transientFiles,
    this.globalError,
    this.inventoryError,
  });

  final int generatedAtMs;
  final String recordingsDirPath;
  final List<RecordingDiagnosticResult> results;
  final List<OrphanFileGroup> orphanGroups;

  /// Archivos con nombre no reconocido (incluye directorios).
  final List<DiagnosticFileEntry> unexpectedFiles;

  /// Sondas `.write-test-*` transitorias de la resolución de la carpeta.
  final List<DiagnosticFileEntry> transientFiles;

  /// Error que impidió leer SQLite: no hay resultados.
  final String? globalError;

  /// Error al listar la carpeta canónica: filas en NO_VERIFICABLE.
  final String? inventoryError;

  Map<RecordingConsistency, int> get counts {
    final result = <RecordingConsistency, int>{
      for (final c in RecordingConsistency.values) c: 0,
    };
    for (final r in results) {
      result[r.classification] = result[r.classification]! + 1;
    }
    return result;
  }

  /// Texto plano del informe para copiar y compartir (no escribe archivos).
  String toPlainText() {
    final buffer = StringBuffer()
      ..writeln('Diagnóstico de grabaciones (solo lectura)')
      ..writeln('Carpeta canónica: $recordingsDirPath')
      ..writeln('Generado (ms epoch): $generatedAtMs');
    if (globalError != null) {
      buffer.writeln('ERROR al leer SQLite: $globalError');
      return buffer.toString();
    }
    if (inventoryError != null) {
      buffer.writeln('ERROR al listar la carpeta: $inventoryError');
    }
    final c = counts;
    buffer.writeln(
      'Grabaciones registradas: ${results.length} · '
      '${RecordingConsistency.values.map((k) => '${k.wireName}: ${c[k]}').join(' · ')}',
    );
    for (final r in results) {
      buffer
        ..writeln('')
        ..writeln('${r.recordingId ?? r.row.fileName} '
            '[${r.classification.wireName}] estado SQLite: ${r.row.status}')
        ..writeln('  Ruta esperada: ${r.expectedFinalPath}')
        ..writeln('  Ruta registrada: ${r.row.filePath}')
        ..writeln('  Final presente: ${r.finalPresent ? 'sí' : 'no'}'
            ' (canónica: ${r.finalInCanonicalDir ? 'sí' : 'no'}, '
            'registrada: ${r.finalAtRegisteredPath ? 'sí' : 'no'})')
        ..writeln('  Tamaño físico (${r.physicalSizeLabel}): '
            '${r.physicalSizeBytes ?? '—'} bytes')
        ..writeln('  Tamaño registrado: ${r.row.sizeBytes ?? '—'} bytes · '
            'Duración registrada: ${r.row.durationMs ?? '—'} ms')
        ..writeln('  Segmentos: '
            '${r.segmentFileNames.isEmpty ? 'ninguno' : r.segmentFileNames.join(', ')}')
        ..writeln('  Staging: '
            '${r.stagingFileNames.isEmpty ? 'ninguno' : r.stagingFileNames.join(', ')}')
        ..writeln('  Sidecar: ${r.sidecarPresent ? (r.sidecarParseable ? 'presente' : 'presente no parseable') : 'ausente'}'
            ' · mergedStatus: ${r.mergedStatus ?? '—'}');
      for (final f in r.findings) {
        buffer.writeln(
            '  ${f.level == null ? 'Nota' : f.level!.wireName}: ${f.message}');
      }
    }
    if (orphanGroups.isNotEmpty) {
      buffer.writeln('\nArchivos sin fila en SQLite (observación):');
      for (final g in orphanGroups) {
        buffer.writeln(
            '  ${g.recordingId}: ${g.files.map((f) => f.name).join(', ')}');
      }
    }
    if (unexpectedFiles.isNotEmpty) {
      buffer.writeln('\nArchivos con nombre no reconocido:');
      for (final f in unexpectedFiles) {
        buffer.writeln('  ${f.name}${f.isDirectory ? ' (directorio)' : ''}');
      }
    }
    buffer.writeln(
        '\nLa existencia de un archivo no implica que sea reproducible.');
    return buffer.toString();
  }
}

/// Clasifica una grabación a partir de su fila, su inventario físico en la
/// carpeta canónica y su sidecar ya leído. Función pura: no lee ni escribe.
///
/// [files] son las entradas de la carpeta canónica cuyo nombre pertenece a
/// esta grabación. [finalSizeAtRegisteredPath] es el tamaño del archivo en
/// `file_path` cuando esa ruta no es la esperada (null = ausente);
/// [registeredPathIsExpected] indica que `file_path` ya es la ruta esperada.
/// [ioErrors] recoge errores de lectura asociados (stat, lectura de sidecar).
/// [inventoryAvailable] es false si no se pudo listar la carpeta canónica.
RecordingDiagnosticResult classifyRecording({
  required DiagnosticRow row,
  required String canonicalDirPath,
  required List<DiagnosticFileEntry> files,
  required SidecarInfo sidecar,
  required int? finalSizeAtRegisteredPath,
  required bool registeredPathIsExpected,
  required List<String> ioErrors,
  required bool inventoryAvailable,
  required int nowMs,
}) {
  final findings = <DiagnosticFinding>[];
  void add(RecordingConsistency level, String message) =>
      findings.add(DiagnosticFinding(message, level: level));
  void note(String message) => findings.add(DiagnosticFinding(message));

  final recordingId = row.recordingId;
  final expectedFinalPath = p.join(canonicalDirPath, row.fileName);

  DiagnosticFileEntry? entryOf(DiagnosticFileKind kind) {
    for (final f in files) {
      if (parseDiagnosticFileName(f.name).kind == kind) return f;
    }
    return null;
  }

  List<DiagnosticFileEntry> entriesOf(DiagnosticFileKind kind) => files
      .where((f) => parseDiagnosticFileName(f.name).kind == kind)
      .toList()
    ..sort((a, b) => a.name.compareTo(b.name));

  final finalEntry = entryOf(DiagnosticFileKind.finalFile);
  final finalStagingEntry = entryOf(DiagnosticFileKind.finalStaging);
  final segmentEntries = entriesOf(DiagnosticFileKind.segment);
  final stagingEntries = entriesOf(DiagnosticFileKind.segmentStaging);
  final quarantineEntries = entriesOf(DiagnosticFileKind.quarantine);
  final sidecarStagingEntry = entryOf(DiagnosticFileKind.sidecarStaging);

  final finalInCanonicalDir = finalEntry != null;
  final finalAtRegisteredPath = registeredPathIsExpected
      ? finalInCanonicalDir
      : finalSizeAtRegisteredPath != null;
  final finalPresent = finalInCanonicalDir || finalAtRegisteredPath;
  final finalSizeBytes =
      finalEntry?.sizeBytes ?? finalSizeAtRegisteredPath;

  RecordingDiagnosticResult build(int? physicalSize, String physicalLabel) {
    var classification = RecordingConsistency.consistente;
    for (final f in findings) {
      final level = f.level;
      if (level != null && level.severity > classification.severity) {
        classification = level;
      }
    }
    return RecordingDiagnosticResult(
      row: row,
      recordingId: recordingId,
      classification: classification,
      findings: List<DiagnosticFinding>.unmodifiable(findings),
      expectedFinalPath: expectedFinalPath,
      finalInCanonicalDir: finalInCanonicalDir,
      finalAtRegisteredPath: finalAtRegisteredPath,
      finalSizeBytes: finalSizeBytes,
      physicalSizeBytes: physicalSize,
      physicalSizeLabel: physicalLabel,
      segmentFileNames: segmentEntries.map((f) => f.name).toList(),
      stagingFileNames: stagingEntries.map((f) => f.name).toList(),
      sidecarPresent: sidecar.present,
      sidecarParseable: sidecar.parseable,
      mergedStatus: sidecar.mergedStatus,
    );
  }

  int segmentDiskSum() => segmentEntries.fold<int>(
      0, (sum, f) => sum + (f.sizeBytes ?? 0));

  // --- Inventario no disponible: no se afirma nada sobre los archivos. ---
  if (!inventoryAvailable) {
    add(
      RecordingConsistency.noVerificable,
      'No se pudo listar la carpeta canónica de grabaciones; '
      'la existencia física no es verificable en esta ejecución.',
    );
    return build(null, 'no verificable');
  }

  // --- Errores de lectura asociados. ---
  final allIoErrors = <String>[
    ...ioErrors,
    for (final f in files)
      if (f.error != null) '${f.name}: ${f.error}',
  ];
  for (final error in allIoErrors) {
    add(RecordingConsistency.noVerificable, 'Error de lectura: $error');
  }

  // --- Correspondencia básica fila/nombre. ---
  if (recordingId == null) {
    add(
      RecordingConsistency.metadatosInconsistentes,
      'file_name «${row.fileName}» no sigue el patrón <id>_final.mp4; '
      'no se pueden asociar segmentos ni sidecar por nombre.',
    );
  }
  if (p.basename(row.filePath) != row.fileName) {
    add(
      RecordingConsistency.metadatosInconsistentes,
      'El nombre en file_path («${p.basename(row.filePath)}») no coincide '
      'con file_name («${row.fileName}»).',
    );
  }
  if (row.updatedAtMs < row.createdAtMs) {
    add(
      RecordingConsistency.metadatosInconsistentes,
      'updated_at_ms (${row.updatedAtMs}) es anterior a created_at_ms '
      '(${row.createdAtMs}).',
    );
  }

  final hasMedia = finalPresent ||
      segmentEntries.isNotEmpty ||
      stagingEntries.isNotEmpty ||
      finalStagingEntry != null;

  // --- Fila deleted: ausencia por diseño; presencia es inconsistencia. ---
  if (row.status == 'deleted') {
    if (hasMedia || sidecar.present) {
      add(
        RecordingConsistency.metadatosInconsistentes,
        'La fila está marcada deleted pero quedan archivos físicos '
        '(final: ${finalPresent ? 'sí' : 'no'}, segmentos: '
        '${segmentEntries.length}, staging: ${stagingEntries.length}, '
        'sidecar: ${sidecar.present ? 'sí' : 'no'}).',
      );
    } else {
      note('Fila deleted sin archivos: ausencia por diseño.');
    }
    return build(
      finalPresent ? finalSizeBytes : segmentDiskSum(),
      finalPresent ? 'final' : 'suma de segmentos en disco',
    );
  }

  // --- Sin ningún archivo físico. ---
  if (!hasMedia) {
    add(
      RecordingConsistency.archivoAusente,
      switch (row.status) {
        'ready' =>
          'Fila ready sin final, sin segmentos y sin staging en la carpeta '
              'canónica ni en la ruta registrada.',
        'finalizing' =>
          'Fila finalizing sin final, sin segmentos y sin staging: no queda '
              'material que fusionar.',
        'recording' =>
          'Fila recording sin ningún archivo (inicio interrumpido o instante '
              'inicial de la grabación).',
        'corrupt' =>
          'Fila corrupt sin ningún archivo físico restante.',
        _ => 'Sin final, sin segmentos y sin staging en disco.',
      },
    );
    if (sidecar.present) {
      note('Queda el sidecar ${recordingId ?? ''}.json sin archivos de '
          'medios asociados.');
    }
    return build(null, 'sin archivos');
  }

  // --- Sidecar: presencia, parseo y correspondencia. ---
  if (!sidecar.present) {
    add(
      RecordingConsistency.metadatosInconsistentes,
      'Sidecar ausente habiendo archivos físicos; no se puede verificar el '
      'registro de segmentos ni de fusión.',
    );
  } else if (!sidecar.parseable) {
    add(
      RecordingConsistency.metadatosInconsistentes,
      'Sidecar presente pero no parseable (${sidecar.parseError ?? 'error desconocido'}).',
    );
  } else {
    if (recordingId != null &&
        sidecar.recordingId != null &&
        sidecar.recordingId != recordingId) {
      add(
        RecordingConsistency.metadatosInconsistentes,
        'El recordingId del sidecar («${sidecar.recordingId}») no coincide '
        'con el id del nombre de archivo («$recordingId»); la autoridad es '
        'el nombre.',
      );
    }
    if (sidecar.looksRebuiltWithoutBase) {
      add(
        RecordingConsistency.metadatosInconsistentes,
        'El sidecar tiene huella de reconstruido sin base (dimensiones y '
        'encoder a cero con segmentos): el historial original se perdió.',
      );
    }
  }
  if (sidecarStagingEntry != null) {
    note('Queda ${sidecarStagingEntry.name} (escritura atómica del sidecar '
        'interrumpida o en curso).');
  }
  for (final q in quarantineEntries) {
    note('Archivo en cuarentena: ${q.name} (${q.sizeBytes ?? '—'} bytes).');
  }

  final mergedStatus = sidecar.mergedStatus;
  final mergeSucceeded = sidecar.mergeSucceeded;

  // --- Fusión registrada exitosa pero final ausente. ---
  if (mergeSucceeded && !finalPresent) {
    add(
      RecordingConsistency.archivoAusente,
      'El sidecar registra una fusión exitosa (mergedStatus: $mergedStatus, '
      'mergedSizeBytes: ${sidecar.mergedSizeBytes ?? '—'}) pero el '
      '_final.mp4 no existe ni en la carpeta canónica ni en la ruta '
      'registrada.'
      '${segmentEntries.isNotEmpty ? ' Los segmentos originales sí están en disco.' : ''}',
    );
  }

  // --- Final presente: registro de fusión y tamaños. ---
  if (finalPresent) {
    if (!finalInCanonicalDir && finalAtRegisteredPath) {
      add(
        RecordingConsistency.metadatosInconsistentes,
        'El final solo existe en la ruta registrada (${row.filePath}), no en '
        'la carpeta canónica.',
      );
    } else if (finalInCanonicalDir && !registeredPathIsExpected) {
      if (finalAtRegisteredPath) {
        add(
          RecordingConsistency.metadatosInconsistentes,
          'Hay un final tanto en la carpeta canónica como en la ruta '
          'registrada (${row.filePath}).',
        );
      } else {
        note('La ruta registrada apunta a otra carpeta (legacy) y no existe '
            'allí; el final correcto está en la carpeta canónica.');
      }
    }
    if (mergedStatus == null && sidecar.parseable) {
      if (row.status == 'finalizing') {
        note('Final presente con la fusión aún en curso (fila finalizing, '
            'sin registro de fusión todavía).');
      } else if (row.status == 'ready' || row.status == 'corrupt') {
        add(
          RecordingConsistency.metadatosInconsistentes,
          'Final presente sin registro de fusión en el sidecar '
          '(mergedStatus nulo'
          '${sidecar.hasMergedKeys ? ', claves merged* presentes' : ', sidecar sin claves merged*'}): '
          'no se puede atribuir el final a una fusión registrada.',
        );
      }
    }
    if (mergedStatus == 'failed') {
      add(
        RecordingConsistency.metadatosInconsistentes,
        'El sidecar registra la fusión como fallida'
        '${sidecar.mergedReason != null ? ' (${sidecar.mergedReason})' : ''} '
        'pero hay un _final.mp4 presente (registro obsoleto o final de un '
        'intento anterior).',
      );
    }
    if (mergeSucceeded) {
      if (finalSizeBytes != null &&
          sidecar.mergedSizeBytes != null &&
          finalSizeBytes != sidecar.mergedSizeBytes) {
        add(
          RecordingConsistency.tamanoDiferente,
          'Tamaño físico del final ($finalSizeBytes bytes) distinto del '
          'registrado en el sidecar (mergedSizeBytes: '
          '${sidecar.mergedSizeBytes} bytes).',
        );
      }
      if (finalSizeBytes != null &&
          row.sizeBytes != null &&
          finalSizeBytes != row.sizeBytes) {
        add(
          RecordingConsistency.tamanoDiferente,
          'Tamaño físico del final ($finalSizeBytes bytes) distinto del '
          'registrado en SQLite (size_bytes: ${row.sizeBytes} bytes).',
        );
      }
      if (row.durationMs != null &&
          sidecar.mergedDurationMs != null &&
          row.durationMs != sidecar.mergedDurationMs) {
        add(
          RecordingConsistency.metadatosInconsistentes,
          'Duración registrada en SQLite (${row.durationMs} ms) distinta de '
          'la del sidecar (mergedDurationMs: ${sidecar.mergedDurationMs} ms).',
        );
      }
      if (mergedStatus == 'partial') {
        note('Fusión parcial (mergedStatus: partial) con fila '
            '${row.status}: colapso por diseño, el final puede no cubrir '
            'todos los segmentos.');
      }
      if (row.status == 'corrupt') {
        add(
          RecordingConsistency.metadatosInconsistentes,
          'La fila está marcada corrupt pero hay final presente con fusión '
          'exitosa registrada.',
        );
      }
    }
    if (row.status == 'recording') {
      add(
        RecordingConsistency.metadatosInconsistentes,
        'Hay un _final.mp4 presente con la fila aún en recording.',
      );
    }
  }

  // --- Final ausente con material en disco. ---
  int? usableSizeSum;
  int? usableDurationSum;
  var usableSumComplete = false;
  if (sidecar.parseable) {
    var sizeSum = 0;
    var durationSum = 0;
    var complete = true;
    var anyUsable = false;
    for (final seg in sidecar.segments) {
      if (!seg.isUsable) continue;
      anyUsable = true;
      final disk = _diskEntryForSidecarSegment(seg, files);
      if (disk == null || disk.sizeBytes == null) {
        complete = false;
      } else {
        sizeSum += disk.sizeBytes!;
      }
      if (seg.durationMs == null) {
        complete = false;
      } else {
        durationSum += seg.durationMs!;
      }
    }
    if (anyUsable && complete) {
      usableSizeSum = sizeSum;
      usableDurationSum = durationSum;
      usableSumComplete = true;
    }
  }

  if (!finalPresent && !mergeSucceeded) {
    if (mergedStatus == 'failed') {
      if (row.status == 'ready') {
        add(
          RecordingConsistency.metadatosInconsistentes,
          'Fusión registrada como fallida'
          '${sidecar.mergedReason != null ? ' (${sidecar.mergedReason})' : ''} '
          'con fila ready y sin final; los datos quedan en los segmentos.',
        );
      } else if (row.status == 'finalizing') {
        note('Fusión fallida registrada con fila finalizing: reintento '
            'pendiente o en curso.');
      } else if (row.status == 'corrupt') {
        note('Fusión fallida registrada y fila corrupt: consistente con un '
            'fallo definitivo.');
      }
    } else if (sidecar.parseable || !sidecar.present) {
      // Sin evidencia de fusión: legacy anterior a la fusión o nunca fusionada.
      if (row.status == 'ready' && segmentEntries.isNotEmpty) {
        note(
          sidecar.parseable && !sidecar.hasMergedKeys
              ? 'Sin final y sin claves merged* en el sidecar: compatible con '
                  'grabación anterior a la fusión (estado por diseño, no '
                  'corrupción).'
              : 'Sin final y sin evidencia de fusión registrada: compatible '
                  'con grabación anterior a la fusión o nunca fusionada; la '
                  'ausencia del final por sí sola no demuestra un defecto.',
        );
      } else if (row.status == 'recording') {
        note('Grabación en curso o interrumpida sin cerrar: aún no hay final '
            'por diseño.');
      } else if (row.status == 'finalizing') {
        note('Fila finalizing sin final todavía: fusión pendiente, en curso '
            'o interrumpida.');
      } else if (row.status == 'corrupt') {
        note('Fila corrupt con restos en segmentos y sin final.');
      }
    }
    // Comparación contra la referencia legacy: sumas de segmentos utilizables.
    if (row.status == 'ready' && usableSumComplete) {
      if (row.sizeBytes != null && usableSizeSum != row.sizeBytes) {
        add(
          RecordingConsistency.tamanoDiferente,
          'Suma de tamaños de segmentos utilizables ($usableSizeSum bytes) '
          'distinta del tamaño registrado (size_bytes: ${row.sizeBytes} '
          'bytes).',
        );
      }
      if (row.durationMs != null && usableDurationSum != row.durationMs) {
        add(
          RecordingConsistency.metadatosInconsistentes,
          'Suma de duraciones de segmentos utilizables '
          '($usableDurationSum ms) distinta de la duración registrada '
          '(${row.durationMs} ms).',
        );
      }
    }
    if (segmentEntries.isEmpty && stagingEntries.isNotEmpty) {
      if (row.status == 'ready') {
        add(
          RecordingConsistency.segmentosIncompletos,
          'Fila ready con solo staging (${stagingEntries.length} archivo(s) '
          '.tmp.mp4): ningún segmento llegó a cerrarse.',
        );
      } else if (row.status == 'recording' || row.status == 'finalizing') {
        note('Solo hay staging: segmento abierto o interrumpido sin cerrar.');
      }
    }
  }

  // --- Staging de fusión. ---
  if (finalStagingEntry != null) {
    if (row.status == 'finalizing') {
      note('Staging de fusión presente (${finalStagingEntry.name}): fusión '
          'en curso o interrumpida.');
    } else if (row.status == 'ready') {
      add(
        RecordingConsistency.metadatosInconsistentes,
        'Staging de fusión huérfano (${finalStagingEntry.name}) con fila '
        'ready.',
      );
    } else {
      add(
        RecordingConsistency.metadatosInconsistentes,
        'Staging de fusión presente (${finalStagingEntry.name}) con fila '
        '${row.status}.',
      );
    }
  }

  // --- Fila ready sin medidas; recording con medidas prematuras. ---
  if (row.status == 'ready' && (row.durationMs == null || row.sizeBytes == null)) {
    add(
      RecordingConsistency.metadatosInconsistentes,
      'Fila ready con '
      '${row.durationMs == null ? 'duration_ms nulo' : ''}'
      '${row.durationMs == null && row.sizeBytes == null ? ' y ' : ''}'
      '${row.sizeBytes == null ? 'size_bytes nulo' : ''}.',
    );
  }
  if (row.status == 'recording' &&
      (row.durationMs != null || row.sizeBytes != null)) {
    add(
      RecordingConsistency.metadatosInconsistentes,
      'Fila recording con duración/tamaño ya registrados '
      '(${row.durationMs ?? '—'} ms, ${row.sizeBytes ?? '—'} bytes).',
    );
  }

  // --- finalizing antigua sin staging de fusión. ---
  const dayMs = 24 * 60 * 60 * 1000;
  if (row.status == 'finalizing' &&
      !finalPresent &&
      finalStagingEntry == null &&
      nowMs - row.updatedAtMs > dayMs) {
    add(
      RecordingConsistency.metadatosInconsistentes,
      'Fila finalizing sin actualizar desde hace más de 24 h y sin staging '
      'de fusión: la fusión quedó pendiente o interrumpida.',
    );
  }

  // --- Correspondencia segmentos sidecar <-> disco. ---
  if (sidecar.parseable) {
    _checkSegments(
      row: row,
      files: files,
      sidecar: sidecar,
      segmentEntries: segmentEntries,
      stagingEntries: stagingEntries,
      add: add,
      note: note,
    );
  }

  final physicalSize = finalPresent
      ? finalSizeBytes
      : (usableSizeSum ?? (segmentEntries.isEmpty ? null : segmentDiskSum()));
  final physicalLabel = finalPresent
      ? 'final'
      : (usableSizeSum != null
          ? 'suma de segmentos utilizables'
          : 'suma de segmentos en disco');
  return build(physicalSize, physicalLabel);
}

/// Entrada en disco que corresponde a un segmento del sidecar, aceptando la
/// variante `.tmp.mp4` <-> `.mp4` (el `fileName` del sidecar puede quedar
/// obsoleto tras el renombre de cierre).
DiagnosticFileEntry? _diskEntryForSidecarSegment(
  SidecarSegmentInfo segment,
  List<DiagnosticFileEntry> files,
) {
  final declared = segment.fileName;
  if (declared == null) return null;
  final candidates = <String>{declared};
  if (declared.endsWith('.tmp.mp4')) {
    candidates.add(
        '${declared.substring(0, declared.length - '.tmp.mp4'.length)}.mp4');
  } else if (declared.endsWith('.mp4')) {
    candidates.add(
        '${declared.substring(0, declared.length - '.mp4'.length)}.tmp.mp4');
  }
  DiagnosticFileEntry? stagingMatch;
  for (final f in files) {
    if (!candidates.contains(f.name)) continue;
    if (f.name == declared) return f;
    stagingMatch ??= f;
  }
  return stagingMatch;
}

void _checkSegments({
  required DiagnosticRow row,
  required List<DiagnosticFileEntry> files,
  required SidecarInfo sidecar,
  required List<DiagnosticFileEntry> segmentEntries,
  required List<DiagnosticFileEntry> stagingEntries,
  required void Function(RecordingConsistency, String) add,
  required void Function(String) note,
}) {
  final declaredIndices = <int>[];
  for (final seg in sidecar.segments) {
    final label = seg.fileName ?? 'segmento índice ${seg.index ?? '—'}';
    if (seg.index != null) declaredIndices.add(seg.index!);
    final disk = _diskEntryForSidecarSegment(seg, files);
    if (disk == null) {
      add(
        RecordingConsistency.segmentosIncompletos,
        'El sidecar lista $label (estado: ${seg.status ?? 'sin verificar'}) '
        'pero el archivo no está en disco.',
      );
      continue;
    }
    if (disk.name != seg.fileName) {
      note('El sidecar nombra $label y en disco está como ${disk.name} '
          '(renombre de cierre posterior a la escritura del sidecar).');
    }
    if (seg.sizeBytes != null &&
        disk.sizeBytes != null &&
        seg.sizeBytes != disk.sizeBytes) {
      add(
        RecordingConsistency.tamanoDiferente,
        'Tamaño físico de ${disk.name} (${disk.sizeBytes} bytes) distinto '
        'del registrado en el sidecar (${seg.sizeBytes} bytes).',
      );
    }
    if (seg.status == 'corrupt') {
      add(
        RecordingConsistency.segmentosIncompletos,
        'Segmento ${disk.name} certificado corrupt en el sidecar.',
      );
    } else if (seg.status == 'partial') {
      note('Segmento ${disk.name} partial: utilizable con reservas, no '
          'corrupción.');
    } else if (seg.status == null &&
        parseDiagnosticFileName(disk.name).kind ==
            DiagnosticFileKind.segment) {
      add(
        RecordingConsistency.metadatosInconsistentes,
        'Segmento ${disk.name} cerrado en disco pero sin estado de '
        'verificación en el sidecar.',
      );
    }
  }

  // Huecos y duplicados en la secuencia de índices declarada.
  if (declaredIndices.isNotEmpty) {
    final sorted = [...declaredIndices]..sort();
    final seen = <int>{};
    for (final index in sorted) {
      if (!seen.add(index)) {
        add(
          RecordingConsistency.segmentosIncompletos,
          'Índice de segmento duplicado en el sidecar: $index.',
        );
      }
    }
    for (var i = sorted.first; i <= sorted.last; i++) {
      if (!seen.contains(i)) {
        add(
          RecordingConsistency.segmentosIncompletos,
          'Hueco en la secuencia de segmentos del sidecar: falta el índice '
          '$i.',
        );
      }
    }
  }

  // Archivos de segmento en disco no declarados en el sidecar.
  final declaredNames = <String>{
    for (final seg in sidecar.segments)
      if (seg.fileName != null) seg.fileName!,
  };
  bool isDeclared(String diskName) {
    if (declaredNames.contains(diskName)) return true;
    // Variante .tmp.mp4 <-> .mp4 del nombre declarado.
    for (final declared in declaredNames) {
      if (declared.endsWith('.tmp.mp4') &&
          diskName ==
              '${declared.substring(0, declared.length - '.tmp.mp4'.length)}.mp4') {
        return true;
      }
      if (declared.endsWith('.mp4') &&
          !declared.endsWith('.tmp.mp4') &&
          diskName ==
              '${declared.substring(0, declared.length - '.mp4'.length)}.tmp.mp4') {
        return true;
      }
    }
    return false;
  }

  for (final entry in [...segmentEntries, ...stagingEntries]) {
    if (!isDeclared(entry.name)) {
      add(
        RecordingConsistency.metadatosInconsistentes,
        'Archivo ${entry.name} en disco no listado en el sidecar.',
      );
    }
  }

  // Índices de fusión que no existen entre los segmentos declarados.
  final declaredIndexSet = declaredIndices.toSet();
  for (final index in sidecar.mergedSegments) {
    if (!declaredIndexSet.contains(index)) {
      add(
        RecordingConsistency.segmentosIncompletos,
        'mergedSegments referencia el índice $index, que no existe entre '
        'los segmentos del sidecar.',
      );
    }
  }
  if (sidecar.skippedSegments.isNotEmpty) {
    if (sidecar.mergedStatus == 'ready') {
      add(
        RecordingConsistency.metadatosInconsistentes,
        'mergedStatus ready pero skippedSegments no está vacío '
        '(${sidecar.skippedSegments.join(', ')}): una fusión completa no '
        'debería saltar segmentos.',
      );
    } else if (sidecar.mergedStatus == 'partial') {
      note('Segmentos saltados en la fusión parcial: '
          '${sidecar.skippedSegments.join(', ')}.');
    }
  }
  if (sidecar.audioGapSegments.isNotEmpty) {
    note('Segmentos con hueco de audio registrados: '
        '${sidecar.audioGapSegments.join(', ')}.');
  }
}
