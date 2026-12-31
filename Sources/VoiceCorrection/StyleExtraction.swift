import Foundation

public enum StyleExtraction {
    public static let maximumOutputBytes = 400

    public static func validated(_ response: String) -> String? {
        let output = response.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty, !output.contains("\0"), output.utf8.count <= maximumOutputBytes else { return nil }
        return output
    }
}
