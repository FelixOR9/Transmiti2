import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:transmiti2/features/testing/application/recording_diagnostic_service.dart';
import 'package:transmiti2/features/testing/domain/recording_diagnostic.dart';
import 'package:transmiti2/features/testing/presentation/recording_diagnostic_section.dart';

/// Pruebas de widget de la sección G5 en `/pruebas`: inventario y filas
/// simulados en memoria, sin disco real.
void main() {
  const dirPath = '/files/recordings';
  const id = 'rec_20261121_120000_ab12';

  DiagnosticRow row() {
    return const DiagnosticRow(
      id: 1,
      matchId: null,
      streamSessionId: null,
      filePath: '$dirPath/${id}_final.mp4',
      fileName: '${id}_final.mp4',
      resolution: '720p',
      fps: 30,
      videoBitrateBps: 2500000,
      durationMs: 60000,
      sizeBytes: 1000,
      status: 'ready',
      createdAtMs: 1000,
      updatedAtMs: 2000,
    );
  }

  String sidecarJson() {
    return jsonEncode(<String, Object?>{
      'recordingId': id,
      'width': 1280,
      'height': 720,
      'fps': 30,
      'bitrateBps': 2500000,
      'encoderName': 'test-encoder',
      'mergedAtMs': 5000,
      'mergedDurationMs': 60000,
      'mergedSizeBytes': 1000,
      'mergedStatus': 'ready',
      'mergedReason': null,
      'mergedSegments': <int>[0],
      'skippedSegments': <int>[],
      'audioGapSegments': <int>[],
      'segments': <Map<String, Object?>>[
        <String, Object?>{
          'index': 0,
          'fileName': '${id}_seg000.mp4',
          'status': 'ready',
          'durationMs': 60000,
          'sizeBytes': 900,
        },
      ],
    });
  }

  RecordingDiagnosticService serviceWithInventory(
    List<DiagnosticFileEntry> entries,
  ) {
    return RecordingDiagnosticService(
      readRows: () async => [row()],
      recordingsDirPath: dirPath,
      listDir: (_) async => entries,
      statFile: (_) async => null,
      readTextFile: (_) async => sidecarJson(),
      nowMs: () => 100000,
    );
  }

  Future<void> pumpSection(
    WidgetTester tester,
    RecordingDiagnosticService? service,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: RecordingDiagnosticSection(service: service),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('sin servicio muestra no disponible y ningún botón',
      (WidgetTester tester) async {
    await pumpSection(tester, null);

    expect(find.text('No disponible en esta compilación.'), findsOneWidget);
    expect(find.byKey(const Key('g5-run-diagnostic')), findsNothing);
  });

  testWidgets('al ejecutar muestra la grabación CONSISTENTE',
      (WidgetTester tester) async {
    await pumpSection(
      tester,
      serviceWithInventory(const <DiagnosticFileEntry>[
        DiagnosticFileEntry(name: '${id}_final.mp4', sizeBytes: 1000),
        DiagnosticFileEntry(name: '${id}_seg000.mp4', sizeBytes: 900),
        DiagnosticFileEntry(name: '$id.json', sizeBytes: 512),
      ]),
    );

    // Nada se ejecuta al montar: solo tras tocar el botón.
    expect(find.textContaining('CONSISTENTE'), findsNothing);

    await tester.tap(find.byKey(const Key('g5-run-diagnostic')));
    await tester.pumpAndSettle();

    expect(find.text(id), findsOneWidget);
    expect(find.textContaining('CONSISTENTE'), findsWidgets);
    expect(find.byKey(const Key('g5-copy-report')), findsOneWidget);
  });

  testWidgets('sin archivos muestra ARCHIVO_AUSENTE',
      (WidgetTester tester) async {
    await pumpSection(
      tester,
      serviceWithInventory(const <DiagnosticFileEntry>[]),
    );

    await tester.tap(find.byKey(const Key('g5-run-diagnostic')));
    await tester.pumpAndSettle();

    expect(find.text(id), findsOneWidget);
    expect(find.textContaining('ARCHIVO_AUSENTE'), findsWidgets);
  });
}
