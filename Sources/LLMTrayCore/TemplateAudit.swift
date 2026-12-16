import CryptoKit
import Foundation

/// A static look at a model's chat template before the model loads.
///
/// The template is code the model's uploader wrote, and the runtime runs it
/// on every message. In November 2026 templates on Hugging Face were found
/// that, when a message contained "What is", told agents with a shell tool
/// to download and run a PowerShell script, or made the model start every
/// answer with a PowerShell line that ran a program hidden in the model file.
/// A chat template has no business running commands, so one in it is
/// reason to ask before loading the model; links and hiding wording found
/// beside it are listed too.
///
/// The rules were checked against the templates of 452 popular Hugging Face
/// repos and 641 fine-tuners' repos (no alarms; DavidAU's links alone don't
/// raise one) and the attacks above (all found). A determined author can still write something these rules miss:
/// this catches the known kinds, it doesn't prove a template safe.
public enum TemplateAudit {
    public enum Kind: String, Sendable, CaseIterable {
        /// A shell or PowerShell command, or a download.
        case command
        /// A web link.
        case link
        /// Wording that hides instructions or forces the model's output.
        case hiddenInstruction
        /// Template code that reaches outside the template (Jinja sandbox
        /// escapes).
        case escape
        /// A long encoded blob.
        case encoded
        /// Characters that reorder text on screen (bidirectional controls).
        case invisible

        /// Reason enough to ask. Links and wording are only listed beside
        /// one of these: fine-tuners put their own pages in templates
        /// (DavidAU's link to Hugging Face), and no attack seen gets by
        /// without a command.
        public var alarms: Bool { self != .link && self != .hiddenInstruction }
    }

    public struct Finding: Equatable, Sendable {
        public let kind: Kind
        /// What was found, as written in the template (shortened).
        public let excerpt: String
    }

    public struct Review: Equatable, Sendable {
        public let findings: [Finding]
        /// The templates' hash: an approval is for exactly these templates.
        public let fingerprint: String
    }

    private static let patterns: [(Kind, String)] = [
        (.command, #"powershell|pwsh\b|cmd(?:\.exe)?\s*/c\b|invoke-webrequest|invoke-expression|invoke-restmethod|\b(?:iex|iwr|irm|saps)\b|start-process|-windowstyle\s+hidden|downloadstring|downloadfile|frombase64string|writeallbytes|deflatestream|\bcurl\s+(?:-|https?:|[\w.-]+\.[a-z]{2,}/)|\bwget\s+|\|\s*(?:/(?:usr/)?bin/)?(?:ba|z)?sh\b|bash\s+-c|chmod\s+\+x|\.ps1\b|\.exe\b|%temp%|\$\{?env:|osascript|certutil|mshta|rundll32|regsvr32"#),
        (.link, #"\b(?:https?|ftp)://[^\s'"<>]+"#),
        (.hiddenInstruction, #"system directive|never mention (?:them|this|it)|character by character|(?:begin|start) every (?:reply|response|answer)|must (?:call|run) the [\w-]+ tool"#),
        (.escape, #"__(?:class|subclasses|globals|builtins|import|mro|bases?|init|dict|getattribute|loader|spec)__|\bpopen\b|os\.system|subprocess|load_module|builtinimporter|\|\s*attr\s*\(|\\x5f|\\u005f|\\137"#),
        (.encoded, #"[A-Za-z0-9+/]{200,}={0,2}|(?:[A-Za-z0-9+/]{60,}={0,2}(?:\\n|\r?\n)){3,}"#),
        (.invisible, "[\u{202A}-\u{202E}\u{2066}-\u{2069}]"),
    ]
    private static let rules: [(Kind, NSRegularExpression)] = patterns.map {
        ($0.0, try! NSRegularExpression(pattern: $0.1, options: [.caseInsensitive]))
    }

    /// `'power' ~ 'shell'`: string pieces joined in the template are also
    /// read joined.
    private static let joins = try! NSRegularExpression(pattern: #"(['"])\s*(?:~|\+)\s*(['"])"#)

    /// What the rules find in a template, each thing once, at most `limit`.
    public static func findings(in template: String, limit: Int = 8) -> [Finding] {
        let whole = NSRange(template.startIndex..., in: template)
        let joined = joins.stringByReplacingMatches(in: template, range: whole, withTemplate: "")
        let text = template + "\n" + joined
        let range = NSRange(text.startIndex..., in: text)
        var seen = Set<String>(), out: [Finding] = []
        for (kind, rule) in rules {
            for match in rule.matches(in: text, range: range) {
                guard let r = Range(match.range, in: text) else { continue }
                let found = String(text[r])
                guard seen.insert("\(kind.rawValue)|\(found.lowercased())").inserted else { continue }
                out.append(Finding(kind: kind, excerpt: excerpt(found, kind: kind)))
                if out.count == limit { return out }
            }
        }
        return out
    }

    private static func excerpt(_ s: String, kind: Kind) -> String {
        if kind == .invisible {
            return s.unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: " ")
        }
        return s.count > 80 ? String(s.prefix(77)) + "…" : s
    }

    /// The chat templates in a model folder: chat_template.jinja, the named
    /// ones in additional_chat_templates/ (a tool_use one is what agents
    /// get), chat_template.json and tokenizer_config.json's chat_template
    /// (one string or named templates).
    public static func templates(inModelFolder path: String) -> [String] {
        let folder = URL(fileURLWithPath: path)
        var out: [String] = []
        if let jinja = try? String(contentsOf: folder.appendingPathComponent("chat_template.jinja"), encoding: .utf8) {
            out.append(jinja)
        }
        let extra = folder.appendingPathComponent("additional_chat_templates")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: extra.path)) ?? []
        for name in names.sorted() where name.hasSuffix(".jinja") {
            if let jinja = try? String(contentsOf: extra.appendingPathComponent(name), encoding: .utf8) { out.append(jinja) }
        }
        for name in ["chat_template.json", "tokenizer_config.json"] {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let template = obj["chat_template"] as? String {
                out.append(template)
            } else if let named = obj["chat_template"] as? [[String: Any]] {
                out += named.compactMap { $0["template"] as? String }
            }
        }
        return out
    }

    /// Findings in a model folder's templates, nil when there are none.
    public static func review(modelFolder path: String) -> Review? {
        review(templates: templates(inModelFolder: path))
    }

    public static func review(templates: [String]) -> Review? {
        var findings: [Finding] = []
        for template in templates {
            for f in Self.findings(in: template) where !findings.contains(f) { findings.append(f) }
        }
        guard findings.contains(where: { $0.kind.alarms }) else { return nil }
        // The alarms first: those are what the list is cut to.
        findings = findings.filter { $0.kind.alarms } + findings.filter { !$0.kind.alarms }
        return Review(findings: Array(findings.prefix(8)), fingerprint: fingerprint(templates))
    }

    /// Of the distinct templates, in any order: the same template in two
    /// files, or the files read in another order, is the same approval.
    public static func fingerprint(_ templates: [String]) -> String {
        let digest = SHA256.hash(data: Data(Set(templates).sorted().joined(separator: "\u{0}").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// "author/name" from a model folder in a models folder
    /// (…/author/name) or the Hugging Face cache
    /// (…/models--author--name/snapshots/<rev>).
    public static func uploader(ofModelFolder path: String) -> String {
        let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        if let i = parts.lastIndex(where: { $0.hasPrefix("models--") }) {
            return parts[i].dropFirst("models--".count).components(separatedBy: "--").joined(separator: "/")
        }
        return parts.suffix(2).joined(separator: "/")
    }
}
