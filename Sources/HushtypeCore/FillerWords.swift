import Foundation

/// Takes English hesitations ("um", "uh", "erm") out of a transcript without a model, for the
/// times polishing doesn't run: polishing is off, an app is set to "Don't polish", or the polisher
/// was too slow.
///
/// Only whole words go, so "umbrella", "ahead" and "uh-huh" stay. The comma or ellipsis after a
/// filler goes with it, and a filler that started a sentence hands its capital to the next word.
/// Only English: "er" and "um" are ordinary words in German and Portuguese.
public enum FillerWords {
    static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "uhm", "erm", "er", "ah", "hmm"]

    public static func remove(from text: String) -> String {
        var words: [String] = []
        var capitalizeNext = false
        let tokens = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        for (index, token) in tokens.enumerated() {
            let core = token.trimmingCharacters(in: CharacterSet(charactersIn: ",.…!?;:"))
            guard isFiller(core), token.hasPrefix(core) else {
                var word = token
                if capitalizeNext, let first = word.first {
                    word = first.uppercased() + word.dropFirst()
                }
                capitalizeNext = false
                words.append(word)
                continue
            }
            let startsSentence = words.isEmpty || words.last.map { endsSentence($0) } == true
            if core.first?.isUppercase == true, startsSentence, index < tokens.count - 1 {
                capitalizeNext = true
            }
            // A sentence-ending mark after the filler belongs to the sentence: move it back.
            if let mark = token.dropFirst(core.count).last, ".!?".contains(mark), let last = words.indices.last,
               !endsSentence(words[last]) {
                words[last] = words[last].trimmingCharacters(in: CharacterSet(charactersIn: ",;:")) + String(mark)
                capitalizeNext = true
            }
        }
        var result = words.filter { !$0.isEmpty }.joined(separator: " ")
        if result.hasSuffix(",") { result.removeLast() }
        return result
    }

    private static func isFiller(_ word: String) -> Bool {
        guard !word.isEmpty else { return false }
        // Lowercase, or with only its first letter capitalized; "ER" or "UM" stays.
        let lower = word.lowercased()
        let capitalized = lower.prefix(1).uppercased() + lower.dropFirst()
        return fillers.contains(lower) && (word == lower || word == capitalized)
    }

    private static func endsSentence(_ word: String) -> Bool {
        guard let last = word.last else { return false }
        return ".!?\n".contains(last)
    }
}

/// How fast to post ⌘V into the app in front.
///
/// Remote desktop, screen sharing and virtual machine apps follow the modifier keys from their own
/// stream of key events, so a paste posted all at once can arrive as a bare "v". Those apps get
/// Command pressed as its own event and a short pause between events. Every other app reads the
/// flags each event carries and gets the paste at once.
public enum PastePacing {
    /// The pause between ⌘V's events for a remote or VM app.
    public static let remoteGap: Duration = .milliseconds(15)

    static let remoteApps: Set<String> = [
        "com.microsoft.rdc.macos", "com.microsoft.windowsapp", "com.apple.ScreenSharing",
        "com.philandro.anydesk", "com.amazon.workspaces",
    ]
    static let remoteFamilies = [
        "com.vmware.", "com.omnissa.", "com.parallels.", "com.utmapp.", "org.virtualbox.", "com.citrix.",
        "com.p5sys.jump.", "com.edovia.screens", "com.realvnc.", "com.teamviewer.", "tv.parsec.",
        "com.lemonmojo.royaltsx", "com.devolutions.", "com.splashtop.", "com.moonlight-stream.",
    ]

    /// Whether `bundleID` is a remote desktop, screen sharing or virtual machine app.
    public static func isRemote(bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        return remoteApps.contains { $0.lowercased() == id } || remoteFamilies.contains { id.hasPrefix($0.lowercased()) }
    }
}
