import Foundation

/// Mac wording for the strings that tell the user to "tap": on Mac Catalyst
/// `LocalizationStore` reads these first, so the same key says "click" there.
/// Every language overrides the same keys (`StringsCompletenessTests`).
enum ClickStrings {
    static func table(for language: AppLanguage) -> [L10nKey: String] {
        switch language {
        case .english: en
        case .german: de
        case .spanish: es
        case .french: fr
        case .italian: it
        case .dutch: nl
        case .portuguese: pt
        case .slovene: sl
        case .thai: th
        case .chineseSimplified: zhHans
        case .chineseTraditional: zhHant
        }
    }

    // English
    static let en: [L10nKey: String] = [
        .native_editor_media_empty: "Empty · click to add",
        .native_editor_media_upload_stopped: "Upload failed · click to retry",
        .editor_sync_save_failed: "Couldn't save · click to retry",
        .editor_sync_save_failed_a11y: "Couldn't save. Click to retry.",
        .editor_conflict_pill: "Sync conflict · click to review",
        .editor_conflict_pill_a11y: "Sync conflict. Click to review.",
        .editor_image_external: "External image · click to load",
        .editor_image_external_a11y: "External image from %@. Click to load.",
        .editor_video_external: "External video · click to load",
        .editor_video_external_a11y: "External video from %@. Click to load.",
        .editor_attachment_failed_retry: "Couldn't download · Click to retry",
    ]

    // German
    static let de: [L10nKey: String] = [
        .native_editor_media_empty: "Leer · zum Hinzufügen klicken",
        .native_editor_media_upload_stopped: "Hochladen fehlgeschlagen · zum Wiederholen klicken",
        .editor_sync_save_failed: "Speichern fehlgeschlagen · zum Wiederholen klicken",
        .editor_sync_save_failed_a11y: "Speichern fehlgeschlagen. Zum Wiederholen klicken.",
        .editor_conflict_pill: "Synchronisierungskonflikt · zum Prüfen klicken",
        .editor_conflict_pill_a11y: "Synchronisierungskonflikt. Zum Prüfen klicken.",
        .editor_image_external: "Externes Bild · Zum Laden klicken",
        .editor_image_external_a11y: "Externes Bild von %@. Zum Laden klicken.",
        .editor_video_external: "Externes Video · Zum Laden klicken",
        .editor_video_external_a11y: "Externes Video von %@. Zum Laden klicken.",
        .editor_attachment_failed_retry: "Download fehlgeschlagen · Zum Wiederholen klicken",
    ]

    // Spanish
    static let es: [L10nKey: String] = [
        .native_editor_media_empty: "Vacío · haz clic para añadir",
        .native_editor_media_upload_stopped: "Error al subir · haz clic para reintentar",
        .editor_sync_save_failed: "No se pudo guardar · haz clic para reintentar",
        .editor_sync_save_failed_a11y: "No se pudo guardar. Haz clic para reintentar.",
        .editor_conflict_pill: "Conflicto de sincronización · haz clic para revisar",
        .editor_conflict_pill_a11y: "Conflicto de sincronización. Haz clic para revisar.",
        .editor_image_external: "Imagen externa · Haz clic para cargar",
        .editor_image_external_a11y: "Imagen externa de %@. Haz clic para cargar.",
        .editor_video_external: "Video externo · Haz clic para cargar",
        .editor_video_external_a11y: "Video externo de %@. Haz clic para cargar.",
        .editor_attachment_failed_retry: "No se pudo descargar · Haz clic para reintentar",
    ]

    // French
    static let fr: [L10nKey: String] = [
        .native_editor_media_empty: "Vide · cliquez pour ajouter",
        .native_editor_media_upload_stopped: "Échec de l’envoi · cliquez pour réessayer",
        .editor_sync_save_failed: "Impossible d’enregistrer · cliquez pour réessayer",
        .editor_sync_save_failed_a11y: "Impossible d’enregistrer. Cliquez pour réessayer.",
        .editor_conflict_pill: "Conflit de synchronisation · cliquer pour vérifier",
        .editor_conflict_pill_a11y: "Conflit de synchronisation. Cliquer pour vérifier.",
        .editor_image_external: "Image externe · Cliquez pour charger",
        .editor_image_external_a11y: "Image externe depuis %@. Cliquez pour charger.",
        .editor_video_external: "Vidéo externe · Cliquez pour charger",
        .editor_video_external_a11y: "Vidéo externe depuis %@. Cliquez pour charger.",
        .editor_attachment_failed_retry: "Échec du téléchargement · Cliquez pour réessayer",
    ]

    // Italian
    static let it: [L10nKey: String] = [
        .native_editor_media_empty: "Vuoto · fai clic per aggiungere",
        .native_editor_media_upload_stopped: "Caricamento non riuscito · fai clic per riprovare",
        .editor_sync_save_failed: "Impossibile salvare · fai clic per riprovare",
        .editor_sync_save_failed_a11y: "Impossibile salvare. Fai clic per riprovare.",
        .editor_conflict_pill: "Conflitto di sincronizzazione · fai clic per rivedere",
        .editor_conflict_pill_a11y: "Conflitto di sincronizzazione. Fai clic per rivedere.",
        .editor_image_external: "Immagine esterna · Fai clic per caricare",
        .editor_image_external_a11y: "Immagine esterna da %@. Fai clic per caricare.",
        .editor_video_external: "Video esterno · Fai clic per caricare",
        .editor_video_external_a11y: "Video esterno da %@. Fai clic per caricare.",
        .editor_attachment_failed_retry: "Download non riuscito · Fai clic per riprovare",
    ]

    // Dutch
    static let nl: [L10nKey: String] = [
        .native_editor_media_empty: "Leeg · klik om toe te voegen",
        .native_editor_media_upload_stopped: "Uploaden mislukt · klik om opnieuw te proberen",
        .editor_sync_save_failed: "Opslaan mislukt · klik om opnieuw te proberen",
        .editor_sync_save_failed_a11y: "Opslaan mislukt. Klik om opnieuw te proberen.",
        .editor_conflict_pill: "Synchronisatieconflict · klik om te bekijken",
        .editor_conflict_pill_a11y: "Synchronisatieconflict. Klik om te bekijken.",
        .editor_image_external: "Externe afbeelding · Klik om te laden",
        .editor_image_external_a11y: "Externe afbeelding van %@. Klik om te laden.",
        .editor_video_external: "Externe video · Klik om te laden",
        .editor_video_external_a11y: "Externe video van %@. Klik om te laden.",
        .editor_attachment_failed_retry: "Downloaden mislukt · Klik om opnieuw te proberen",
    ]

    // Portuguese
    static let pt: [L10nKey: String] = [
        .native_editor_media_empty: "Vazio · clique para adicionar",
        .native_editor_media_upload_stopped: "Falha no envio · clique para tentar de novo",
        .editor_sync_save_failed: "Não foi possível guardar · clique para tentar novamente",
        .editor_sync_save_failed_a11y: "Não foi possível guardar. Clique para tentar novamente.",
        .editor_conflict_pill: "Conflito de sincronização · clique para revisar",
        .editor_conflict_pill_a11y: "Conflito de sincronização. Clique para revisar.",
        .editor_image_external: "Imagem externa · Clique para carregar",
        .editor_image_external_a11y: "Imagem externa de %@. Clique para carregar.",
        .editor_video_external: "Vídeo externo · Clique para carregar",
        .editor_video_external_a11y: "Vídeo externo de %@. Clique para carregar.",
        .editor_attachment_failed_retry: "Falha na transferência · Clique para tentar de novo",
    ]

    // Slovene
    static let sl: [L10nKey: String] = [
        .native_editor_media_empty: "Prazno · kliknite za dodajanje",
        .native_editor_media_upload_stopped: "Nalaganje ni uspelo · kliknite za ponovni poskus",
        .editor_sync_save_failed: "Ni bilo mogoče shraniti · kliknite za ponovni poskus",
        .editor_sync_save_failed_a11y: "Ni bilo mogoče shraniti. Kliknite za ponovni poskus.",
        .editor_conflict_pill: "Konflikt sinhronizacije · kliknite za pregled",
        .editor_conflict_pill_a11y: "Konflikt sinhronizacije. Kliknite za pregled.",
        .editor_image_external: "Zunanja slika · Kliknite za nalaganje",
        .editor_image_external_a11y: "Zunanja slika z %@. Kliknite za nalaganje.",
        .editor_video_external: "Zunanji video · Kliknite za nalaganje",
        .editor_video_external_a11y: "Zunanji video z %@. Kliknite za nalaganje.",
        .editor_attachment_failed_retry: "Prenos ni uspel · Kliknite za ponoven poskus",
    ]

    // Thai
    static let th: [L10nKey: String] = [
        .native_editor_media_empty: "ว่าง · คลิกเพื่อเพิ่ม",
        .native_editor_media_upload_stopped: "อัปโหลดไม่สำเร็จ · คลิกเพื่อลองอีกครั้ง",
        .editor_sync_save_failed: "บันทึกไม่ได้ · คลิกเพื่อลองใหม่",
        .editor_sync_save_failed_a11y: "บันทึกไม่ได้ คลิกเพื่อลองใหม่",
        .editor_conflict_pill: "ข้อขัดแย้งการซิงค์ · คลิกเพื่อตรวจสอบ",
        .editor_conflict_pill_a11y: "ข้อขัดแย้งการซิงค์ คลิกเพื่อตรวจสอบ",
        .editor_image_external: "รูปภาพภายนอก · คลิกเพื่อโหลด",
        .editor_image_external_a11y: "รูปภาพภายนอกจาก %@ คลิกเพื่อโหลด",
        .editor_video_external: "วิดีโอภายนอก · คลิกเพื่อโหลด",
        .editor_video_external_a11y: "วิดีโอภายนอกจาก %@ คลิกเพื่อโหลด",
        .editor_attachment_failed_retry: "ดาวน์โหลดไม่สำเร็จ · คลิกเพื่อลองใหม่",
    ]

    // Simplified Chinese: Apple's macOS word for click is 点按, which some base strings already use.
    static let zhHans: [L10nKey: String] = [
        .native_editor_media_empty: "空 · 点按以添加",
        .native_editor_media_upload_stopped: "上传失败 · 点按重试",
        .editor_sync_save_failed: "无法保存 · 点按以重试",
        .editor_sync_save_failed_a11y: "无法保存。点按以重试。",
        .editor_conflict_pill: "同步冲突 · 点按查看",
        .editor_conflict_pill_a11y: "同步冲突。点按查看。",
        .editor_image_external: "外部图片 · 点按加载",
        .editor_image_external_a11y: "来自 %@ 的外部图片。点按加载。",
        .editor_video_external: "外部视频 · 点按加载",
        .editor_video_external_a11y: "来自 %@ 的外部视频。点按加载。",
        .editor_attachment_failed_retry: "下载失败 · 点按重试",
    ]

    // Traditional Chinese
    static let zhHant: [L10nKey: String] = [
        .native_editor_media_empty: "空白 · 按一下以加入",
        .native_editor_media_upload_stopped: "上傳失敗 · 按一下重試",
        .editor_sync_save_failed: "無法儲存 · 按一下以重試",
        .editor_sync_save_failed_a11y: "無法儲存。按一下以重試。",
        .editor_conflict_pill: "同步衝突 · 按一下查看",
        .editor_conflict_pill_a11y: "同步衝突。按一下查看。",
        .editor_image_external: "外部圖片 · 按一下載入",
        .editor_image_external_a11y: "來自 %@ 的外部圖片。按一下載入。",
        .editor_video_external: "外部影片 · 按一下載入",
        .editor_video_external_a11y: "來自 %@ 的外部影片。按一下載入。",
        .editor_attachment_failed_retry: "下載失敗 · 按一下重試",
    ]
}
