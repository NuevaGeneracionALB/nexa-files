import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_files/core/analysis.dart';
import 'package:nexa_files/core/archive_multi.dart';
import 'package:nexa_files/core/checksum.dart';
import 'package:nexa_files/core/duplicates.dart';
import 'package:nexa_files/core/job_builders.dart';
import 'package:nexa_files/core/jobs.dart';

// Cancelar no meio precisa fechar os arquivos: no Windows, um arquivo aberto não pode ser apagado.
void main() {
  late Directory dir;
  late File big;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('nexa_cancel');
    final rnd = Random(1);
    final block = Uint8List.fromList(List.generate(1 << 20, (_) => rnd.nextInt(256))); // não comprime
    final raf = (big = File('${dir.path}/grande.bin')).openSync(mode: FileMode.write);
    for (var i = 0; i < 48; i++) {
      raf.writeFromSync(block);
    }
    raf.closeSync();
  });
  tearDown(() => dir.existsSync() ? dir.deleteSync(recursive: true) : null);

  /// Nada em [dir] continua aberto: no Windows tudo pode ser apagado; no Linux o sistema lista os abertos.
  void expectReleased() {
    if (Platform.isLinux) {
      final open = <String>[];
      for (final l in Directory('/proc/self/fd').listSync(followLinks: false).whereType<Link>()) {
        try {
          final target = l.targetSync();
          if (target.startsWith(dir.path)) open.add(target);
        } on FileSystemException {
          // fechou entre listar e olhar
        }
      }
      expect(open, isEmpty);
    }
    dir.deleteSync(recursive: true);
  }

  /// Cancela [job] assim que [started] disser que ele já está trabalhando.
  Future<void> cancelWhen(Job<Object?> job, bool Function() started) async {
    final result = expectLater(job.result, throwsA(isA<JobCancelled>()));
    for (var i = 0; i < 2000 && !started(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(started(), isTrue);
    job.cancel();
    await result;
  }

  bool grew(String path) => File(path).existsSync() && File(path).lengthSync() > 0;

  for (final format in PackFormat.values) {
    test('compactar em ${format.label}: cancelar solta o original e a sobra', () async {
      final out = '${dir.path}/saida.${format.ext}';
      await cancelWhen(packJob([big.path], out, format), () => File(out).existsSync());
      expectReleased();
    });

    test('extrair ${format.label}: cancelar solta o compactado e não deixa a pasta pela metade', () async {
      final packed = '${dir.path}/origem.${format.ext}';
      await packJob([big.path], packed, format).result;
      final dest = '${dir.path}/destino';
      await cancelWhen(unzipJob(packed, dest), () => grew('$dest/grande.bin'));
      expect(Directory(dest).existsSync(), isFalse);
      expect(File(packed).existsSync(), isTrue);
      expectReleased();
    });
  }

  test('compactar em ZIP: cancelar logo ao abrir também solta tudo', () async {
    for (var i = 0; i < 25; i++) {
      final out = '${dir.path}/saida$i.zip';
      await cancelWhen(packJob([big.path], out, PackFormat.zip), () => File(out).existsSync());
      File(out).deleteSync();
      if (Platform.isWindows) big = big.renameSync('${dir.path}/grande$i.bin'); // aberto, não deixaria renomear
    }
    expectReleased();
  });

  test('checksum: cancelar solta o arquivo', () async {
    final job = checksumJob(big.path);
    final result = expectLater(job.result, throwsA(isA<JobCancelled>()));
    await Future<void>.delayed(const Duration(milliseconds: 150));
    job.cancel();
    await result;
    expectReleased();
  });

  test('duplicados: cancelar no meio de arquivos grandes solta todos', () async {
    final items = [
      for (var i = 0; i < 8; i++)
        AnalysisItem(path: big.copySync('${dir.path}/c$i').path, size: big.lengthSync(), modified: DateTime(2026)),
    ];
    late final Job<List<AnalysisItem>> job;
    job = duplicatesJob(
      items,
      onStage: (p) => p.stage == 2 ? Future.delayed(const Duration(milliseconds: 10), job.cancel) : null,
    );
    await expectLater(job.result, throwsA(isA<JobCancelled>()));
    await Future<void>.delayed(const Duration(milliseconds: 300)); // o bloco que cada um estava lendo
    expectReleased();
  });

  test('cancelar depois de terminar não muda o resultado', () async {
    final job = checksumJob(big.path);
    final sums = await job.result;
    job.cancel();
    expect(await job.result, sums);
  });
}
