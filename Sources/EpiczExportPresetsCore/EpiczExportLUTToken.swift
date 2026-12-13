import Foundation

#if SWIFT_PACKAGE
import EpiczLUTCore
#endif

package enum EpiczExportLUTToken {
    private static let namespace = "epicz-lut:"
    private static let prefix = namespace + "v1:"

    package static func isLUTEffect(_ token: String?) -> Bool {
        token?.hasPrefix(namespace) == true
    }

    package static func encode(_ lut: EpiczLUTReference) -> String {
        "\(prefix)\(lut.assetID.uuidString):\(lut.intensity)"
    }

    package static func decode(_ token: String) -> (id: UUID, intensity: Double)? {
        guard token.hasPrefix(prefix) else { return nil }
        let fields = token.dropFirst(prefix.count).split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2, let id = UUID(uuidString: String(fields[0])),
              let intensity = Double(fields[1]), (0...1).contains(intensity) else { return nil }
        return (id, intensity)
    }
}
