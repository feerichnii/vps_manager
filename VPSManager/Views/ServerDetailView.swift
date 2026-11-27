import SwiftUI

struct ServerDetailView: View {
    let server: Server

    var body: some View {
        VStack(spacing: 8) {
            Text(server.name).font(.title)
            Text(server.config.address).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
