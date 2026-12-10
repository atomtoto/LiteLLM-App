import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

/// Fournisseur ouvert dans l'éditeur : un fournisseur existant, ou un nouveau.
struct ProviderEditorTarget: Identifiable {
    let id: UUID
    let group: ProxyProviderGroup?

    static var new: ProviderEditorTarget { ProviderEditorTarget(id: UUID(), group: nil) }

    static func edit(_ group: ProxyProviderGroup) -> ProviderEditorTarget {
        ProviderEditorTarget(id: group.id, group: group)
    }
}

/// Éditeur d'un fournisseur : une seule clé API (et une seule adresse) pour plusieurs modèles
/// exposés par le proxy, chacun sous son propre nom.
struct ProviderEditorView: View {
    @EnvironmentObject private var proxy: ProxyManager
    @Environment(\.dismiss) private var dismiss
    var target: ProviderEditorTarget

    @State private var preset: ProviderPreset = ProviderPresets.custom
    @State private var apiKey = ""
    @State private var apiBase = ""
    @State private var models: [ProxyModel] = []
    @State private var detected: ProviderPreset?
    @State private var customModelID = ""
    @State private var addingCustomModel = false
    @State private var ollamaModels: [String]?
    @State private var loadingOllama = false
    @State private var ollamaError = ""
    @State private var loaded = false

    private var t: (String) -> String { L10n.shared.t }
    private func tf(_ key: String, _ args: Any...) -> String { L10n.shared.t(key, arguments: args) }

    /// Azure et « personnalisé » n'ont pas d'adresse par défaut : elle est obligatoire.
    private var requiresAPIBase: Bool {
        preset.id == "azure" || preset.id == "custom"
    }

    /// Modèles proposés : ceux détectés localement (Ollama) ou les modèles connus du preset.
    private var offeredModels: [KnownModel] {
        if let ollamaModels { return ollamaModels.map { KnownModel(id: $0) } }
        return preset.knownModels
    }

    /// Modèles du preset qui ne sont pas encore exposés par ce fournisseur.
    private var addableModels: [KnownModel] {
        offeredModels.filter { offered in
            !models.contains { $0.providerModel == preset.litellmPrefix + offered.id }
        }
    }

    private var isValid: Bool {
        !models.isEmpty
        && models.allSatisfy {
            !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !$0.providerModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        && (!preset.requiresAPIKey || !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        && (!requiresAPIBase || !apiBase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        NavigationStack {
            Form {
                providerSection
                modelsSection
                advancedSection
            }
            .formStyle(.grouped)
            .navigationTitle(target.group == nil ? t("Ajouter un fournisseur") : t("Modifier le fournisseur"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("Annuler")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(target.group == nil ? t("Ajouter") : t("Terminé")) { save() }
                        .disabled(!isValid)
                }
            }
        }
        .frame(minWidth: 560, minHeight: 520)
        .onAppear { bootstrap() }
        .task(id: preset.id) {
            if preset.id == "ollama", ollamaModels == nil {
                await loadOllamaModels()
            }
        }
        .alert(
            detected.map { tf("Détecté : %@ — utiliser ce fournisseur ?", $0.displayName) } ?? "",
            isPresented: Binding(get: { detected != nil }, set: { if !$0 { detected = nil } })
        ) {
            Button(t("Oui")) {
                if let d = detected { applyPreset(d) }
                detected = nil
            }
            Button(t("Non"), role: .cancel) { detected = nil }
        }
        .alert(t("Modèle personnalisé"), isPresented: $addingCustomModel) {
            TextField(t("Identifiant du modèle"), text: $customModelID)
            Button(t("Ajouter")) {
                add(customModelID)
                customModelID = ""
            }
            Button(t("Annuler"), role: .cancel) { customModelID = "" }
        } message: {
            Text(t("Identifiant utilisé par le fournisseur, par exemple « mistral-large-4 »."))
        }
    }

    // MARK: - Sections

    private var providerSection: some View {
        Section {
            Picker(t("Fournisseur"), selection: Binding(get: { preset }, set: { applyPreset($0) })) {
                ForEach(ProviderPresets.all) { p in
                    Label(t(p.displayName), systemImage: p.systemImage).tag(p)
                }
            }
            .labelsHidden()

            if preset.requiresAPIKey {
                SecureField(t("Coller la clé API"), text: $apiKey)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: apiKey) { _, new in
                        if let p = ProviderPresets.detect(fromAPIKey: new), p.id != preset.id {
                            detected = p
                        } else {
                            detected = nil
                        }
                    }
                if let url = preset.keyHelpURL {
                    Button(t("Où trouver ma clé API ?")) {
                        #if canImport(AppKit)
                        NSWorkspace.shared.open(url)
                        #endif
                    }
                    .buttonStyle(.link)
                }
            } else {
                Text(t("Ce fournisseur n'a pas besoin de clé API."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if preset.id == "ollama" {
                HStack {
                    Button(loadingOllama ? t("Chargement…") : t("Charger les modèles locaux")) {
                        Task { await loadOllamaModels() }
                    }
                    .disabled(loadingOllama || apiBase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if let ollamaModels {
                        Text(tf("%@ modèle(s) détecté(s) localement", ollamaModels.count))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if !ollamaError.isEmpty {
                    Text(ollamaError).font(.caption).foregroundStyle(.red)
                }
            }
        } header: {
            Text(t("Fournisseur"))
        } footer: {
            Text(t("Une seule clé et une seule adresse pour tous les modèles de ce fournisseur : les autres outils les voient chacun sous leur nom exposé."))
                .foregroundStyle(.secondary)
        }
    }

    private var modelsSection: some View {
        Section {
            if models.isEmpty {
                Text(t("Ajoutez au moins un modèle à exposer."))
                    .foregroundStyle(.secondary)
            }
            ForEach($models) { $model in
                VStack(alignment: .leading, spacing: 4) {
                    TextField(t("Nom exposé"), text: $model.name,
                              prompt: Text(t("Nom utilisé par les autres outils")))
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Text(model.providerModel.isEmpty ? t("Modèle non défini") : model.providerModel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            remove(modelID: model.id)
                        } label: {
                            Label(t("Retirer"), systemImage: "minus.circle")
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help(t("Retirer ce modèle"))
                    }
                }
            }
            Menu {
                ForEach(addableModels) { known in
                    Button(known.label) { add(known.id) }
                }
                if !addableModels.isEmpty { Divider() }
                Button(t("Modèle personnalisé…")) { addingCustomModel = true }
            } label: {
                Label(t("Ajouter un modèle"), systemImage: "plus")
            }
        } header: {
            Text(t("Modèles exposés"))
        } footer: {
            Text(t("Le proxy expose tous ces modèles derrière la même URL et la même clé : vos outils choisissent celui qu'ils veulent par son nom."))
                .foregroundStyle(.secondary)
        }
    }

    private var advancedSection: some View {
        Section {
            if requiresAPIBase || !preset.defaultAPIBase.isEmpty {
                TextField(t("Adresse du service (API base)"), text: $apiBase, prompt: Text("https://…"))
                    .textFieldStyle(.roundedBorder)
                Text(requiresAPIBase
                     ? t("Obligatoire pour ce fournisseur : adresse du service (ex. https://…).")
                     : t("À renseigner seulement pour un service auto-hébergé ou un proxy."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                DisclosureGroup(t("Options avancées")) {
                    TextField(t("API base (optionnel)"), text: $apiBase)
                        .textFieldStyle(.roundedBorder)
                    Text(t("À renseigner seulement pour un service auto-hébergé ou un proxy."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Logique

    private func bootstrap() {
        guard !loaded else { return }
        loaded = true
        guard let group = target.group else {
            preset = ProviderPresets.custom
            return
        }
        preset = group.preset
        apiKey = group.apiKey
        apiBase = group.apiBase
        models = group.models
    }

    private func applyPreset(_ p: ProviderPreset) {
        guard p.id != preset.id else { return }
        let previous = preset
        preset = p
        // Changer de fournisseur change le préfixe LiteLLM des modèles : on repart des modèles
        // connus du nouveau fournisseur plutôt que de garder des identifiants incohérents.
        models = []
        if !p.defaultAPIBase.isEmpty {
            apiBase = p.defaultAPIBase
        } else if apiBase == previous.defaultAPIBase {
            apiBase = ""
        }
        ollamaModels = nil
        ollamaError = ""
        if let first = p.knownModels.first {
            add(first.id)
        }
    }

    private func add(_ modelID: String) {
        let id = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        let providerModel = preset.litellmPrefix + id
        guard !models.contains(where: { $0.providerModel == providerModel }) else { return }
        models.append(ProxyModel(name: id, providerModel: providerModel, apiKey: apiKey, apiBase: apiBase))
    }

    private func remove(modelID: UUID) {
        models.removeAll { $0.id == modelID }
    }

    private func loadOllamaModels() async {
        loadingOllama = true
        ollamaError = ""
        defer { loadingOllama = false }
        do {
            let models = try await OllamaCatalog.fetchModels(apiBase: apiBase)
            ollamaModels = models
            if models.isEmpty {
                ollamaError = t("Ollama ne contient encore aucun modèle. Installez-en depuis l'app Ollama (ex. llama3.3).")
            }
        } catch {
            ollamaError = t("Ollama ne répond pas. Vérifiez qu'Ollama est installé et ouvert (ollama.com).")
        }
    }

    private func save() {
        guard isValid else { return }
        let updated = models.map { model -> ProxyModel in
            var copy = model
            copy.name = model.name.trimmingCharacters(in: .whitespacesAndNewlines)
            copy.apiKey = apiKey
            copy.apiBase = apiBase
            return copy
        }
        proxy.settings.replaceProvider(originalIDs: target.group?.models.map(\.id) ?? [], with: updated)
        proxy.saveSettings()
        if proxy.needsRestart { proxy.restart() }
        dismiss()
    }
}
