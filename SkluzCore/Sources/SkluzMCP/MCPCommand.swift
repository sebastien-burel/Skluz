import Foundation

/// The commands an assistant may call. Their definitions are constants, never
/// built from a tunnel name or a version: TyKaoz keeps their fingerprint and
/// suspends the connector at the slightest change (`docs/PLAN_MCP.md`).
enum MCPCommand: String, CaseIterable {
    case listTunnels = "list_tunnels"

    /// As `tools/list` gives it.
    var definition: [String: Any] {
        switch self {
        case .listTunnels:
            [
                "name": rawValue,
                "title": "Lister les tunnels",
                "description": "Liste les tunnels SSH de ce Mac gérés par Skluz : nom, mode, état, port local, "
                    + "destination, durée, reconnexions, dernière erreur. À appeler en premier : les autres commandes "
                    + "attendent un nom de tunnel tel qu'affiché ici.",
                "inputSchema": ["type": "object", "properties": [String: Any](), "additionalProperties": false],
                "annotations": ["readOnlyHint": true, "openWorldHint": false]
            ]
        }
    }
}
