import AgentProviders
import Foundation
import NHConfiguration
import Swarm

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) { completionHandler(nil) }
}

public struct EngineConnection {
    public let config: ProviderConfiguration
    let endpoint: URL
    let key: String?
    let http: URLSession
    public init(_ config: ProviderConfiguration) throws {
        try Library.validate(config)
        self.config = config
        key = try Credential.resolve(config)
        endpoint = URL(string: config.endpoint) ?? URL(fileURLWithPath: "/")
        let options = URLSessionConfiguration.ephemeral
        options.timeoutIntervalForRequest = Double(config.timeout)
        options.httpShouldSetCookies = false
        http = URLSession(configuration: options, delegate: NoRedirect(), delegateQueue: nil)
    }
    var api: URL {
        if config.engine == "openai" || endpoint.lastPathComponent == "v1" { return endpoint }
        return endpoint.appendingPathComponent("v1")
    }
    var root: URL { endpoint.lastPathComponent == "v1" ? endpoint.deletingLastPathComponent() : endpoint }
    func json(_ url: URL, body: ProviderMessage? = nil) async throws -> ProviderMessage {
        var request = URLRequest(url: url)
        if let key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await http.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(status),
            data.count <= 8 << 20, let result = try JSONSerialization.jsonObject(with: data) as? ProviderMessage
        else { throw ProviderFailure("Engine request failed. Check endpoint and authentication.") }
        return result
    }
    public func inference(model: String) throws -> any InferenceProvider {
        if config.engine == "apple" {
            #if canImport(FoundationModels) && arch(arm64)
                if let provider = FoundationModelsInferenceProvider.ifAvailable() { return provider }
            #endif
            throw ProviderFailure("Apple Foundation Models unavailable on this host.")
        }
        guard !model.isEmpty else { throw ProviderFailure("Choose a model.") }
        return OpenAICompatibleProvider(configuration: .init(baseURL: api, apiKey: key, model: model), session: http)
    }
    public func models() async throws -> [ProviderModel] {
        if config.engine == "apple" {
            _ = try inference(model: "system")
            return [.init("system", loaded: true, tools: true)]
        }
        if config.engine == "ollama" {
            let tags = try await json(root.appendingPathComponent("api/tags"))
            guard let rows = tags["models"] as? [ProviderMessage] else { throw POSIXError(.EPROTO) }
            let loaded = (try? await json(root.appendingPathComponent("api/ps"))["models"] as? [ProviderMessage])?
                .compactMap { $0["name"] as? String }
            return rows.compactMap { row in
                (row["name"] as? String).map { ProviderModel($0, loaded: loaded?.contains($0)) }
            }
        }
        if config.engine == "lmstudio",
            let rows = try? await json(root.appendingPathComponent("api/v1/models"))["models"] as? [ProviderMessage]
        {
            return rows.compactMap { row in
                guard let id = row["key"] as? String, row["type"] as? String != "embedding" else { return nil }
                return ProviderModel(
                    id, loaded: (row["loaded_instances"] as? [ProviderMessage]).map { !$0.isEmpty },
                    tools: (row["capabilities"] as? ProviderMessage)?["trained_for_tool_use"] as? Bool)
            }
        }
        guard let rows = try await json(api.appendingPathComponent("models"))["data"] as? [ProviderMessage] else {
            throw POSIXError(.EPROTO)
        }
        return rows.compactMap { ($0["id"] as? String).map { ProviderModel($0) } }
    }
    public func unload(_ model: String) async throws {
        guard !model.isEmpty else { throw ProviderFailure("Choose a loaded model.") }
        switch config.engine {
        case "ollama":
            _ = try await json(root.appendingPathComponent("api/generate"), body: ["model": model, "keep_alive": 0])
        case "lmstudio":
            let rows = try await json(root.appendingPathComponent("api/v1/models"))["models"] as? [ProviderMessage]
            guard
                let instances = rows?.first(where: { $0["key"] as? String == model })?["loaded_instances"]
                    as? [ProviderMessage],
                instances.count == 1, let id = instances.first?["id"] as? String, !id.isEmpty
            else {
                throw ProviderFailure("Select a model with exactly one loaded instance.")
            }
            _ = try await json(root.appendingPathComponent("api/v1/models/unload"), body: ["instance_id": id])
        default: throw ProviderFailure("Model unloading unsupported.")
        }
    }
}

public struct EngineRegistry: Sendable {
    public let library: Library
    public init(library: Library) { self.library = library }
    public static var defaults: [ProviderConfiguration] {
        NHAgentProvider().settings.enumerated().compactMap { index, d in
            guard d.id != "openai" else { return nil }
            return .init(
                id: UUID(uuidString: "00000000-0000-4000-8000-00000000000" + String(index))!,
                name: d.name, provider: "NHAgent", engine: d.id, endpoint: d.endpoint ?? "")
        }
    }
    public func inventory(_ c: ProviderConfiguration) async -> EngineInventory {
        let cache = library.file("models-\(c.id)-\(c.revision).json")
        do {
            let models = try await EngineConnection(c).models()
            if c.revision > 0 {
                try? JSONEncoder().encode(Cache(host: .init(), models: models)).write(to: cache, options: .atomic)
            }
            return EngineInventory(c, status: "running", models: models, managed: Lifecycle(c, library).managed)
        } catch {
            let saved = try? JSONDecoder().decode(Cache.self, from: Data(contentsOf: cache))
            let status =
                c.engine == "apple"
                ? "unavailable"
                : (c.local && Lifecycle.executable(c.engine) != nil
                    && (error as? URLError)?.code == .cannotConnectToHost ? "stopped" : "unreachable")
            return EngineInventory(c, status: status, models: saved?.host == .init() ? saved!.models : [])
        }
    }
    private struct Cache: Codable {
        let host: ProviderExecutionHost
        let models: [ProviderModel]
    }
    public func discover(includeDefaults: Bool) async throws -> [EngineInventory] {
        var sources = try library.list().filter(\.enabled)
        if includeDefaults { sources += Self.defaults }
        return await withTaskGroup(of: EngineInventory.self) { tasks in
            for c in sources {
                if c.discover {
                    tasks.addTask { await inventory(c) }
                } else {
                    tasks.addTask {
                        EngineInventory(c, status: "manual", models: c.model.isEmpty ? [] : [.init(c.model)])
                    }
                }
            }
            var result = [EngineInventory]()
            for await value in tasks { result.append(value) }
            return result.sorted { $0.configuration.name < $1.configuration.name }
        }
    }
}
