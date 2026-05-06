import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'stt_exceptions.dart';
import 'stt_model.dart';

/// Événement de progression pendant le téléchargement d'un modèle.
class SttDownloadProgress {
  const SttDownloadProgress({
    required this.bytesReceived,
    required this.totalBytes,
  });

  final int bytesReceived;
  final int totalBytes;

  double get fraction =>
      totalBytes <= 0 ? 0 : (bytesReceived / totalBytes).clamp(0.0, 1.0);
}

/// Téléchargement, vérification SHA-256 et stockage local des modèles.
///
/// Garanties :
/// - **Atomicité** : écrit dans `<id>.bin.tmp` puis `rename` POSIX ; un crash
///   en cours de download ne laisse jamais de fichier `.bin` partiel.
/// - **Intégrité** : SHA-256 calculé en streaming, comparé au hash attendu.
///   Mismatch → fichier supprimé + [SttModelChecksumMismatch].
/// - **Idempotence** : si le fichier existe déjà avec le bon hash, retour
///   immédiat (rapide à booter même après réinstall app).
/// - **Annulable** : un `cancelToken.cancel()` interrompt proprement et
///   nettoie le tmp.
///
/// Stocke dans `<getApplicationSupportDirectory>/stt/` (zone privée app,
/// non sauvegardée par Android Backup, pas dans le scope public Storage).
class SttModelDownloader {
  SttModelDownloader._();
  static final SttModelDownloader instance = SttModelDownloader._();

  /// Chemin du fichier modèle local. Crée le dossier parent si absent.
  Future<File> fileFor(SttModel model) async {
    final dir = await _modelsDir();
    return File('${dir.path}/${model.fileName}');
  }

  /// Vérifie si le modèle est déjà installé localement **et** valide
  /// (checksum OK). Renvoie `false` pour absent OU corrompu.
  Future<bool> isInstalled(SttModel model) async {
    final file = await fileFor(model);
    if (!await file.exists()) return false;
    try {
      final actual = await _sha256OfFile(file);
      return actual == model.expectedSha256.toLowerCase();
    } catch (_) {
      return false;
    }
  }

  /// Télécharge le modèle si absent, vérifie le hash, écrit atomiquement.
  ///
  /// ⚠️ **Nécessite la permission `INTERNET` dans le manifest** de l'app
  /// consommatrice. Notes Tech et AI Tech ont cette permission RETIRÉE
  /// volontairement (promesse 100 % offline) — appeler cette méthode dans
  /// ces apps lèvera une `SocketException` au runtime. Utiliser plutôt
  /// [SttModelImporter.importFromPath] avec un fichier que l'utilisateur
  /// a téléchargé manuellement sur PC puis transféré via SAF.
  ///
  /// Méthode conservée pour les futurs consommateurs qui auraient besoin
  /// d'un download direct (apps internes, outils admin, tests).
  ///
  /// Idempotent : si le modèle est déjà installé et valide, retour immédiat.
  ///
  /// [onProgress] est appelé périodiquement (au plus quelques fois par seconde)
  /// avec l'avancement. Optionnel.
  ///
  /// [cancelToken], si fourni et déjà annulé pendant l'opération, supprime
  /// le tmp et lève [SttDownloadFailed].
  Future<File> ensureInstalled(
    SttModel model, {
    void Function(SttDownloadProgress progress)? onProgress,
    SttDownloadCancelToken? cancelToken,
  }) async {
    final file = await fileFor(model);
    if (await isInstalled(model)) return file;

    // Si un fichier .bin existe mais hash KO (corruption / clé tournée), on
    // le remplace plutôt que d'accumuler.
    final tmp = File('${file.path}.tmp');
    if (await tmp.exists()) {
      await _bestEffortDelete(tmp);
    }

    try {
      await _streamDownload(
        url: model.url,
        target: tmp,
        expectedSize: model.sizeBytes,
        onProgress: onProgress,
        cancelToken: cancelToken,
      );

      // Vérifie la taille finale (garde-fou rapide avant le hash long).
      final actualSize = await tmp.length();
      if (_outsideTolerance(actualSize, model.sizeBytes)) {
        await _bestEffortDelete(tmp);
        throw SttDownloadFailed(
          'Taille inattendue : $actualSize octets reçus, '
          '~${model.sizeBytes} attendus.',
        );
      }

      // Vérifie le SHA-256.
      final actualSha = await _sha256OfFile(tmp);
      if (actualSha != model.expectedSha256.toLowerCase()) {
        await _bestEffortDelete(tmp);
        throw SttModelChecksumMismatch(
          'SHA-256 incorrect pour ${model.id}. '
          'Le fichier a été supprimé.',
        );
      }

      // Rename atomique POSIX : remplace l'éventuel fichier existant en une
      // seule syscall.
      await tmp.rename(file.path);
      return file;
    } catch (e) {
      await _bestEffortDelete(tmp);
      if (e is SttException) rethrow;
      throw SttDownloadFailed('Échec du téléchargement : $e');
    }
  }

  /// Supprime le fichier modèle local. Idempotent. À appeler depuis le mode
  /// panique pour libérer l'espace + retirer une trace d'utilisation.
  Future<void> uninstall(SttModel model) async {
    final file = await fileFor(model);
    await _bestEffortDelete(file);
  }

  /// Supprime tous les modèles installés. À appeler depuis le mode panique.
  Future<void> uninstallAll() async {
    final dir = await _modelsDir();
    if (!await dir.exists()) return;
    await for (final entity in dir.list()) {
      try {
        await entity.delete(recursive: true);
      } catch (_) {
        /* best-effort */
      }
    }
  }

  /// Purge les fichiers WAV temporaires de capture qu'un crash aurait pu
  /// laisser dans `getTemporaryDirectory()`. À appeler au démarrage de l'app
  /// **et** depuis le mode panique : la session normale supprime ses propres
  /// WAV via try/finally, ce filet récupère les rares cas pathologiques
  /// (kill système, OOM en plein milieu de la transcription).
  ///
  /// Ne touche rien d'autre dans le répertoire temp (les WAV portent un
  /// préfixe identifiable).
  Future<void> purgeTempCaptures() async {
    try {
      final tmp = await getTemporaryDirectory();
      if (!await tmp.exists()) return;
      await for (final entity in tmp.list()) {
        if (entity is! File) continue;
        final name = entity.path.split(RegExp(r'[\\/]')).last;
        if (name.startsWith('stt_capture_') && name.endsWith('.wav')) {
          await _bestEffortDelete(entity);
        }
      }
    } catch (_) {
      /* best-effort */
    }
  }

  // ---------------------------------------------------------------------
  // Internes
  // ---------------------------------------------------------------------

  Future<Directory> _modelsDir() async {
    final base = await getApplicationSupportDirectory();
    final dir = Directory('${base.path}/stt');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<void> _streamDownload({
    required String url,
    required File target,
    required int expectedSize,
    void Function(SttDownloadProgress progress)? onProgress,
    SttDownloadCancelToken? cancelToken,
  }) async {
    final client = http.Client();
    try {
      final req = http.Request('GET', Uri.parse(url));
      final resp = await client.send(req).timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200) {
        throw SttDownloadFailed('HTTP ${resp.statusCode} sur $url');
      }
      final declared = resp.contentLength ?? expectedSize;

      final sink = target.openWrite();
      var received = 0;
      var lastReport = 0;

      try {
        await for (final chunk in resp.stream) {
          if (cancelToken?.isCancelled ?? false) {
            throw const SttDownloadFailed('Téléchargement annulé.');
          }
          sink.add(chunk);
          received += chunk.length;
          // Throttle des callbacks de progression : au plus 1 / 64 Ko reçus.
          if (onProgress != null && received - lastReport >= 65536) {
            lastReport = received;
            onProgress(
              SttDownloadProgress(
                bytesReceived: received,
                totalBytes: declared,
              ),
            );
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      // Émission finale (100 %).
      if (onProgress != null) {
        onProgress(
          SttDownloadProgress(
            bytesReceived: received,
            totalBytes: declared,
          ),
        );
      }
    } finally {
      client.close();
    }
  }

  Future<String> _sha256OfFile(File file) async {
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString().toLowerCase();
  }

  /// Tolérance ±5 % sur la taille déclarée (HuggingFace LFS peut servir une
  /// version légèrement différente entre redéploiements). La vraie garantie
  /// d'intégrité reste le SHA-256.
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

/// Token d'annulation passable à [SttModelDownloader.ensureInstalled].
/// Pattern volontairement minimaliste pour rester sans dépendance.
class SttDownloadCancelToken {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}
