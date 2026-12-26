import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'jobs.dart';

/// Aviso de cancelamento que o outro isolate enxerga na hora, mesmo no meio de um trabalho síncrono: um byte fora da
/// memória do Dart. Encerrar o isolate não fecha os arquivos que ele abriu, e o Windows não deixa apagar arquivo
/// aberto; por isso o trabalho consulta [checkCancelled], para sozinho e fecha tudo.
class CancelFlag {
  // Nunca é devolvido: o isolate pode ainda estar lendo. É um byte por trabalho.
  CancelFlag() : _byte = calloc<Uint8>();
  CancelFlag.at(int address) : _byte = Pointer.fromAddress(address);

  final Pointer<Uint8> _byte;

  int get address => _byte.address;
  bool get isSet => _byte.value != 0;
  void set() => _byte.value = 1;
}

/// O aviso do trabalho que roda neste isolate (null fora de um).
CancelFlag? isolateCancelFlag;

/// Dentro de um trabalho: lança [JobCancelled] se ele foi cancelado. Chame a cada bloco lido.
void checkCancelled() {
  if (isolateCancelFlag?.isSet ?? false) throw const JobCancelled();
}
