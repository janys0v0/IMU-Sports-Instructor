import AVFoundation
import MotionStreamerCore
import UIKit

/// Speech on the iPhone: through the AirPods when they're connected, else the phone speaker.
/// With `builtInSpeaker`, always out loud from the phone's speaker (the calibration cues): the
/// route is overridden while a phrase plays and restored after. The audio session follows `AudioSessionSpec`: built-in microphone and A2DP only, so the
/// AirPods never switch to call mode (design §7, test V7).
final class PhoneVoice: NSObject, Voice, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var completion: (() -> Void)?
    private let builtInSpeaker: Bool

    init(builtInSpeaker: Bool = false) {
        self.builtInSpeaker = builtInSpeaker
        super.init()
        synthesizer.delegate = self
    }

    static func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord, mode: .spokenAudio, options: [.duckOthers, .allowBluetoothA2DP, .defaultToSpeaker])
            try session.setActive(true)
            if let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try session.setPreferredInput(mic)
            }
        } catch {
            print("audio session: \(error)")
        }
    }

    /// True when speech would go to Bluetooth headphones (the AirPods).
    static var airPodsAreOutput: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .bluetoothA2DP }
    }

    func speak(_ text: String, completion: (() -> Void)?) {
        self.completion = completion
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.92  // slightly slower than default
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        if builtInSpeaker { Self.overrideToSpeaker(true) }
        synthesizer.speak(utterance)
    }

    func stopSpeaking() {
        completion = nil
        synthesizer.stopSpeaking(at: .immediate)
        if builtInSpeaker { Self.overrideToSpeaker(false) }
    }

    private static func overrideToSpeaker(_ on: Bool) {
        do {
            try AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none)
        } catch {
            print("speaker override: \(error)")
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        if builtInSpeaker { Self.overrideToSpeaker(false) }
        let done = completion
        completion = nil
        done?()
    }
}

/// Speech on the Watch, used when the AirPods are out. The Watch reports when each phrase has
/// finished, so holds still start when "now" ends; if no report comes, a word-count estimate does.
final class WatchVoice: Voice {
    private let link: WCSessionLink
    private var pending: (id: String, completion: (() -> Void)?)?
    var isReachable: Bool { link.isReachable }

    init(link: WCSessionLink) { self.link = link }

    func speak(_ text: String, completion: (() -> Void)?) {
        let id = UUID().uuidString
        pending = (id, completion)
        link.sendMessage(LinkMessage(kind: .speak, session: "", detail: text, utterance: id).encoded)
        let estimate = Double(VoiceScript.wordCount(text)) * 0.45 + 1.5
        DispatchQueue.main.asyncAfter(deadline: .now() + estimate) { [weak self] in self?.finished(id) }
    }

    func stopSpeaking() { pending = nil }

    /// Called when the Watch's `spoken` message arrives (or the estimate runs out).
    func finished(_ id: String) {
        guard let p = pending, p.id == id else { return }
        pending = nil
        p.completion?()
    }
}
