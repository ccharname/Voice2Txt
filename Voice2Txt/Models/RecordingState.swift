import Foundation

enum RecordingState: Equatable {
    case idle
    case recording
    case processing
    case enhancing
    case inserting
    case error(String)

    var isRecording: Bool { self == .recording }
    var isError: Bool {
        if case .error = self { return true }
        return false
    }
    var isBusy: Bool {
        switch self {
        case .recording, .processing, .enhancing, .inserting: return true
        default: return false
        }
    }

    var statusText: String {
        switch self {
        case .idle: return "就绪"
        case .recording: return "录音中…"
        case .processing: return "转写中…"
        case .enhancing: return "AI 润色中…"
        case .inserting: return "插入中…"
        case .error(let msg): return "错误: \(msg)"
        }
    }

    var iconName: String {
        switch self {
        case .idle: return "character.bubble"
        case .recording: return "record.circle"
        case .processing: return "arrow.trianglehead.2.clockwise.circle"
        case .enhancing: return "sparkles"
        case .inserting: return "text.cursor"
        case .error: return "exclamationmark.triangle.fill"
        }
    }
}
