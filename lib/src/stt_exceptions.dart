/// Exception de base pour le module Speech-to-Text.
///
/// Les erreurs spécifiques héritent de cette classe pour permettre un
/// `catch (SttException e)` global au niveau UI tout en distinguant les cas
/// via `is`/`switch`.
sealed class SttException implements Exception {
  const SttException(this.message);

  final String message;

  @override
  String toString() => '$runtimeType: $message';
}

/// Le modèle de transcription n'est pas (ou plus) installé localement.
/// L'UI doit proposer le téléchargement via [SttModelDownloader].
final class SttModelMissing extends SttException {
  const SttModelMissing(super.message);
}

/// Le checksum SHA-256 du fichier téléchargé ne correspond pas à celui
/// attendu dans le catalogue. Le fichier est considéré comme corrompu /
/// piégé et a été supprimé.
final class SttModelChecksumMismatch extends SttException {
  const SttModelChecksumMismatch(super.message);
}

/// Permission `RECORD_AUDIO` refusée par l'utilisateur ou le système
/// (politique d'entreprise, profil restreint).
///
/// [permanently] distingue les deux cas observables :
/// - `false` : refus simple (l'utilisateur peut être re-promptable).
/// - `true` : refus définitif (option « Ne plus demander » cochée). Le
///   recours unique est d'ouvrir les paramètres système — l'UI doit
///   proposer un bouton dédié plutôt que de retenter le prompt qui
///   serait silencieusement ignoré par Android.
final class SttPermissionDenied extends SttException {
  const SttPermissionDenied(super.message, {this.permanently = false});

  final bool permanently;
}

/// Le moteur de transcription n'a pas pu être initialisé (lib native
/// manquante, modèle illisible, mémoire insuffisante).
final class SttEngineUnavailable extends SttException {
  const SttEngineUnavailable(super.message);
}

/// Erreur pendant la capture micro (HW indisponible, autre app monopolise
/// le micro, interruption appel).
final class SttRecordingFailed extends SttException {
  const SttRecordingFailed(super.message);
}

/// Erreur pendant la transcription (audio illisible, timeout, OOM dans
/// l'isolate Whisper).
final class SttTranscriptionFailed extends SttException {
  const SttTranscriptionFailed(super.message);
}

/// Erreur réseau pendant le téléchargement du modèle.
final class SttDownloadFailed extends SttException {
  const SttDownloadFailed(super.message);
}
