import Foundation

/// What a runtime update brings, from the fork's commit messages.
public enum RuntimeChanges {
    /// The merged pull requests' titles, newest first: a merge commit's
    /// message is "Merge pull request #N from …", a blank line, the title.
    /// Other commits (the pull requests' own) are left out.
    public static func titles(fromCommitMessages messages: [String]) -> [String] {
        messages.reversed().compactMap { message in
            let lines = message.components(separatedBy: "\n")
            guard lines.first?.hasPrefix("Merge pull request #") == true else { return nil }
            return lines.dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
        }
    }
}
