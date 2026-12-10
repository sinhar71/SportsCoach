/*
 * SportsCoach – ChatMessage.swift
 *
 * A single turn in the coaching chat session.
 */

import Foundation

/// The role of the message sender.
enum ChatRole: String, Codable {
    case user
    case coach
}

/// One turn in the coaching conversation.
struct ChatMessage: Identifiable, Codable {
    let id: UUID
    var role: ChatRole
    /// The accumulated text for this turn. Grows token-by-token while the
    /// model is streaming a response.
    var text: String
    /// `true` while the model is still streaming tokens into this message.
    var isStreaming: Bool

    init(id: UUID = UUID(), role: ChatRole, text: String = "", isStreaming: Bool = false) {
        self.id = id
        self.role = role
        self.text = text
        self.isStreaming = isStreaming
    }
}
