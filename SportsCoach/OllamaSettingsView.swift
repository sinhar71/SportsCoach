/*
 * SportsCoach – OllamaSettingsView.swift
 *
 * A small sheet that lets the user set the Ollama server URL at runtime,
 * so they never need to recompile just because the Mac Mini's IP changed.
 *
 * Usage
 * ─────
 *  .sheet(isPresented: $showSettings) { OllamaSettingsView(onSave: { … }) }
 */

import SwiftUI

struct OllamaSettingsView: View {
    /// Called after the user saves valid settings so the caller can re-probe.
    var onSave: () -> Void

    @AppStorage(OllamaConfig.hostDefaultsKey)
    private var storedHost: String = OllamaConfig.defaultHostString

    @State private var draftHost: String = ""
    @State private var validationError: String? = nil

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("http://192.168.x.x:11434", text: $draftHost)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { save() }

                    if let error = validationError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("Ollama server URL")
                } footer: {
                    Text("Enter the local IP address of your Mac Mini.\nExample: http://192.168.1.42:11434\n\nFind the IP in System Settings → Network on your Mac.")
                }

                Section {
                    Button("How to find my Mac Mini's IP") {
                        // Deep-link into a help URL if you have one; otherwise a no-op.
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Server Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .fontWeight(.semibold)
                }
            }
        }
        .onAppear {
            // Seed the draft with whatever is currently saved (or the default).
            draftHost = storedHost.isEmpty ? OllamaConfig.defaultHostString : storedHost
        }
    }

    // MARK: - Helpers

    private func save() {
        let trimmed = draftHost.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              url.scheme == "http" || url.scheme == "https",
              url.host != nil else {
            validationError = "Please enter a valid URL, e.g. http://192.168.1.42:11434"
            return
        }

        validationError = nil
        storedHost = trimmed
        onSave()
        dismiss()
    }
}

#Preview {
    OllamaSettingsView(onSave: {})
}
