import AVFoundation
import SwiftData
import SwiftUI
import Observation

enum PTTState {
    case idle, listening, thinking
}

@Observable
final class AppViewModel: NSObject {
    var pttState: PTTState = .idle
    var activeConversation: Conversation?
    var isHistoryOpen = false
    var isSettingsOpen = false
    var errorMessage: String?

    let recorder = AudioRecorder()
    let openAI = OpenAIService()

    private var audioPlayer: AVAudioPlayer?
    private var playerDelegate: AudioPlayerDelegate?

    func handlePTTPress() {
        guard pttState == .idle else { return }
        errorMessage = nil
        pttState = .listening
        recorder.startRecording()
    }

    func handlePTTRelease(context: ModelContext, settings: AppSettings) {
        guard pttState == .listening else { return }
        guard let audioURL = recorder.stopRecording() else {
            pttState = .idle
            return
        }

        openAI.configure(apiKey: settings.apiKey)
        pttState = .thinking

        Task {
            do {
                defer { SecureFileStore.removeItem(at: audioURL) }
                let userText = try await openAI.transcribe(audioURL: audioURL)
                let conversation = ensureConversation(context: context)
                let userMsg = Message(role: "user", text: userText, conversation: conversation)
                context.insert(userMsg)
                conversation.messages.append(userMsg)

                let chatResponse = try await openAI.chat(
                    history: conversation.sortedMessages,
                    personalContext: settings.personalContext,
                    chatbotPersonality: settings.chatbotPersonality
                )
                savePersonalContextUpdate(
                    chatResponse.memoryUpdate,
                    settings: settings,
                    save: { try context.save() }
                )

                let assistantText = chatResponse.assistantText
                let assistantMsg = Message(role: "assistant", text: assistantText, conversation: conversation)
                context.insert(assistantMsg)
                conversation.messages.append(assistantMsg)

                updateTitleIfNeeded(
                    for: conversation,
                    firstUserMessage: userText,
                    firstAssistantResponse: assistantText
                )

                await playReply(
                    synthesize: { try await self.openAI.speak(text: assistantText, voice: settings.speechVoice) },
                    play: { try self.playAudio(data: $0) }
                )

            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    pttState = .idle
                }
            }
        }
    }

    func newConversation(context: ModelContext) {
        let conv = Conversation()
        context.insert(conv)
        activeConversation = conv
        withAnimation { isHistoryOpen = false }
    }

    func deleteConversation(_ conversation: Conversation, context: ModelContext) {
        deleteConversation(
            conversation,
            delete: { context.delete(conversation) },
            save: { try context.save() },
            rollback: { context.rollback() }
        )
    }

    func deleteConversation(
        _ conversation: Conversation,
        delete: () -> Void,
        save: () throws -> Void,
        rollback: () -> Void
    ) {
        let previouslyActiveConversation = activeConversation

        if activeConversation?.id == conversation.id {
            activeConversation = nil
        }

        delete()

        do {
            try save()
        } catch {
            rollback()
            activeConversation = previouslyActiveConversation
            errorMessage = "Unable to delete conversation: \(error.localizedDescription)"
        }
    }

    func savePersonalContextUpdate(
        _ update: String?,
        settings: AppSettings,
        save: () throws -> Void
    ) {
        let previousContext = settings.personalContext
        guard let update, settings.appendPersonalContext(update) else { return }

        do {
            try save()
        } catch {
            settings.personalContext = previousContext
            errorMessage = "Unable to save personal context: \(error.localizedDescription)"
        }
    }

    private func ensureConversation(context: ModelContext) -> Conversation {
        if let existing = activeConversation { return existing }
        let conv = Conversation()
        context.insert(conv)
        activeConversation = conv
        return conv
    }

    private func updateTitleIfNeeded(
        for conversation: Conversation,
        firstUserMessage: String,
        firstAssistantResponse: String
    ) {
        guard conversation.title == "New conversation" else { return }
        guard Self.hasOnlyFirstUserAssistantExchange(in: conversation.sortedMessages) else { return }

        Task {
            do {
                let title = try await openAI.generateConversationTitle(
                    firstUserMessage: firstUserMessage,
                    firstAssistantResponse: firstAssistantResponse
                )
                await MainActor.run {
                    if conversation.title == "New conversation" {
                        conversation.title = title
                    }
                }
            } catch {
                await MainActor.run {
                    if conversation.title == "New conversation" {
                        conversation.title = OpenAIService.cleanedTitle(firstUserMessage)
                    }
                }
            }
        }
    }

    static func hasOnlyFirstUserAssistantExchange(in sortedMessages: [Message]) -> Bool {
        let uniqueMessages = sortedMessages.reduce(into: [Message]()) { result, message in
            guard !result.contains(where: { $0.id == message.id }) else { return }
            result.append(message)
        }

        guard uniqueMessages.count == 2 else { return false }
        return uniqueMessages[0].role == "user" && uniqueMessages[1].role == "assistant"
    }

    // The assistant message is already in the conversation when playback starts.
    func playReply(synthesize: () async throws -> Data, play: (Data) throws -> Void) async {
        do {
            let audio = try await synthesize()
            try play(audio)
        } catch {
            errorMessage = "Couldn’t play the spoken reply. You can still read it in the conversation."
            pttState = .idle
        }
    }

    private func playAudio(data: Data) throws {
        let player = try AVAudioPlayer(data: data)
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try AVAudioSession.sharedInstance().setActive(true)

        let delegate = AudioPlayerDelegate { [weak self] in
            self?.audioPlayer = nil
            self?.playerDelegate = nil
            self?.pttState = .idle
        }
        audioPlayer = player
        playerDelegate = delegate
        player.delegate = delegate
        guard player.play() else {
            audioPlayer = nil
            playerDelegate = nil
            throw PlaybackError.couldNotStart
        }
    }
}

private enum PlaybackError: Error {
    case couldNotStart
}

private final class AudioPlayerDelegate: NSObject, AVAudioPlayerDelegate {
    private let onFinish: () -> Void
    init(onFinish: @escaping () -> Void) { self.onFinish = onFinish }
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinish()
    }
    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        onFinish()
    }
}
