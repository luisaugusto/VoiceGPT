import AVFoundation
import Foundation
import Testing
@testable import VoiceGPT

@MainActor
struct RealtimeSpeechTests {
    @Test func configuresSupportedVoiceAndPCMOutput() throws {
        let event = RealtimeSpeechClient.sessionUpdate(voice: "old-unavailable-voice")
        let session = try #require(event["session"] as? [String: Any])
        let audio = try #require(session["audio"] as? [String: Any])
        let output = try #require(audio["output"] as? [String: Any])
        let format = try #require(output["format"] as? [String: Any])
        #expect(event["type"] as? String == "session.update")
        #expect(session["output_modalities"] as? [String] == ["audio"])
        #expect(format["type"] as? String == "audio/pcm")
        #expect(format["rate"] as? UInt32 == 24_000)
        #expect(output["voice"] as? String == "alloy")
        #expect(RealtimeSpeechClient.resolvedVoice("marin") == "marin")
    }

    @Test func sendsOnlyTheReplyAsNarration() throws {
        let text = "She said \"hi\".\n¿Todo bien?"
        let event = RealtimeSpeechClient.responseRequest(text: text)
        let response = try #require(event["response"] as? [String: Any])
        let items = try #require(response["input"] as? [[String: Any]])
        let content = try #require(items.first?["content"] as? [[String: String]])
        #expect(event["type"] as? String == "response.create")
        #expect(response["conversation"] as? String == "none")
        #expect(items.count == 1)
        #expect(content.first?["text"] == text)
        #expect(JSONSerialization.isValidJSONObject(event))
    }

    @Test func assemblesAudioThatAVAudioPlayerCanDecode() throws {
        var audio = RealtimeSpeechClient.AudioResponse()
        let samples = Data(repeating: 0, count: 4_800)
        let delta = RealtimeSpeechClient.ServerEvent(
            type: "response.output_audio.delta",
            delta: samples.base64EncodedString(),
            response: nil
        )
        let first = try audio.consume(delta)
        let second = try audio.consume(delta)
        #expect(first == nil)
        #expect(second == nil)

        let finished = try audio.consume(.init(type: "response.done", delta: nil, response: .init(status: "completed")))
        let wav = try #require(finished)
        #expect(wav.suffix(9_600) == samples + samples)
        let player = try AVAudioPlayer(data: wav)
        #expect(player.numberOfChannels == 1)
        #expect(abs(player.duration - 0.2) < 0.01)
    }

    @Test func refusesAnIncompleteResponseAndMalformedAudio() {
        var audio = RealtimeSpeechClient.AudioResponse()
        #expect(throws: RealtimeSpeechClient.SpeechError.self) {
            try audio.consume(.init(type: "response.done", delta: nil, response: .init(status: "incomplete")))
        }
        #expect(throws: RealtimeSpeechClient.SpeechError.self) {
            try audio.consume(.init(type: "response.output_audio.delta", delta: "!", response: nil))
        }
        #expect(throws: RealtimeSpeechClient.SpeechError.self) {
            try audio.consume(.init(type: "response.done", delta: nil, response: .init(status: "completed")))
        }
    }

    @Test func failedSpeechKeepsTheTranscriptAndReenablesPushToTalk() async {
        let vm = AppViewModel()
        let conversation = Conversation(title: "Example")
        conversation.messages.append(Message(role: "assistant", text: "Keep this reply", conversation: conversation))
        vm.activeConversation = conversation
        vm.pttState = .thinking

        await vm.playReply(
            synthesize: { throw RealtimeSpeechClient.SpeechError.responseFailed },
            play: { _ in Issue.record("Playback should not start when synthesis fails") }
        )

        #expect(vm.activeConversation?.messages.first?.text == "Keep this reply")
        #expect(vm.pttState == .idle)
        #expect(vm.errorMessage?.contains("read it in the conversation") == true)
    }

    @Test func failedPlaybackReenablesPushToTalk() async {
        let vm = AppViewModel()
        vm.pttState = .thinking
        await vm.playReply(
            synthesize: { Data([0, 1]) },
            play: { _ in throw RealtimeSpeechClient.SpeechError.invalidAudio }
        )
        #expect(vm.pttState == .idle)
        #expect(vm.errorMessage != nil)
    }
}
