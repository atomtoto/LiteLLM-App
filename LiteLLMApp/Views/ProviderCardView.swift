import SwiftUI

/// Carte d'un fournisseur connecté : une clé API et les modèles qu'elle expose.
/// Chaque modèle peut être testé séparément ; le fournisseur s'édite ou se supprime en bloc.
struct ProviderCardView: View {
    @EnvironmentObject private var proxy: ProxyManager
    let group: ProxyProviderGroup
    var onEdit: () -> Void

    @State private var confirmDelete = false
    @State private var testStates: [UUID: TestState] = [:]

    private enum TestState: Equatable {
        case idle, testing, ok, failed(String)
    }

    private var t: (String) -> String { L10n.shared.t }
    private func tf(_ key: String, _ args: Any...) -> String { L10n.shared.t(key, arguments: args) }

    private var preset: ProviderPreset { group.preset }

    /// Fin de la clé (« ••••1234 ») pour reconnaître la clé sans l'afficher.
    private var maskedKey: String {
        let key = group.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.count > 8 else { return key.isEmpty ? "" : "••••" }
        return "••••" + key.suffix(4)
    }

    private var subtitle: String {
        var parts: [String] = []
        if preset.requiresAPIKey {
            parts.append(maskedKey.isEmpty ? t("clé API manquante") : tf("clé %@", maskedKey))
        }
        let base = group.apiBase.trimmingCharacters(in: .whitespacesAndNewlines)
        if !base.isEmpty, preset.id == "custom" || preset.id == "azure" || preset.id == "ollama" {
            parts.append(base)
        }
        return parts.isEmpty ? t(preset.displayName) : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            ForEach(group.models) { model in
                modelRow(model)
            }
        }
        .padding(.vertical, 4)
        .confirmationDialog(tf("Supprimer « %@ » ?", t(preset.displayName)), isPresented: $confirmDelete) {
            Button(t("Supprimer"), role: .destructive) { delete() }
        } message: {
            Text(t("Ce fournisseur et tous ses modèles ne seront plus disponibles dans l'app ni pour vos autres outils."))
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: preset.systemImage)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(t(preset.displayName))
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Button(t("Modifier…"), systemImage: "pencil") { onEdit() }
                Button(t("Supprimer…"), systemImage: "trash", role: .destructive) { confirmDelete = true }
            } label: {
                Label(t("Actions"), systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private func modelRow(_ model: ProxyModel) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.name.isEmpty ? t("Sans nom") : model.name)
                        .font(.callout)
                    Text(model.providerModel.isEmpty ? t("Modèle non défini") : model.providerModel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                testButton(for: model)
            }
            testResult(for: model)
        }
        .padding(.leading, 34)
    }

    @ViewBuilder
    private func testButton(for model: ProxyModel) -> some View {
        let state = testStates[model.id] ?? .idle
        Button {
            Task { await runTest(model) }
        } label: {
            if state == .testing {
                ProgressView().controlSize(.small)
            } else {
                Text(t("Tester"))
            }
        }
        .buttonStyle(.borderless)
        .disabled(!proxy.isRunning || proxy.needsRestart || !isTestable(model) || state == .testing)
        .help(proxy.isRunning ? t("Envoie un court message pour vérifier la clé et le modèle")
                              : t("Démarrez le proxy pour pouvoir tester"))
    }

    @ViewBuilder
    private func testResult(for model: ProxyModel) -> some View {
        switch testStates[model.id] ?? .idle {
        case .idle, .testing:
            EmptyView()
        case .ok:
            Label(t("Fonctionne correctement"), systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.caption)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private func isTestable(_ model: ProxyModel) -> Bool {
        !model.name.isEmpty && !model.providerModel.isEmpty
    }

    private func runTest(_ model: ProxyModel) async {
        guard let url = proxy.baseURL, isTestable(model) else { return }
        testStates[model.id] = .testing
        let client = LiteLLMClient(baseURL: url, apiKey: proxy.masterKey())
        do {
            _ = try await client.testChatCompletion(model: model.name)
            testStates[model.id] = .ok
        } catch {
            testStates[model.id] = .failed(FriendlyError.message(for: error))
        }
    }

    private func delete() {
        // Capturer les ids avant : lire la carte pendant la mutation du tableau serait un accès concurrent.
        let ids = Set(group.models.map(\.id))
        proxy.settings.models.removeAll { ids.contains($0.id) }
        proxy.saveSettings()
        if proxy.needsRestart { proxy.restart() }
    }
}
