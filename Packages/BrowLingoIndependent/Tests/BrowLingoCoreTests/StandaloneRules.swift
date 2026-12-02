import Foundation
@testable import BrowLingoCore

extension LanguageRules {
    static func bundled() throws -> Self {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/BrowLingoCore/Rules/language-rules-v1.json")
        return try Self(data: Data(contentsOf: fixture))
    }
}
