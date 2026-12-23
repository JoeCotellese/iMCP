// ABOUTME: Builds the SDK Server that every transport uses: tool handlers plus the client approval check.
// ABOUTME: HTTP and Bonjour share it, so both behave the same at every protocol version.

import Foundation
import MCP

/// The tools a server offers and how to run them.
protocol ToolProviding: Sendable {
    /// The tools of the enabled services, in a stable order.
    func listTools() async throws -> [MCP.Tool]
    func callTool(_ name: String, arguments: [String: Value]) async -> CallTool.Result
}

struct MCPServerFactory: Sendable {
    /// Identifies one run of pontemac-server, so that a restarted client is asked about again.
    static let clientIDHeader = "X-MCP-Client-ID"

    let name: String
    let version: String
    let tools: any ToolProviding
    let approvals: ClientApprovalGate

    /// - Parameters:
    ///   - connection: Identifies the client's connection on transports without HTTP headers.
    ///   - announcesToolChanges: Whether the transport can deliver `notifications/tools/list_changed`.
    func makeServer(
        connection: String? = nil,
        announcesToolChanges: Bool = true
    ) async -> Server {
        let server = Server(
            name: name,
            version: version,
            capabilities: Server.Capabilities(
                prompts: .init(),
                resources: .init(),
                tools: .init(listChanged: announcesToolChanges)
            ),
            admissionCheck: { [approvals] context in
                // Discovery returns only versions and capabilities. Asking here would hold up
                // the client's version probe until the user answers the dialog.
                if context.method == DiscoverServer.name { return }

                guard let clientName = context.clientInfo?.name, !clientName.isEmpty else {
                    throw MCPError.invalidRequest("Pontemac requires clientInfo with a name")
                }
                let client = ClientApprovalGate.Client(
                    connection: context.httpRequest?.value(forHeader: Self.clientIDHeader) ?? connection,
                    name: clientName
                )
                guard await approvals.isApproved(client) else {
                    throw MCPError.invalidRequest("The user did not approve this client")
                }
            }
        )

        await server.setHandler(for: ListTools.self) { [tools] _, _ in
            ListTools.Result(tools: try await tools.listTools())
        }
        await server.setHandler(for: CallTool.self) { [tools] params, _ in
            await tools.callTool(params.name, arguments: params.arguments ?? [:])
        }
        await server.setHandler(for: ListPrompts.self) { _, _ in
            ListPrompts.Result(prompts: [])
        }
        await server.setHandler(for: ListResources.self) { _, _ in
            ListResources.Result(resources: [])
        }
        return server
    }
}
