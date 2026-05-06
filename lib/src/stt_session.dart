import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart' as ph;
import 'package:permission_handler/permission_handler.dart' show Permission;
import 'package:record/record.dart';

import 'speech_to_text.dart';
import 'stt_exceptions.dart';

/// État d'une session de capture / transcription, exposé via
/// [SttSession.stateStream] pour piloter l'UI (icône micro, niveau visible,
/// timer).
enum SttSessionState {
  /// Au repos, prêt à démarrer un nouvel enregistrement.
  idle,

  /// Demande de permission `RECORD_AUDIO` en cours.
  requestingPermission,

  /// Capture micro active.
  recording,

  /// Capture stoppée, transcription Whisper en cours (peut prendre 1-5 s).
  transcribing,

  /// Erreur — l'UI doit afficher le message et permettre une nouvelle tentative.
  error,
}

/// Capture audio depuis le micro, sauvegarde en WAV PCM 16 kHz mono, et
/// transcrit le fichier via [SpeechToText].
///
/// Modèle d'utilisation simple :
/// ```dart
/// final session = SttSession(stt: WhisperGgmlStt.instance);
/// await session.start();
/// // ... utilisateur parle ...
/// final transcription = await session.stopAndTranscribe();
/// session.dispose();
/// ```
///
/// Garanties :
/// - **Aucune persistance** : le fichier WAV est dans `getTemporaryDirectory()`
///   et supprimé automatiquement après transcription (succès comme échec).
///   Aucune trace audio sur disque hors fenêtre de capture.
/// - **Annulation propre** : [cancel] stoppe la capture et supprime le WAV
///   sans transcrire.
/// - **Permission gérée** : [start] déclenche le prompt système si
///   nécessaire ; lève [SttPermissionDenied] si refusé.
/// - **Réutilisable** : une session peut être start/stop/start... ; chaque
///   capture utilise un fichier temporaire unique.
class SttSession {
  SttSession({required SpeechToText stt}) : _stt = stt;

  /// Ouvre la fiche de l'application dans les paramètres système Android.
  /// À appeler quand `SttPermissionDenied` indique un refus permanent —
  /// l'utilisateur ne peut alors réactiver la permission micro qu'en
  /// passant par les Paramètres système.
  ///
  /// Délègue à `permission_handler.openAppSettings()` ; exposé ici pour
  /// que les apps consommatrices (Notes Tech, AI Tech) n'aient pas à
  /// importer directement `permission_handler`.
  ///
  /// Retourne `true` si l'écran de paramètres a pu être ouvert.
  static Future<bool> openAppSettings() => ph.openAppSettings();

  final SpeechToText _stt;
  final AudioRecorder _recorder = AudioRecorder();
  final StreamController<SttSessionState> _stateCtrl =
      StreamController<SttSessionState>.broadcast();

  SttSessionState _state = SttSessionState.idle;
  String? _activeWavPath;
  DateTime? _startedAt;

  /// État courant. Synchronisé avec [stateStream].
  SttSessionState get state => _state;

  /// Stream broadcast d'évolution d'état. Toujours souscrit en `listen` après
  /// création — la première valeur n'est pas re-jouée pour les late
  /// subscribers (broadcast).
  Stream<SttSessionState> get stateStream => _stateCtrl.stream;

  /// Durée écoulée depuis le début de la capture. Utile pour afficher un
  /// timer dans l'UI. Renvoie `Duration.zero` si pas en capture.
  Duration get elapsed {
    final start = _startedAt;
    if (start == null || _state != SttSessionState.recording) {
      return Duration.zero;
    }
    return DateTime.now().difference(start);
  }

  /// Démarre la capture. Demande la permission `RECORD_AUDIO` si nécessaire.
  ///
  /// Lève [SttPermissionDenied] si refusée, [SttRecordingFailed] si le HW
  /// n'est pas disponible (autre app sur le micro, mode économie).
  Future<void> start() async {
    if (_state == SttSessionState.recording ||
        _state == SttSessionState.transcribing) {
      return; // déjà en cours, idempotent
    }

    _emit(SttSessionState.requestingPermission);
    final granted = await _ensureMicPermission();
    if (!granted) {
      _emit(SttSessionState.error);
      throw const SttPermissionDenied(
        'Permission micro refusée par l\'utilisateur.',
      );
    }

    final path = await _newTempWavPath();
    try {
      await _recorder.start(
        const RecordConfig(
          // PCM 16-bit signed → format natif consommé par whisper.cpp.
          encoder: AudioEncoder.wav,
          sampleRate: 16000,
          numChannels: 1,
          // Réduction de bruit + AGC : améliorent significativement la
          // transcription en intérieur (pièce vide, écho léger).
          noiseSuppress: true,
          autoGain: true,
        ),
        path: path,
      );
      _activeWavPath = path;
      _startedAt = DateTime.now();
      _emit(SttSessionState.recording);
    } catch (e) {
      _emit(SttSessionState.error);
      await _safeDelete(path);
      throw SttRecordingFailed('Démarrage capture impossible : $e');
    }
  }

  /// Stoppe la capture et transcrit le WAV. Le fichier est supprimé après,
  /// que la transcription réussisse ou non.
  ///
  /// Si aucune capture n'est en cours, retourne immédiatement une
  /// [SttTranscription] vide.
  ///
  /// [language] (optionnel) force la langue côté Whisper. Sinon, utilise
  /// la langue par défaut du modèle chargé.
  Future<SttTranscription> stopAndTranscribe({String? language}) async {
    if (_state != SttSessionState.recording) {
      return const SttTranscription(
        text: '',
        segments: [],
        detectedLanguage: '',
        duration: Duration.zero,
      );
    }

    final path = _activeWavPath;
    _activeWavPath = null;
    _startedAt = null;

    try {
      await _recorder.stop();
    } catch (e) {
      _emit(SttSessionState.error);
      await _safeDelete(path);
      throw SttRecordingFailed('Arrêt capture impossible : $e');
    }

    if (path == null || !await File(path).exists()) {
      _emit(SttSessionState.idle);
      throw const SttRecordingFailed(
        'Aucun fichier audio produit par la capture.',
      );
    }

    _emit(SttSessionState.transcribing);
    try {
      final result = await _stt.transcribeFile(path, language: language);
      _emit(SttSessionState.idle);
      return result;
    } finally {
      await _safeDelete(path);
    }
  }

  /// Annule la capture sans transcrire. Le WAV temporaire est supprimé.
  Future<void> cancel() async {
    if (_state != SttSessionState.recording) return;
    final path = _activeWavPath;
    _activeWavPath = null;
    _startedAt = null;
    try {
      await _recorder.stop();
    } catch (_) {
      /* best-effort */
    }
    await _safeDelete(path);
    _emit(SttSessionState.idle);
  }

  /// Libère les ressources (controller de stream + recorder natif).
  /// À appeler dans le `dispose()` de l'écran qui possède la session.
  Future<void> dispose() async {
    await cancel();
    await _recorder.dispose();
    await _stateCtrl.close();
  }

  // ---------------------------------------------------------------------
  // Internes
  // ---------------------------------------------------------------------

  void _emit(SttSessionState newState) {
    _state = newState;
    if (!_stateCtrl.isClosed) {
      _stateCtrl.add(newState);
    }
  }

  Future<bool> _ensureMicPermission() async {
    // 1) `record` propose `hasPermission()` qui déclenche le prompt système
    //    si la permission n'est pas encore décidée. Voie rapide.
    final viaRecorder = await _recorder.hasPermission();
    if (viaRecorder) return true;

    // 2) Voie permission_handler pour distinguer denied vs permanentlyDenied.
    //    En cas de "permanentlyDenied", l'utilisateur a coché "Ne plus
    //    demander" — l'unique recours est d'ouvrir les paramètres système.
    //    On lève une exception spécifique pour que l'UI guide l'utilisateur.
    final status = await Permission.microphone.request();
    if (status.isGranted) return true;
    if (status.isPermanentlyDenied) {
      throw const SttPermissionDenied(
        'Permission micro refusée définitivement. '
        'Ouvrez les paramètres pour la réactiver.',
        permanently: true,
      );
    }
    return false;
  }

  Future<String> _newTempWavPath() async {
    final dir = await getTemporaryDirectory();
    final ts = DateTime.now().millisecondsSinceEpoch;
    return '${dir.path}/stt_capture_$ts.wav';
  }

  Future<void> _safeDelete(String? path) async {
    if (path == null) return;
    try {
      final f = File(path);
      if (await f.exists()) await f.delete();
    } catch (_) {
      /* best-effort */
    }
  }
}
