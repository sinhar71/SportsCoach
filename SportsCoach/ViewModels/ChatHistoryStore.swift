/*
 * SportsCoach – ChatHistoryStore.swift
 *
 * Persists coaching chat sessions to UserDefaults so the user can review
 * past AI responses and compare them across sessions.
 *
 * A "session" is one continuous conversation — all messages from the moment
 * the chat sheet is opened until it is closed or history is cleared.
 * Sessions are stored newest-first and capped at 20 to avoid unbounded growth.
 */

import Foundation
import Observation

// MARK: - ChatSession

struct ChatSession: Identifiable, Codable {
    let id: UUID
    /// When the first message in this session was sent.
    let startedAt: Date
    /// All messages in chronological order.
    var messages: [ChatMessage]

    /// A short human-readable summary for the history list.
    var title: String {
        let firstQuestion = messages.first(where: { $0.role == .user })?.text ?? "Session"
        return firstQuestion.count > 50
            ? String(firstQuestion.prefix(50)) + "…"
            : firstQuestion
    }

    init(id: UUID = UUID(), startedAt: Date = .now, messages: [ChatMessage] = []) {
        self.id = id
        self.startedAt = startedAt
        self.messages = messages
    }

    // Exclude the computed `title` property from Codable synthesis.
    enum CodingKeys: String, CodingKey {
        case id, startedAt, messages
    }
}

// MARK: - ChatHistoryStore

@Observable
final class ChatHistoryStore {

    // MARK: - Constants

    private static let defaultsKey = "coach_chat_history"
    private static let maxSessions = 20

    // MARK: - State

    /// All saved sessions, newest first.
    private(set) var sessions: [ChatSession] = []

    // MARK: - Init

    init() {
        load()
    }

    // MARK: - Public API

    /// Save a completed session. Ignores empty sessions or sessions with only
    /// streaming messages (i.e. sessions that were cancelled mid-flight).
    func save(_ session: ChatSession) {
        let completed = session.messages.filter { !$0.isStreaming }
        guard completed.count >= 2 else { return }  // Need at least Q + A

        var clean = session
        clean.messages = completed

        sessions.insert(clean, at: 0)
        if sessions.count > Self.maxSessions {
            sessions = Array(sessions.prefix(Self.maxSessions))
        }
        persist()
    }

    /// Delete a single session by ID.
    func delete(_ session: ChatSession) {
        sessions.removeAll { $0.id == session.id }
        persist()
    }

    /// Delete all saved sessions.
    func deleteAll() {
        sessions.removeAll()
        persist()
    }

    // MARK: - Persistence

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode([ChatSession].self, from: data)
        else { return }
        sessions = decoded
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(sessions) else { return }
        UserDefaults.standard.set(data, forKey: Self.defaultsKey)
    }
}
