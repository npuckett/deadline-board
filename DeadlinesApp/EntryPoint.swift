import Foundation

/// With `--mcp` the app binary runs as a stdio MCP server and never starts the
/// UI. Sharing the binary shares its App Group entitlement, so no separately
/// signed helper is needed.
@main
enum EntryPoint {
    static func main() {
        guard CommandLine.arguments.contains("--mcp") else {
            DeadlinesApp.main()
            return
        }
        let server = MCPServer(store: DeadlineStore()) {
            DistributedNotificationCenter.default().postNotificationName(
                DeadlineStore.changedExternally, object: nil, userInfo: nil, deliverImmediately: true
            )
        }
        server.run()
    }
}
