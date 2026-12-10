import Sparkle
import SwiftUI

/// Les mises à jour de l'app, lues depuis le flux publié par GitHub Pages.
///
/// L'adresse du flux et la clé publique qui signe chaque version vivent dans `Info.plist`
/// (`SUFeedURL`, `SUPublicEDKey`) : rien ici ne change si l'une ou l'autre déménage. Sparkle
/// vérifie une fois par jour de lui-même (`SUEnableAutomaticChecks`), et le menu de l'app comme
/// les réglages peuvent demander une vérification immédiate ou couper la vérification quotidienne.
///
/// `scripts/release-macos.sh` construit, signe et notarie la version, puis ajoute son entrée au
/// flux (`docs/appcast.xml`) : Sparkle n'installe qu'une archive signée par la clé privée de
/// `SUPublicEDKey`, donc une version publiée à la main n'est jamais proposée.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    /// La préférence est celle de Sparkle : elle vit dans `UserDefaults`, sous la clé que
    /// `Info.plist` nomme, et survit à cet objet. On la lit pour que les réglages montrent ce que
    /// Sparkle fera réellement.
    var automaticallyChecksForUpdates: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set {
            // Propriété calculée, donc invisible pour SwiftUI : annoncer le changement est ce qui
            // redessine le bouton. Sparkle écrit la préférence et ne la relit jamais chez nous.
            objectWillChange.send()
            controller.updater.automaticallyChecksForUpdates = newValue
        }
    }

    /// Faux pendant une vérification : Sparkle en refuse une seconde, et un bouton qui a l'air
    /// cliquable mais ne fait rien est pire qu'un bouton grisé.
    var canCheckForUpdates: Bool { controller.updater.canCheckForUpdates }

    private let controller: SPUStandardUpdaterController

    private init() {
        // Démarré ici plutôt qu'au premier clic : `startingUpdater` est ce qui programme la
        // vérification quotidienne, et Sparkle veut être démarré une seule fois, tôt.
        controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }
}

/// *Vérifier les mises à jour…* dans le menu de l'app, là où Apple le place : sous *À propos*.
struct UpdateCommands: Commands {
    @ObservedObject private var updater = Updater.shared

    private var t: (String) -> String { L10n.shared.t }

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button(t("Vérifier les mises à jour…")) { updater.checkForUpdates() }
                .disabled(!updater.canCheckForUpdates)
        }
    }
}
