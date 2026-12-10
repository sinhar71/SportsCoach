/*
 * SportsCoach – FramePreviewSheet.swift
 *
 * Shown immediately after the user stops recording, displaying the 4 frames
 * that will be sent to the coach AI in a 2×2 grid. The user can confirm the
 * footage looks good before triggering analysis, or discard and re-record.
 */

import SwiftUI

struct FramePreviewSheet: View {
    let frames: [UIImage]
    let onAnalyse: () -> Void
    let onDiscard: () -> Void

    private let columns = [GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4)]

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Text("Does this footage look good?")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)

                if frames.isEmpty {
                    ContentUnavailableView(
                        "No frames captured",
                        systemImage: "video.slash",
                        description: Text("Stream for a few seconds before stopping recording.")
                    )
                } else {
                    LazyVGrid(columns: columns, spacing: 4) {
                        ForEach(Array(frames.enumerated()), id: \.offset) { index, frame in
                            ZStack(alignment: .bottomLeading) {
                                Image(uiImage: frame)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 140)
                                    .clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: 8))

                                // Frame index label so the user can judge temporal order.
                                Text("–\(( frames.count - 1 - index) * 2)s")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(.black.opacity(0.6))
                                    .foregroundStyle(.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                    .padding(6)
                            }
                        }
                    }
                    .padding(.horizontal)
                }

                Spacer(minLength: 16)

                VStack(spacing: 10) {
                    Button(action: onAnalyse) {
                        Label("Analyse with Coach AI", systemImage: "brain.head.profile")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(frames.isEmpty)
                    .controlSize(.large)
                    .padding(.horizontal)

                    Button(role: .destructive, action: onDiscard) {
                        Text("Discard & Re-record")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .padding(.horizontal)
                }
                .padding(.bottom)
            }
        }
    }
}

#Preview {
    // Generate placeholder coloured frames for the preview.
    let colors: [UIColor] = [.systemBlue, .systemGreen, .systemOrange, .systemPurple]
    let frames = colors.map { color -> UIImage in
        let size = CGSize(width: 256, height: 144)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            color.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }
    FramePreviewSheet(frames: frames, onAnalyse: {}, onDiscard: {})
}
