/// Métadonnées d'un modèle de transcription Whisper distribué publiquement.
///
/// Le contenu est immuable : un changement de hash = un nouveau modèle =
/// une nouvelle entrée dans le catalogue (pas de mutation en place).
///
/// `expectedSha256` est vérifié systématiquement après téléchargement et
/// avant chaque chargement par le moteur — un fichier altéré (par un
/// MITM, une corruption disque, un ramsomware) lève
/// [SttModelChecksumMismatch] et est supprimé.
class SttModel {
  const SttModel({
    required this.id,
    required this.displayName,
    required this.url,
    required this.expectedSha256,
    required this.sizeBytes,
    required this.language,
    required this.notes,
  });

  /// Identifiant stable utilisé comme nom de fichier (`<id>.bin`) et clé
  /// de préférence. Doit être ASCII, sans espace, kebab-case.
  final String id;

  /// Nom affichable à l'utilisateur. Exemple : "Whisper Base (FR, 57 Mo)".
  final String displayName;

  /// URL HTTPS de téléchargement direct. Doit servir le binaire ggml brut
  /// (pas un wrapper HTML). Hosting recommandé : HuggingFace.
  final String url;

  /// SHA-256 attendu en hex minuscule (64 caractères). Vérifié après
  /// téléchargement complet et avant chaque ouverture du modèle.
  final String expectedSha256;

  /// Taille attendue en octets. Affichée dans l'UI de téléchargement et
  /// vérifiée comme garde-fou (si l'octet 0 du download fait déjà 1 Mo
  /// avec un checksum bidon, on coupe court).
  final int sizeBytes;

  /// Code langue ISO 639-1 que le modèle gère le mieux. `'auto'` pour
  /// laisser Whisper détecter (multilingue).
  final String language;

  /// Texte court d'aide affiché sous le nom : qualité, RAM, latence S9.
  final String notes;

  /// Nom de fichier local. La logique de chemin complet est concentrée
  /// dans [SttModelDownloader.fileFor] pour rester cohérente.
  ///
  /// Défense en profondeur : valide que `id` matche `^[a-z0-9_-]+$` — un
  /// id contenant `/`, `..` ou des caractères Unicode ne pourrait pas
  /// échapper du dossier modèles. Le catalogue actuel est in-process donc
  /// le risque est nul, mais cette barrière protège un futur scénario où
  /// un modèle serait construit depuis une source externe (préférences
  /// utilisateur, JSON distant).
  String get fileName {
    if (!_safeIdPattern.hasMatch(id)) {
      throw ArgumentError(
        'SttModel.id "$id" invalide : attendu kebab-case ASCII '
        '(^[a-z0-9_-]+\$).',
      );
    }
    return '$id.bin';
  }

  static final RegExp _safeIdPattern = RegExp(r'^[a-z0-9_-]+$');
}
