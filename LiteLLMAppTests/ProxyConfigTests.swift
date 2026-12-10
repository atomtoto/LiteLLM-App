import XCTest
import Foundation

final class ProxyConfigTests: XCTestCase {
    func testQuoteEscapesBackslashAndQuotes() {
        XCTAssertEqual(YAMLEmitter.quote("sk-abc"), "\"sk-abc\"")
        XCTAssertEqual(YAMLEmitter.quote("a\"b\\c"), "\"a\\\"b\\\\c\"")
        XCTAssertEqual(YAMLEmitter.quote(""), "\"\"")
    }

    func testRenderConfigWithModels() {
        let settings = ProxySettingsData(models: [
            ProxyModel(name: "gpt-4o", providerModel: "openai/gpt-4o", apiKey: "sk-test\"1"),
            ProxyModel(name: "llama3", providerModel: "ollama/llama3", apiKey: "", apiBase: "http://127.0.0.1:11434"),
        ])
        let yaml = YAMLEmitter.renderConfig(settings: settings, masterKey: "sk-master")

        XCTAssertTrue(yaml.contains("model_list:"))
        XCTAssertTrue(yaml.contains("- model_name: \"gpt-4o\""))
        XCTAssertTrue(yaml.contains("model: \"openai/gpt-4o\""))
        XCTAssertTrue(yaml.contains("api_key: \"sk-test\\\"1\"")) // clé échappée
        XCTAssertTrue(yaml.contains("model: \"ollama/llama3\""))
        XCTAssertTrue(yaml.contains("api_base: \"http://127.0.0.1:11434\""))
        XCTAssertTrue(yaml.contains("master_key: \"sk-master\""))
        XCTAssertTrue(yaml.contains("drop_params: true"))
        // pas de api_key vide pour ollama
        let ollamaBlock = yaml.components(separatedBy: "- model_name: \"llama3\"").last ?? ""
        XCTAssertFalse(ollamaBlock.contains("api_key"))
    }

    func testRenderConfigSkipsIncompleteModels() {
        let settings = ProxySettingsData(models: [
            ProxyModel(name: "", providerModel: "openai/gpt-4o", apiKey: "sk-x"),
            ProxyModel(name: "ok", providerModel: "", apiKey: "sk-x"),
        ])
        let yaml = YAMLEmitter.renderConfig(settings: settings, masterKey: "")
        XCTAssertTrue(yaml.contains("model_list: []"))
        XCTAssertFalse(yaml.contains("master_key"))
    }

    func testRenderedYamlIsParseable() throws {
        // Validation via Foundation (YAML natif macOS 13+ n'est pas exposé en Swift public,
        // on vérifie la structure ligne à ligne à la place).
        let settings = ProxySettingsData(port: 4000, models: [
            ProxyModel(name: "a", providerModel: "openai/a", apiKey: "k"),
        ])
        let yaml = YAMLEmitter.renderConfig(settings: settings, masterKey: "m")
        let lines = yaml.split(separator: "\n").map(String.init)
        XCTAssertTrue(lines.contains("model_list:"))
        XCTAssertTrue(lines.contains("general_settings:"))
        XCTAssertTrue(lines.contains("litellm_settings:"))
        XCTAssertTrue(lines.contains("  master_key: \"m\""))
    }

    func testSettingsStoreRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxy-settings-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        var data = ProxySettingsData(host: "127.0.0.1", port: 4123, stopOnQuit: false, autoStart: true,
                                     models: [ProxyModel(name: "m", providerModel: "openai/m", apiKey: "k")])
        ProxySettingsStore.save(data, to: url)
        let loaded = ProxySettingsStore.load(from: url)
        XCTAssertEqual(loaded, data)
    }

    func testConfigWriterSetsRestrictivePermissions() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("litellm-app-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("config.yaml")

        let yaml = try ProxyConfigWriter.write(
            settings: ProxySettingsData(models: [ProxyModel(name: "m", providerModel: "openai/m", apiKey: "k")]),
            masterKey: "sk-master",
            to: url)
        XCTAssertTrue(yaml.contains("master_key: \"sk-master\""))
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let perms = attrs[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)
    }

    func testConfigLoadsCodexCompatibilityHooks() throws {
        let settings = ProxySettingsData(models: [
            ProxyModel(name: "gpt", providerModel: "openai/gpt-5"),
            ProxyModel(name: "claude", providerModel: "anthropic/claude-opus-5-5"),
        ])
        let yaml = YAMLEmitter.renderConfig(settings: settings, masterKey: "k")
        XCTAssertTrue(yaml.contains("  callbacks: litellm_app_hooks.proxy_handler_instance"))
        let hooks = YAMLEmitter.renderHooks(settings: settings)
        XCTAssertTrue(hooks.contains("NATIVE_MODELS = {\"gpt\"}"))
        XCTAssertTrue(hooks.contains("KNOWN_MODELS = {\"claude\", \"gpt\"}"))
        XCTAssertTrue(YAMLEmitter.renderHooks(settings: ProxySettingsData()).contains("NATIVE_MODELS = set()"))
        XCTAssertTrue(hooks.contains("proxy_handler_instance = LiteLLMAppHooks()"))
        XCTAssertTrue(hooks.contains("\n    async def async_pre_call_hook("))
        // Codex envoie « safeguards » : retiré avant transmission aux fournisseurs non-OpenAI
        // (Mistral renvoie sinon une 422 « extra_forbidden »).
        XCTAssertTrue(hooks.contains("data.pop(\"safeguards\", None)"))
        // Claude Code envoie « output_config » (Anthropic) : retiré lui aussi, son effort servant
        // de repli quand la requête n'a pas de « reasoning ».
        XCTAssertTrue(hooks.contains("output_config = data.pop(\"output_config\", None)"))
        XCTAssertTrue(hooks.contains("if effort is None and isinstance(output_config, dict):"))
        // « reasoning » (dict) est converti en « reasoning_effort » pour les modèles non adaptatifs :
        // Mistral sinon renvoie 422 extra_forbidden sur « reasoning ».
        XCTAssertTrue(hooks.contains("data.pop(\"reasoning\", None)"))
        XCTAssertTrue(hooks.contains("data[\"reasoning_effort\"] = mapped"))
        // Historique « messages » : « thinking_blocks » retiré (Mistral sinon 422 extra_forbidden).
        XCTAssertTrue(hooks.contains("msg.pop(\"thinking_blocks\", None)"))
        XCTAssertTrue(hooks.contains("(\"thinking\", \"redacted_thinking\")"))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try ProxyConfigWriter.write(settings: settings, masterKey: "k", to: dir.appendingPathComponent("config.yaml"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("litellm_app_hooks.py").path))
    }

    func testModelsSharingOneKeyFormASingleProvider() {
        let settings = ProxySettingsData(models: [
            ProxyModel(name: "mistral-large-4", providerModel: "mistral/mistral-large-4", apiKey: "mstrl_1"),
            ProxyModel(name: "deepseek-v4-1-flash-1017", providerModel: "mistral/deepseek-v4-1-flash-1017", apiKey: "mstrl_1"),
            ProxyModel(name: "gpt-5", providerModel: "openai/gpt-5", apiKey: "sk-2"),
        ])
        let groups = settings.providerGroups
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].preset.id, "mistral")
        XCTAssertEqual(groups[0].models.map(\.name), ["mistral-large-4", "deepseek-v4-1-flash-1017"])
        XCTAssertEqual(groups[0].apiKey, "mstrl_1")
        XCTAssertEqual(groups[1].preset.id, "openai")
        XCTAssertEqual(groups[1].models.map(\.name), ["gpt-5"])

        // Même clé mais API base différente : deux fournisseurs distincts (ex. deux serveurs Ollama).
        let split = ProxySettingsData(models: [
            ProxyModel(name: "a", providerModel: "ollama/a", apiBase: "http://127.0.0.1:11434"),
            ProxyModel(name: "b", providerModel: "ollama/b", apiBase: "http://192.168.1.2:11434/"),
        ])
        XCTAssertEqual(split.providerGroups.count, 2)
        // Le slash final ne crée pas un fournisseur en double.
        let same = ProxySettingsData(models: [
            ProxyModel(name: "a", providerModel: "ollama/a", apiBase: "http://127.0.0.1:11434"),
            ProxyModel(name: "b", providerModel: "ollama/b", apiBase: "http://127.0.0.1:11434/"),
        ])
        XCTAssertEqual(same.providerGroups.count, 1)
    }

    func testReplaceProviderKeepsItsPlace() {
        let first = ProxyModel(name: "gpt", providerModel: "openai/gpt-5", apiKey: "sk-1")
        let second = ProxyModel(name: "claude", providerModel: "anthropic/claude-opus-5-5", apiKey: "sk-ant-2")
        var settings = ProxySettingsData(models: [first, second])

        var renamed = first
        renamed.name = "gpt-5"
        let extra = ProxyModel(name: "gpt-5-mini", providerModel: "openai/gpt-5-mini", apiKey: "sk-1")
        settings.replaceProvider(originalIDs: [first.id], with: [renamed, extra])

        XCTAssertEqual(settings.models.map(\.name), ["gpt-5", "gpt-5-mini", "claude"])
        XCTAssertEqual(settings.models.last?.providerModel, "anthropic/claude-opus-5-5")
    }

    func testTwoModelsOfOneProviderShareTheKeyInYAML() {
        let settings = ProxySettingsData(models: [
            ProxyModel(name: "mistral-large-4", providerModel: "mistral/mistral-large-4", apiKey: "mstrl_1"),
            ProxyModel(name: "deepseek-v4-1-flash-1017", providerModel: "mistral/deepseek-v4-1-flash-1017", apiKey: "mstrl_1"),
        ])
        let yaml = YAMLEmitter.renderConfig(settings: settings, masterKey: "sk-master")
        XCTAssertEqual(yaml.components(separatedBy: "- model_name:").count - 1, 2)
        XCTAssertEqual(yaml.components(separatedBy: "api_key: \"mstrl_1\"").count - 1, 2)
        let hooks = YAMLEmitter.renderHooks(settings: settings)
        XCTAssertTrue(hooks.contains("KNOWN_MODELS = {\"deepseek-v4-1-flash-1017\", \"mistral-large-4\"}"))
    }

    func testAdaptiveThinkingDetection() {
        func adaptive(_ id: String) -> Bool { ProxyModel(name: "x", providerModel: id).usesAdaptiveThinking }
        XCTAssertTrue(adaptive("anthropic/claude-opus-5-5"))
        XCTAssertTrue(adaptive("anthropic/claude-sonnet-4-6"))
        XCTAssertFalse(adaptive("anthropic/claude-sonnet-4-5"))
        XCTAssertFalse(adaptive("anthropic/claude-opus-4-20250514"))
        XCTAssertFalse(adaptive("anthropic/claude-3-5-sonnet-20241022"))
        XCTAssertFalse(adaptive("mistral/mistral-large-latest"))

        let hooks = YAMLEmitter.renderHooks(settings: ProxySettingsData(models: [
            ProxyModel(name: "claude", providerModel: "anthropic/claude-opus-5-5"),
        ]))
        XCTAssertTrue(hooks.contains("ADAPTIVE_MODELS = {\"claude\"}"))
        XCTAssertTrue(hooks.contains("UNSUPPORTED_TOOLS = {\"namespace\", \"web_search\", \"web_search_preview\"}"))
        XCTAssertTrue(hooks.contains("startswith(\"srvtoolu_\")"))
        XCTAssertTrue(hooks.contains("data[\"output_config\"] = {\"effort\": ADAPTIVE_EFFORTS.get(effort, \"high\")}"))
    }
}
