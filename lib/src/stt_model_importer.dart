import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'stt_exceptions.dart';
import 'stt_model.dart';
import 'stt_model_downloader.dart';

/// Événement de progression pendant l'import (copie + hash) d'un modèle.
class SttImportProgress {
  const SttImportProgress({
    required this.bytesProcessed,
    required this.totalBytes,
    required this.phase,
  });

  final int bytesProcessed;
  final int totalBytes;

  /// Phase courante : `'copying'` (copie tmp), `'hashing'` (calcul SHA-256).
  /// Les UI peuvent afficher les deux phases distinctement ou les agréger.
  final String phase;

  double get fraction =>
      totalBytes <= 0 ? 0 : (bytesProcessed / totalBytes).clamp(0.0, 1.0);
}

/// Import d'un modèle Whisper depuis un fichier déjà présent sur l'appareil
/// (téléchargé manuellement par l'utilisateur via PC/USB/Drive/WhatsApp).
///
/// **Pourquoi importer plutôt que télécharger ?** Notes Tech et AI Tech ont
/// la permission `INTERNET` retirée du manifest pour garantir "100 % offline".
/// L'utilisateur récupère le `.bin` lui-même (HuggingFace ggerganov/whisper.cpp)
/// puis l'importe via SAF (Storage Access Framework). Notre rôle :
/// - Copier le fichier dans notre zone privée (`<support>/stt/<id>.bin`).
/// - Vérifier SHA-256 contre la valeur attendue dans le catalogue.
/// - Garantir l'atomicité : tmp puis rename (pas de fichier partiel).
///
/// Source recommandée pour l'utilisateur : https://huggingface.co/ggerganov/whisper.cpp
class SttModelImporter {
  SttModelImporter._();
  static final SttModelImporter instance = SttModelImporter._();

  /// Importe un fichier modèle local. Le fichier source n'est PAS supprimé
  /// (l'utilisateur peut le garder pour ré-importer plus tard).
  ///
  /// Étapes :
  /// 1. Vérifie que le fichier source existe et fait une taille plausible
  ///    (±5 % du `model.sizeBytes`).
  /// 2. Copie en streaming dans `<support>/stt/<id>.bin.tmp` ET calcule
  ///    le SHA-256 en même temps (un seul read).
  /// 3. Si le hash correspond, rename atomique vers `<id>.bin`.
  /// 4. Sinon, supprime le tmp et lève [SttModelChecksumMismatch].
  ///
  /// Idempotent : si le modèle est déjà installé et valide, retourne le
  /// fichier existant sans toucher au source.
  Future<File> importFromPath(
    String sourcePath, {
    required SttModel model,
    void Function(SttImportProgress progress)? onProgress,
  }) async {
    // 0. Idempotence — modèle déjà valide en place.
    if (await SttModelDownloader.instance.isInstalled(model)) {
      return SttModelDownloader.instance.fileFor(model);
    }

    final source = File(sourcePath);
    if (!await source.exists()) {
      throw const SttDownloadFailed(
        'Fichier source introuvable. Vérifiez que le fichier existe '
        'toujours sur votre téléphone.',
      );
    }

    // 1. Taille plausible — garde-fou rapide avant la copie + hash long.
    final sourceSize = await source.length();
    if (_outsideTolerance(sourceSize, model.sizeBytes)) {
      throw SttDownloadFailed(
        'Fichier de taille inattendue : $sourceSize octets reçus, '
        '~${model.sizeBytes} attendus pour "${model.id}". '
        'Avez-vous sélectionné le bon fichier ?',
      );
    }

    final target = await SttModelDownloader.instance.fileFor(model);
    final tmp = File('${target.path}.tmp');
    if (await tmp.exists()) {
      await _bestEffortDelete(tmp);
    }

    try {
      // 2. Copie streaming + hash simultané — un seul passage sur le disque.
      final actualSha = await _copyAndHash(
        source: source,
        target: tmp,
        totalBytes: sourceSize,
        onProgress: onProgress,
      );

      // 3. Vérification SHA-256.
      if (actualSha != model.expectedSha256.toLowerCase()) {
        await _bestEffortDelete(tmp);
        throw SttModelChecksumMismatch(
          'SHA-256 incorrect pour "${model.id}". Le fichier importé a été '
          'supprimé. Vérifiez la source officielle : '
          'https://huggingface.co/ggerganov/whisper.cpp',
        );
      }

      // 4. Rename atomique POSIX/Android — remplace l'éventuel fichier
      //    existant (modèle corrompu d'un import précédent) en une syscall.
      await tmp.rename(target.path);
      return target;
    } catch (e) {
      await _bestEffortDelete(tmp);
      if (e is SttException) rethrow;
      throw SttDownloadFailed('Import échoué : $e');
    }
  }

  // ---------------------------------------------------------------------
  // Internes
  // ---------------------------------------------------------------------

  Future<String> _copyAndHash({
    required File source,
    required File target,
    required int totalBytes,
    void Function(SttImportProgress progress)? onProgress,
  }) async {
    final sink = target.openWrite();
    final hasher = AccumulatingDigestSink();
    var processed = 0;
    var lastReport = 0;

    try {
      await for (final chunk in source.openRead()) {
        sink.add(chunk);
        hasher.add(chunk);
        processed += chunk.length;
        // Throttle : au plus 1 callback / 256 Ko (l'import local est rapide).
        if (onProgress != null && processed - lastReport >= 262144) {
          lastReport = processed;
          onProgress(
            SttImportProgress(
              bytesProcessed: processed,
              totalBytes: totalBytes,
              phase: 'copying',
            ),
          );
        }
      }
      await sink.flush();
    } finally {
      await sink.close();
    }

    if (onProgress != null) {
      onProgress(
        SttImportProgress(
          bytesProcessed: processed,
          totalBytes: totalBytes,
          phase: 'copying',
        ),
      );
    }
    return hasher.hex;
  }

  bool _outsideTolerance(int actual, int expected) {
    if (expected <= 0) return false;
    final delta = (actual - expected).abs();
    return delta > expected * 0.05;
  }

  Future<void> _bestEffortDelete(FileSystemEntity entity) async {
    try {
      if (await entity.exists()) {
        await entity.delete(recursive: false);
      }
    } catch (_) {
      /* best-effort */
    }
  }
}

/// Accumulateur de digest SHA-256 en streaming. Évite de charger les
/// 57 Mo du modèle en mémoire pour calculer le hash : chaque chunk lu sur
/// le disque est immédiatement absorbé par le hasher.
///
/// Implémentation minimale (le package `crypto` n'exporte pas
/// `AccumulatorSink`, et tirer `package:convert` juste pour ça serait
/// disproportionné).
class AccumulatingDigestSink {
  AccumulatingDigestSink() {
    _input = sha256.startChunkedConversion(_DigestCollector(_onResult));
  }

  late final ByteConversionSink _input;
  Digest? _result;

  void _onResult(Digest digest) => _result = digest;

  void add(List<int> chunk) => _input.add(chunk);

  String get hex {
    _input.close();
    final r = _result;
    if (r == null) {
      throw StateError('Digest non disponible (close() n\'a rien produit).');
    }
    return r.toString().toLowerCase();
  }
}

class _DigestCollector implements Sink<Digest> {
  _DigestCollector(this._onResult);
  final void Function(Digest) _onResult;

  @override
  void add(Digest data) => _onResult(data);

  @override
  void close() {}
}
