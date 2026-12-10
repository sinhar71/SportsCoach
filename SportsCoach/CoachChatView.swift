/*
 * SportsCoach – CoachChatView.swift
 *
 * A chat-style sheet that lets the user ask coaching questions about the live
 * glasses stream. Responses are streamed token-by-token from the on-device
 * Apple Intelligence model and shown in a scrolling message list.
 *
 * Layout
 * ───────
 *  ┌────────────────────────────────────────┐
 *  │  [✕]   Sports Coach AI         [Clear] │  ← Header
 *  ├────────────────────────────────────────┤
 *  │  ● Model unavailable banner (if needed)│
 *  ├────────────────────────────────────────┤
 *  │                                        │
 *  │   [User bubble]                        │
 *  │            [Coach bubble – streaming…] │
 *  │                                        │  ← ScrollView
 *  ├────────────────────────────────────────┤
 *  │  [ What's wrong with his serve? ] [▶] │  ← Composer
 *  └────────────────────────────────────────┘
 */

import SwiftUI

// MARK: - Main view

struct CoachChatView: View {
    @Bindable var viewModel: CoachChatViewModel
    @State private var inputText: String = ""
    @State private var showSettings: Bool = false
    @State private var showHistory: Bool = false
    @FocusState private var composerFocused: Bool

    // Dismiss the sheet (passed in via `dismiss` environment or a binding).
    var onDismiss: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                modelUnavailableBanner
                messageList
                Divider()
                composerBar
            }
            .navigationTitle("Sports Coach AI")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .accessibilityLabel("Close")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Clear") {
                        viewModel.clearHistory()
                    }
                    .disabled(viewModel.messages.isEmpty)
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 4) {
                        Button {
                            showHistory = true
                        } label: {
                            Image(systemName: "clock.arrow.circlepath")
                                .accessibilityLabel("Session history")
                        }
                        Button {
                            showSettings = true
                        } label: {
                            ConnectivityIcon(
                                availability: viewModel.serverAvailability,
                                ssid: viewModel.currentSSID
                            )
                        }
                        .accessibilityLabel("Server settings — \(viewModel.serverAvailability.accessibilityDescription)")
                    }
                }
            }
            .alert("Something went wrong", isPresented: $viewModel.showError) {
                Button("OK") { viewModel.dismissError() }
            } message: {
                Text(viewModel.errorMessage)
            }
            .sheet(isPresented: $showSettings) {
                OllamaSettingsView {
                    Task { await viewModel.checkServerAvailability() }
                }
            }
            .sheet(isPresented: $showHistory) {
                ChatHistoryView(store: viewModel.historyStore)
            }
            .task {
                // Refresh SSID every 2s so the toolbar badge updates promptly
                // when the iPhone switches between SINHA-5G and RB wifi.
                while !Task.isCancelled {
                    await viewModel.refreshSSID()
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    }

    // MARK: - Subviews

    @ViewBuilder
    private var modelUnavailableBanner: some View {
        // No banner for glasses network — the red ❗ badge on the globe
        // is sufficient to signal the problem without alarming the user.
        switch viewModel.serverAvailability {
        case .available, .unknown:
            EmptyView()
        case .checking:
            UnavailableBanner(
                icon: "network",
                message: "Connecting to coaching server on your Mac Mini…",
                showRetry: false,
                onRetry: {}
            )
        case .unavailable:
            UnavailableBanner(
                icon: "wifi.slash",
                message: "Cannot reach the Ollama server at \(OllamaConfig.hostURL.host ?? "unknown host"). Make sure your Mac Mini is on and Ollama is running with OLLAMA_HOST=0.0.0.0.",
                showRetry: true,
                onRetry: { Task { await viewModel.checkServerAvailability() } }
            )
        }
    }

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if viewModel.messages.isEmpty {
                        emptyStateHint
                    }
                    ForEach(viewModel.messages) { message in
                        MessageBubble(message: message)
                            .id(message.id)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 12)
            }
            .onChange(of: viewModel.messages.count) { _, _ in
                if let last = viewModel.messages.last {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            // Also scroll when the last message's text grows during streaming.
            .onChange(of: viewModel.messages.last?.text) { _, _ in
                if let last = viewModel.messages.last {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
        }
    }

    private var emptyStateHint: some View {
        VStack(spacing: 8) {
            Image(systemName: "tennis.racket")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("Ask your coach anything about what you're seeing — technique faults, tactical tips, drill suggestions.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    private var composerBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Ask a coaching question…", text: $inputText, axis: .vertical)
                .lineLimit(1...5)
                .textFieldStyle(.roundedBorder)
                .focused($composerFocused)
                .disabled(viewModel.serverAvailability != .available)
                .submitLabel(.send)
                .onSubmit { submitQuestion() }

            if viewModel.isAnalysing {
                Button(action: { viewModel.cancelAnalysis() }) {
                    Image(systemName: "stop.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.red)
                }
                .accessibilityLabel("Cancel analysis")
                .transition(.scale.combined(with: .opacity))
            } else {
                Button(action: submitQuestion) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .foregroundStyle(canSend ? .blue : .secondary)
                }
                .accessibilityLabel("Send question")
                .disabled(!canSend)
                .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
        .animation(.easeInOut(duration: 0.15), value: viewModel.isAnalysing)
    }

    // MARK: - Helpers

    /// True when the router probe confirms we're NOT on the home LAN.
    private var isOnGlassesNetwork: Bool {
        guard let ssid = viewModel.currentSSID else { return false }
        return ssid == "Not on home Wi-Fi"
    }

    private var canSend: Bool {
        !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && viewModel.serverAvailability == .available
            && !viewModel.isAnalysing
            && !isOnGlassesNetwork
    }

    private func submitQuestion() {
        guard canSend else { return }
        let question = inputText
        inputText = ""
        composerFocused = false
        viewModel.send(question: question)
    }
}

// MARK: - MessageBubble

private struct MessageBubble: View {
    let message: ChatMessage

    var body: some View {
        HStack {
            if message.role == .user { Spacer(minLength: 48) }

            VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 4) {
                Text(message.role == .user ? "You" : "Coach AI")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ZStack(alignment: .bottomTrailing) {
                    Text(message.text.isEmpty ? " " : message.text)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(bubbleBackground)
                        .foregroundStyle(message.role == .user ? .white : .primary)
                        .clipShape(RoundedRectangle(cornerRadius: 16))

                    if message.isStreaming {
                        ProgressView()
                            .scaleEffect(0.6)
                            .padding(4)
                    }
                }
            }

            if message.role == .coach { Spacer(minLength: 48) }
        }
    }

    private var bubbleBackground: Color {
        message.role == .user ? .blue : Color(.secondarySystemBackground)
    }
}

// MARK: - UnavailableBanner

private struct UnavailableBanner: View {
    let icon: String
    let message: String
    var showRetry: Bool = false
    var onRetry: () -> Void = {}
    var tint: Color = .orange

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon)
                    .font(.body.bold())
                    .foregroundStyle(tint)
                Text(message)
                    .font(.subheadline.bold())
                    .foregroundStyle(tint)
            }
            if showRetry {
                Button("Retry connection") { onRetry() }
                    .font(.subheadline.bold())
                    .padding(.leading, 26)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(tint.opacity(0.4), lineWidth: 1)
        )
        .padding(.horizontal)
        .padding(.top, 8)
    }
}

// MARK: - ConnectivityIcon

/// Globe icon with a small badge overlaid in the bottom-right corner:
///   • Spinning progress indicator — checking
///   • Green checkmark              — available
///   • Red exclamation mark         — unavailable
///   • No badge                     — unknown (first launch)
/// When an SSID is known, it's shown as a small label beneath the globe
/// so the user can see at a glance whether they're on SINHA-5G or RB wifi.
private struct ConnectivityIcon: View {
    let availability: CoachChatViewModel.ServerAvailability
    let ssid: String?

    var body: some View {
        VStack(spacing: 2) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: "network")
                    .font(.body)

                badge
                    .offset(x: 4, y: 4)
            }

            if let ssid {
                Text(ssid)
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(ssidColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 64)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: ssid)
        .animation(.easeInOut(duration: 0.2), value: availability == .available)
    }

    /// Green if on home network, red if not, grey if unknown.
    private var ssidColor: Color {
        guard let ssid else { return .secondary }
        return ssid == "Home Wi-Fi ✓" ? .green : .red
    }

    @ViewBuilder
    private var badge: some View {
        // Show red ❗ for glasses network OR unavailable server.
        let onGlassesNet = ssid == "Not on home Wi-Fi"
        switch availability {
        case .unknown:
            EmptyView()
        case .checking:
            ProgressView()
                .scaleEffect(0.5)
                .frame(width: 10, height: 10)
        case .available:
            if onGlassesNet {
                // Server technically unreachable despite availability check passing.
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.red)
                    .background(Circle().fill(Color(.systemBackground)).padding(-1))
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.green)
                    .background(Circle().fill(Color(.systemBackground)).padding(-1))
            }
        case .unavailable:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.red)
                .background(Circle().fill(Color(.systemBackground)).padding(-1))
        }
    }
}

extension CoachChatViewModel.ServerAvailability {
    fileprivate var accessibilityDescription: String {
        switch self {
        case .unknown:    return "status unknown"
        case .checking:   return "checking connection"
        case .available:  return "server reachable"
        case .unavailable: return "server unreachable"
        }
    }
}

// MARK: - Preview

#Preview {
    let vm = CoachChatViewModel(previewMessages: [
        ChatMessage(role: .user, text: "What's wrong with my son's backhand today?"),
        ChatMessage(role: .coach, text: "His elbow is dropping on contact. Drill: shadow swings focusing on keeping the elbow at shoulder height through the strike zone.", isStreaming: false),
    ])
    CoachChatView(viewModel: vm, onDismiss: {})
}
