// `whisper_ggml_plus` est un fork actif de `whisper_ggml` qui isole la
// dépendance ffmpeg dans un companion optionnel (non installé). API
// publique identique : on n'a qu'à changer l'import.
import 'package:whisper_ggml_plus/whisper_ggml_plus.dart' as ggml;

import 'speech_to_text.dart';
import 'stt_exceptions.dart';
import 'stt_model.dart';
import 'stt_model_downloader.dart';

/// Implémentation [SpeechToText] basée sur le package `whisper_ggml` 1.7.x
/// qui wrappe whisper.cpp en natif.
///
/// Décisions clés :
/// - On utilise l'API bas-niveau `Whisper(...).transcribe(modelPath: ...)` qui
///   accepte un chemin custom. On évite `WhisperController` qui force un
///   chemin `<support>/ggml-<name>.bin` peu pratique pour notre catalogue
///   (`whisper-base-q5_1`).
/// - Le modèle est résolu via [SttModelDownloader.fileFor] : nos
///   garanties d'intégrité (SHA-256, atomicité) restent en main.
/// - Mapping interne `SttModel → WhisperModel` : on choisit le `WhisperModel`
///   le plus proche pour les rares paramètres qui en dépendent côté natif
///   (ex. tokenizer). Pour `tiny*` → `WhisperModel.tiny`, pour `base*` →
///   `WhisperModel.base`. Les variantes quantisées (q5_1) partagent le même
///   tokenizer que la base float.
///
/// Concurrence : un seul appel `transcribe` à la fois est supporté par le
/// moteur natif. Le wrapper sérialise les appels via un Future-chain pour
/// éviter les crash JNI.
class WhisperGgmlStt implements SpeechToText {
  WhisperGgmlStt._();
  static final WhisperGgmlStt instance = WhisperGgmlStt._();

  ggml.Whisper? _whisper;
  SttModel? _loadedModel;
  String? _modelPath;
  Future<void> _runChain = Future.value();
  Future<void>? _initInFlight;

  @override
  bool get isInitialized => _whisper != null;

  @override
  SttModel? get loadedModel => _loadedModel;

  @override
  Future<void> initialize(SttModel model) {
    // Idempotent : même modèle déjà chargé → no-op.
    if (_loadedModel?.id == model.id && _whisper != null) {
      return Future.value();
    }
    // Mutex : deux appels concurrents partagent la même Future. Évite la
    // double allocation native (qui crash JNI sur certains devices).
    final pending = _initInFlight;
    if (pending != null) return pending;

    final fresh = _doInitialize(model);
    _initInFlight = fresh;
    return fresh.whenComplete(() {
      if (identical(_initInFlight, fresh)) _initInFlight = null;
    });
  }

  Future<void> _doInitialize(SttModel model) async {
    // Si un autre modèle était chargé, on libère d'abord.
    await dispose();

    final file = await SttModelDownloader.instance.fileFor(model);
    if (!await file.exists()) {
      throw SttModelMissing(
        'Modèle "${model.id}" introuvable à ${file.path}. '
        'Appeler SttModelDownloader.ensureInstalled() avant initialize().',
      );
    }

    // Vérification SHA-256 avant chargement : empêche un attaquant qui
    // remplace le .bin par un binaire ggml malveillant entre deux runs.
    final installed = await SttModelDownloader.instance.isInstalled(model);
    if (!installed) {
      throw SttModelChecksumMismatch(
        'Le fichier "${file.path}" ne correspond plus au SHA-256 attendu '
        'pour le modèle "${model.id}". Réinstallation requise.',
      );
    }

    try {
      _whisper = ggml.Whisper(model: _ggmlModelFor(model));
      _modelPath = file.path;
      _loadedModel = model;
    } catch (e) {
      _whisper = null;
      _modelPath = null;
      _loadedModel = null;
      throw SttEngineUnavailable(
        'Initialisation Whisper échouée pour "${model.id}" : $e',
      );
    }
  }

  @override
  Future<SttTranscription> transcribeFile(
    String audioPath, {
    String? language,
  }) {
    if (_whisper == null || _modelPath == null || _loadedModel == null) {
      throw const SttEngineUnavailable(
        'Moteur non initialisé. Appeler initialize() d\'abord.',
      );
    }
    // Sérialisation des appels : whisper.cpp n'est pas thread-safe sur le
    // même contexte. On chaîne via un Future pour éviter les crash JNI.
    final next = _runChain.then(
      (_) => _doTranscribe(audioPath, language: language),
    );
    _runChain = next.then((_) {}, onError: (_) {});
    return next;
  }

  Future<SttTranscription> _doTranscribe(
    String audioPath, {
    String? language,
  }) async {
    final whisper = _whisper!;
    final modelPath = _modelPath!;
    final lang = language ?? _loadedModel!.language;

    try {
      final result = await whisper.transcribe(
        transcribeRequest: ggml.TranscribeRequest(
          audio: audioPath,
          language: lang,
          isTranslate: false,
          isNoTimestamps: false,
        ),
        modelPath: modelPath,
      );
      return _toSttTranscription(result, fallbackLang: lang);
    } on SttException {
      rethrow;
    } catch (e) {
      throw SttTranscriptionFailed('Échec transcription : $e');
    }
  }

  @override
  Future<void> dispose() async {
    // Le package whisper_ggml ne semble pas exposer un dispose explicite ;
    // on relâche les références pour que le GC libère les natifs au prochain
    // cycle. À adapter si une méthode dispose() est ajoutée upstream.
    _whisper = null;
    _modelPath = null;
    _loadedModel = null;
  }

  // ---------------------------------------------------------------------
  // Mapping interne SttModel ↔ WhisperModel
  // ---------------------------------------------------------------------

  ggml.WhisperModel _ggmlModelFor(SttModel model) {
    final id = model.id.toLowerCase();
    if (id.startsWith('whisper-tiny')) return ggml.WhisperModel.tiny;
    if (id.startsWith('whisper-base')) return ggml.WhisperModel.base;
    if (id.startsWith('whisper-small')) return ggml.WhisperModel.small;
    // Par défaut : tiny (fallback sûr, gère même les modèles inconnus).
    return ggml.WhisperModel.tiny;
  }

  /// Convertit la réponse opaque de `whisper_ggml_plus` en notre
  /// [SttTranscription].
  ///
  /// Forme attendue (validée à la lecture du source du package 1.5.2) :
  /// `WhisperTranscribeResponse { String text, List<WhisperTranscribeSegment>? segments }`
  /// où `WhisperTranscribeSegment { Duration fromTs, Duration toTs, String text }`.
  ///
  /// Le duck typing reste là pour amortir une éventuelle montée de version
  /// qui ajouterait des champs ; le shape obligatoire (`text`, `segments`,
  /// `fromTs`/`toTs`/`text`) est verrouillé par l'API publique du package.
  /// Pas de champ `language` côté package : on conserve toujours la langue
  /// demandée comme `detectedLanguage`.
  SttTranscription _toSttTranscription(
    dynamic result, {
    required String fallbackLang,
  }) {
    final rawSegments = (result.segments as List?) ?? const [];
    final segments = <SttSegment>[];
    for (final dynamic s in rawSegments) {
      // `fromTs` / `toTs` sont déjà des `Duration` côté package (factory
      // `_durationFromInt` côté package convertit l'int wire-format en
      // Duration au moment du fromJson). Pas de cast num → Duration.
      segments.add(
        SttSegment(
          text: (s.text as String).trim(),
          start: s.fromTs as Duration,
          end: s.toTs as Duration,
        ),
      );
    }
    final lastEnd = segments.isNotEmpty ? segments.last.end : Duration.zero;
    return SttTranscription(
      text: (result.text as String).trim(),
      segments: segments,
      detectedLanguage: fallbackLang,
      duration: lastEnd,
    );
  }
}
