import Foundation
import SwiftData

@Model
final class CommandSnippet {
    @Attribute(.unique) var id: UUID
    var name: String
    var command: String
    var createdAt: Date

    init(id: UUID = UUID(), name: String, command: String, createdAt: Date = .now) {
        self.id = id
        self.name = name
        self.command = command
        self.createdAt = createdAt
    }
}
