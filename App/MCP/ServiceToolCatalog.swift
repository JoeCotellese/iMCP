// ABOUTME: Lists and runs the tools of the services the user has enabled.
// ABOUTME: One instance backs every transport, so a toggled service changes all of them at once.

import Foundation
import MCP
import OSLog

private let log = Logger.server

actor ServiceToolCatalog: ToolProviding {
    private let services: [any Service]
    private var enabledServiceIDs: Set<String> = []
    private var isEnabled = true

    init(services: [any Service] = ServiceRegistry.services) {
        self.services = services
    }

    /// Returns whether the set of enabled services changed.
    @discardableResult
    func setEnabledServices(_ ids: Set<String>) -> Bool {
        guard ids != enabledServiceIDs else { return false }
        enabledServiceIDs = ids
        return true
    }

    /// Turns all tools on or off. Returns whether the state changed.
    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        guard enabled != isEnabled else { return false }
        isEnabled = enabled
        return true
    }

    private var enabledServices: [any Service] {
        services.filter { enabledServiceIDs.contains(String(describing: type(of: $0))) }
    }

    func listTools() async throws -> [MCP.Tool] {
        guard isEnabled else { return [] }
        let tools = try enabledServices.flatMap { service in
            try service.tools.map { tool in
                MCP.Tool(
                    name: tool.name,
                    description: tool.description,
                    inputSchema: try Value(encoding: tool.inputSchema),
                    annotations: tool.annotations
                )
            }
        }
        log.info("Returning \(tools.count, privacy: .public) available tools")
        return tools
    }

    func callTool(_ name: String, arguments: [String: Value]) async -> CallTool.Result {
        log.notice("Tool call received: \(name, privacy: .public)")

        guard isEnabled else {
            log.notice("Tool call rejected: Pontemac is disabled")
            return .toolError("Pontemac is currently disabled. Please enable it to use tools.")
        }

        for service in enabledServices {
            do {
                guard let value = try await service.call(tool: name, with: arguments) else { continue }
                log.notice("Tool \(name, privacy: .public) executed successfully")
                return try CallTool.Result(toolValue: value)
            } catch {
                log.error("Error executing tool \(name, privacy: .public): \(error, privacy: .public)")
                return .toolError("Error: \(error)")
            }
        }

        log.error("Tool not found or service not enabled: \(name, privacy: .public)")
        return .toolError("Tool not found or service not enabled: \(name)")
    }
}
