import AppKit

enum SoundFeedback {
    static func recordingStarted() { NSSound(named: "Morse")?.play() }
    static func recordingEnded()   { NSSound(named: "Blow")?.play() }
    static func error()            { NSSound(named: "Sosumi")?.play() }
}
