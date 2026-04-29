import Foundation

public struct CorpusItem: Sendable {
    /// Stem name (filename without extension), used to identify rows in reports.
    public let id: String
    /// Path to the WAV file.
    public let audio: URL
    /// Path to the ground-truth UTF-8 text file.
    public let transcript: URL
    /// Eagerly-loaded reference text, trimmed.
    public let referenceText: String

    public init(id: String, audio: URL, transcript: URL, referenceText: String) {
        self.id = id
        self.audio = audio
        self.transcript = transcript
        self.referenceText = referenceText
    }
}

public enum CorpusLoadError: Error, CustomStringConvertible {
    case audioDirectoryMissing(URL)

    public var description: String {
        switch self {
        case .audioDirectoryMissing(let url):
            return "no corpus found at \(url.path)"
        }
    }
}

public enum CorpusLoader {
    /// Scan `<root>/audio/*.wav`, pair each with `<root>/transcripts/<basename>.txt`.
    /// Items missing a transcript are still returned (with referenceText = "")
    /// so the caller can warn the user; the runner skips them from CER/WER.
    public static func load(root: URL) throws -> [CorpusItem] {
        let audioDir = root.appendingPathComponent("audio", isDirectory: true)
        let transcriptDir = root.appendingPathComponent("transcripts", isDirectory: true)

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: audioDir.path, isDirectory: &isDir), isDir.boolValue else {
            throw CorpusLoadError.audioDirectoryMissing(audioDir)
        }

        let entries = try fm.contentsOfDirectory(at: audioDir,
                                                 includingPropertiesForKeys: nil,
                                                 options: [.skipsHiddenFiles])
        let wavFiles = entries
            .filter { $0.pathExtension.lowercased() == "wav" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var items: [CorpusItem] = []
        for wav in wavFiles {
            let stem = wav.deletingPathExtension().lastPathComponent
            let txt = transcriptDir.appendingPathComponent("\(stem).txt")
            let reference: String
            if let data = try? Data(contentsOf: txt),
               let text = String(data: data, encoding: .utf8) {
                reference = text.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                reference = ""
            }
            items.append(CorpusItem(id: stem,
                                    audio: wav,
                                    transcript: txt,
                                    referenceText: reference))
        }
        return items
    }
}
