/// Files Tech — module Speech-to-Text on-device.
///
/// API publique stable : si tu utilises uniquement les exports listés ici,
/// les évolutions internes (changement de moteur Whisper, refactor isolate,
/// etc.) ne casseront pas le code consommateur.
///
/// Usage minimal :
/// ```dart
/// import 'package:files_tech_voice/files_tech_voice.dart';
///
/// // 1. Choisir un modèle dans le catalogue.
/// final model = SttModelCatalog.defaultModel;
///
/// // 2. S'assurer qu'il est installé localement (download + SHA-256).
/// await SttModelDownloader.instance.ensureInstalled(
///   model,
///   onProgress: (p) => print('${(p.fraction * 100).toStringAsFixed(0)}%'),
/// );
///
/// // 3. Initialiser le moteur.
/// final stt = WhisperGgmlStt.instance;
/// await stt.initialize(model);
///
/// // 4. Capturer + transcrire.
/// final session = SttSession(stt: stt);
/// await session.start();
/// // ... utilisateur parle ...
/// final result = await session.stopAndTranscribe(language: 'fr');
/// print(result.text);
///
/// // 5. Nettoyage.
/// await session.dispose();
/// ```
library files_tech_voice;

export 'src/speech_to_text.dart';
export 'src/stt_exceptions.dart';
export 'src/stt_model.dart';
export 'src/stt_model_catalog.dart' show SttModelCatalog;
export 'src/stt_model_downloader.dart'
    show SttDownloadCancelToken, SttDownloadProgress, SttModelDownloader;
export 'src/stt_model_importer.dart'
    show SttImportProgress, SttModelImporter;
export 'src/stt_session.dart';
export 'src/whisper_ggml_stt.dart' show WhisperGgmlStt;
