import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:transmiti2/features/testing/application/recording_diagnostic_service.dart';
import 'package:transmiti2/features/testing/domain/recording_diagnostic.dart';

/// Sección «Diagnóstico de grabaciones» de `/pruebas` (encargo G5).
///
/// Solo lectura: el botón ejecuta el diagnóstico bajo demanda (nunca al
/// montar la pantalla) y muestra el informe. No abre `BroadcastScreen`, no
/// se suscribe al canal de eventos de streaming y no accede al controlador
/// de grabación, así que no puede materializar el motor ni disparar la
/// reconciliación. La existencia de un archivo nunca se presenta como
/// reproducible.
class RecordingDiagnosticSection extends StatefulWidget {
  const RecordingDiagnosticSection({super.key, required this.service});

  /// Null fuera de compilaciones de pruebas.
  final RecordingDiagnosticService? service;

  @override
  State<RecordingDiagnosticSection> createState() =>
      _RecordingDiagnosticSectionState();
}

class _RecordingDiagnosticSectionState
    extends State<RecordingDiagnosticSection> {
  bool _running = false;
  RecordingDiagnosticReport? _report;

  Future<void> _run() async {
    final service = widget.service;
    if (service == null || _running) return;
    setState(() => _running = true);
    try {
      final report = await service.run();
      if (!mounted) return;
      setState(() => _report = report);
    } catch (e) {
      // El servicio convierte los errores esperados en informe; esto es la
      // red de seguridad para no romper la pantalla de pruebas.
      if (!mounted) return;
      setState(
        () => _report = RecordingDiagnosticReport(
          generatedAtMs: DateTime.now().millisecondsSinceEpoch,
          recordingsDirPath: service.recordingsDirPath,
          results: const <RecordingDiagnosticResult>[],
          orphanGroups: const <OrphanFileGroup>[],
          unexpectedFiles: const <DiagnosticFileEntry>[],
          transientFiles: const <DiagnosticFileEntry>[],
          globalError: '$e',
        ),
      );
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  Future<void> _copyReport() async {
    final report = _report;
    if (report == null) return;
    await Clipboard.setData(ClipboardData(text: report.toPlainText()));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Informe copiado.')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final service = widget.service;
    if (service == null) {
      return const Text(
        'No disponible en esta compilación.',
      );
    }
    final report = _report;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const Text(
          'Compara cada grabación registrada en SQLite con sus archivos '
          'reales (final, segmentos y sidecar). Es solo lectura: no '
          'modifica grabaciones, sidecars ni la base de datos, y no '
          'ejecuta reconciliaciones.',
        ),
        const SizedBox(height: 8),
        const Text(
          'Para una foto estable ejecútalo sin grabar ni fusionar. Si ya '
          'abriste Transmitir en esta sesión, la reconciliación ya pudo '
          'convertir archivos huérfanos en filas. Abrir Transmitir antes '
          'de diagnosticar altera el estado observado.',
          style: TextStyle(fontStyle: FontStyle.italic),
        ),
        const SizedBox(height: 12),
        FilledButton(
          key: const Key('g5-run-diagnostic'),
          onPressed: _running ? null : _run,
          child: Text(
            _running
                ? 'DIAGNOSTICANDO…'
                : 'EJECUTAR DIAGNÓSTICO DE GRABACIONES',
          ),
        ),
        if (report != null) ...<Widget>[
          const SizedBox(height: 12),
          _ReportView(report: report),
          const SizedBox(height: 8),
          OutlinedButton(
            key: const Key('g5-copy-report'),
            onPressed: _copyReport,
            child: const Text('COPIAR INFORME'),
          ),
        ],
      ],
    );
  }
}

class _ReportView extends StatelessWidget {
  const _ReportView({required this.report});

  final RecordingDiagnosticReport report;

  @override
  Widget build(BuildContext context) {
    if (report.globalError != null) {
      return Text(
        'No se pudo leer SQLite: ${report.globalError}',
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      );
    }
    final counts = report.counts;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text('Carpeta canónica: ${report.recordingsDirPath}'),
        Text(
          'Grabaciones registradas: ${report.results.length} · '
          '${RecordingConsistency.values.map((c) => '${c.wireName}: ${counts[c]}').join(' · ')}',
        ),
        if (report.inventoryError != null)
          Text(
            'No se pudo listar la carpeta: ${report.inventoryError}',
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        const SizedBox(height: 8),
        for (final result in report.results)
          _ResultTile(result: result),
        if (report.orphanGroups.isNotEmpty) ...<Widget>[
          const SizedBox(height: 12),
          const Text(
            'Archivos sin fila en SQLite (observación):',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          for (final group in report.orphanGroups)
            Text(
              '${group.recordingId}: '
              '${group.files.map((f) => f.name).join(', ')}',
            ),
        ],
        if (report.unexpectedFiles.isNotEmpty) ...<Widget>[
          const SizedBox(height: 12),
          const Text(
            'Archivos con nombre no reconocido:',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          for (final file in report.unexpectedFiles)
            Text('${file.name}${file.isDirectory ? ' (directorio)' : ''}'),
        ],
        const SizedBox(height: 8),
        const Text(
          'La existencia de un archivo no implica que sea reproducible.',
          style: TextStyle(fontStyle: FontStyle.italic),
        ),
      ],
    );
  }
}

class _ResultTile extends StatelessWidget {
  const _ResultTile({required this.result});

  final RecordingDiagnosticResult result;

  @override
  Widget build(BuildContext context) {
    final row = result.row;
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      title: Text(result.recordingId ?? row.fileName),
      subtitle: Text(
        '${result.classification.wireName} · estado SQLite: ${row.status}',
        style: TextStyle(
          color: _classificationColor(result.classification),
          fontWeight: FontWeight.bold,
        ),
      ),
      children: <Widget>[
        Align(
          alignment: Alignment.centerLeft,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('Ruta esperada: ${result.expectedFinalPath}'),
              Text('Ruta registrada: ${row.filePath}'),
              Text(
                'Final presente: ${result.finalPresent ? 'sí' : 'no'} '
                '(carpeta canónica: ${result.finalInCanonicalDir ? 'sí' : 'no'}, '
                'ruta registrada: ${result.finalAtRegisteredPath ? 'sí' : 'no'})',
              ),
              Text(
                'Tamaño físico (${result.physicalSizeLabel}): '
                '${_formatBytes(result.physicalSizeBytes)}',
              ),
              Text(
                'Tamaño registrado: ${_formatBytes(row.sizeBytes)} · '
                'Duración registrada: ${_formatDuration(row.durationMs)}',
              ),
              Text(
                'Segmentos: ${result.segmentFileNames.isEmpty ? 'ninguno' : result.segmentFileNames.join(', ')}',
              ),
              Text(
                'Staging: ${result.stagingFileNames.isEmpty ? 'ninguno' : result.stagingFileNames.join(', ')}',
              ),
              Text(
                'Sidecar: ${result.sidecarPresent ? (result.sidecarParseable ? 'presente' : 'presente no parseable') : 'ausente'}'
                ' · mergedStatus: ${result.mergedStatus ?? '—'}',
              ),
              Text(
                'Creada: ${_formatDate(row.createdAtMs)} · '
                'Actualizada: ${_formatDate(row.updatedAtMs)} · '
                'match_id: ${row.matchId ?? '—'}',
              ),
              for (final finding in result.findings)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    '${finding.level == null ? 'Nota' : finding.level!.wireName}: '
                    '${finding.message}',
                  ),
                ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ],
    );
  }
}

Color _classificationColor(RecordingConsistency classification) =>
    switch (classification) {
      RecordingConsistency.consistente => Colors.green,
      RecordingConsistency.archivoAusente => Colors.red,
      RecordingConsistency.tamanoDiferente => Colors.deepOrange,
      RecordingConsistency.segmentosIncompletos => Colors.orange,
      RecordingConsistency.metadatosInconsistentes => Colors.amber.shade800,
      RecordingConsistency.noVerificable => Colors.grey,
    };

String _formatBytes(int? bytes) {
  if (bytes == null) return '—';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '$bytes B (${(bytes / 1024).toStringAsFixed(1)} KB)';
  }
  return '$bytes B (${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB)';
}

String _formatDuration(int? durationMs) {
  if (durationMs == null) return '—';
  final seconds = durationMs / 1000;
  return '$durationMs ms (${seconds.toStringAsFixed(1)} s)';
}

String _formatDate(int wallMs) {
  final date = DateTime.fromMillisecondsSinceEpoch(wallMs);
  String two(int value) => value.toString().padLeft(2, '0');
  return '${date.year}-${two(date.month)}-${two(date.day)} '
      '${two(date.hour)}:${two(date.minute)}:${two(date.second)}';
}
