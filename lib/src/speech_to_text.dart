import 'stt_model.dart';

/// Résultat d'une transcription : texte concaténé + segments horodatés.
///
/// Les segments sont utiles pour le futur affichage karaoké / surlignage,
/// même si l'UI v0.6 n'affiche que [text].
class SttTranscription {
  const SttTranscription({
    required this.text,
    required this.segments,
    required this.detectedLanguage,
    required this.duration,
  });

  /// Texte transcrit, concaténation propre des segments avec espaces.
  final String text;

  /// Segments avec timing (utile pour future UX karaoké / scroll auto).
  final List<SttSegment> segments;

  /// Code langue détecté par Whisper (`'fr'`, `'en'`, `'auto'`...).
  final String detectedLanguage;

  /// Durée totale audio transcrit. Permet de calculer un débit (caractères
  /// par seconde audio) pour télémétrie locale uniquement.
  final Duration duration;

  bool get isEmpty => text.trim().isEmpty;
}

/// Segment temporel d'une transcription. `start`/`end` exprimés depuis le
/// début de l'audio fourni.
class SttSegment {
  const SttSegment({
    required this.text,
    required this.start,
    required this.end,
  });

  final String text;
  final Duration start;
  final Duration end;
}

/// Interface stable du moteur de transcription on-device.
///
/// Elle isole les apps consommatrices (Notes Tech, AI Tech) de
/// l'implémentation concrète (whisper_ggml aujourd'hui, sherpa_onnx ou FFI
/// fait main demain). Toute API supplémentaire doit d'abord être justifiée
/// puis ajoutée ici — pas de leak d'API spécifique au moteur.
///
/// Cycle de vie :
/// 1. [initialize] avec un [SttModel] préalablement installé via
///    [SttModelDownloader]. Idempotent : double appel = no-op si même modèle.
/// 2. N appels à [transcribeFile].
/// 3. [dispose] libère le contexte natif (mémoire, lib).
abstract class SpeechToText {
  /// `true` après [initialize] réussie, `false` après [dispose] ou avant.
  bool get isInitialized;

  /// Modèle actuellement chargé, ou `null` si non initialisé.
  SttModel? get loadedModel;

  /// Charge le modèle natif. Lève [SttModelMissing] si le fichier n'existe
  /// pas, [SttModelChecksumMismatch] si le SHA-256 ne correspond plus,
  /// [SttEngineUnavailable] si la lib native ne démarre pas.
  Future<void> initialize(SttModel model);

  /// Transcrit un fichier audio. Format attendu : WAV PCM 16-bit mono à
  /// 16 kHz. D'autres formats peuvent fonctionner selon le moteur, mais
  /// la garantie de comportement n'est donnée que pour ce format.
  ///
  /// [language] force un code ISO 639-1 (`'fr'`, `'en'`...). Si omis,
  /// utilise la langue du modèle (auto-détection si multilingue).
  ///
  /// Lève [SttTranscriptionFailed] sur erreur de décodage / OOM / timeout.
  Future<SttTranscription> transcribeFile(
    String audioPath, {
    String? language,
  });

  /// Libère les ressources natives. Idempotent.
  Future<void> dispose();
}
