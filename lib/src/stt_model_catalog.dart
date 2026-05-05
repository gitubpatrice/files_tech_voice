import 'stt_model.dart';

/// Catalogue statique des **modèles recommandés**. Liste de défaut, pas
/// liste exhaustive — n'importe quel [SttModel] valide construit à la main
/// peut être passé à [SttModelDownloader.ensureInstalled] et à
/// [SpeechToText.initialize]. Le catalogue est juste une commodité pour
/// l'UI standard.
///
/// Source upstream : [ggerganov/whisper.cpp on HuggingFace](
/// https://huggingface.co/ggerganov/whisper.cpp).
///
/// Les checksums sont calculés via :
/// ```
/// curl -L -O https://huggingface.co/ggerganov/whisper.cpp/resolve/main/<file>.bin
/// sha256sum <file>.bin
/// ```
///
/// **Mettre à jour le hash en cas de re-publication upstream** : si le hash
/// du serveur change, [SttModelDownloader] refusera le nouveau fichier
/// (sécurité by design, pas un bug). Bumper le hash ici dans le même
/// commit que la mise à jour.
abstract final class SttModelCatalog {
  /// Modèle recommandé par défaut : qualité française correcte, taille
  /// raisonnable (57 Mo), tourne sans souci sur S9 (4 Go RAM, 2018).
  ///
  /// Source : `ggml-base-q5_1.bin` (quantization q5_1, multilingue, base).
  static const SttModel whisperBaseQ5 = SttModel(
    id: 'whisper-base-q5_1',
    displayName: 'Whisper Base (multilingue, 57 Mo)',
    url:
        'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base-q5_1.bin',
    expectedSha256:
        '422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898',
    sizeBytes: 59700000,
    language: 'auto',
    notes:
        'Recommandé. Bonne qualité française, ~3 s pour 5 s d\'audio sur '
        'téléphone milieu de gamme.',
  );

  /// Modèle léger : 32 Mo, deux fois plus rapide mais qualité française
  /// inférieure. À proposer en option pour téléphones à faible RAM.
  ///
  /// Source : `ggml-tiny-q5_1.bin`.
  static const SttModel whisperTinyQ5 = SttModel(
    id: 'whisper-tiny-q5_1',
    displayName: 'Whisper Tiny (multilingue, 32 Mo)',
    url:
        'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-tiny-q5_1.bin',
    expectedSha256:
        'be07e048e1e599ad46341c8d2a135645097a538221678b7acdd1b1919c6e1b21',
    sizeBytes: 32200000,
    language: 'auto',
    notes:
        'Léger et rapide, mais qualité française approximative. Pour '
        'téléphones bas de gamme ou prises rapides.',
  );

  /// Tous les modèles connus, dans l'ordre conseillé d'affichage UI.
  static const List<SttModel> all = [whisperBaseQ5, whisperTinyQ5];

  /// Modèle par défaut au premier lancement. Si la promesse "qualité
  /// française" est sacrée pour Notes Tech, garder `base`.
  static SttModel get defaultModel => whisperBaseQ5;

  /// Lookup par id. Retourne `null` si l'id n'existe pas (modèle retiré
  /// d'une release future, vieille préférence utilisateur).
  static SttModel? byId(String id) {
    for (final m in all) {
      if (m.id == id) return m;
    }
    return null;
  }
}
