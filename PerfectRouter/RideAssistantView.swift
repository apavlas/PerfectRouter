import SwiftUI

/// Plan Ride row that opens Ask PerfectRouter. Kept in the list (not only
/// the menu) so it's obvious where to ask a question. Sits after Saved
/// Routes so Search → waypoints → summary stay at the top of the sheet.
struct RideAssistantEntryRow: View {
    var onOpen: () -> Void

    var body: some View {
        Section {
            Button(action: onOpen) {
                HStack {
                    Image(systemName: "sparkles")
                        .foregroundStyle(.blue)
                    VStack(alignment: .leading) {
                        Text("Ask PerfectRouter")
                        Text("Questions about this ride, fuel, weather, or planning")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(AccessibilityID.askAssistant)
        }
    }
}

/// In-app chat for questions about the current ride, fuel plan, weather, and
/// how PerfectRouter works. Matches the sheet style of Settings and Ride History.
struct RideAssistantView: View {
    var planner: RoutePlannerViewModel

    @Environment(\.dismiss) private var dismiss
    @State private var session = RideAssistantSession()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                caption
                Divider()
                transcript
                if let error = session.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.top, 8)
                        .accessibilityIdentifier(AccessibilityID.askAssistantError)
                }
                composer
            }
            .navigationTitle("Ask PerfectRouter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private var caption: some View {
        Text(session.sourceCaption)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.vertical, 8)
    }

    @ViewBuilder
    private var transcript: some View {
        if session.messages.isEmpty && !session.isThinking {
            emptyState
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(session.messages) { message in
                            bubble(message)
                                .id(message.id)
                        }
                        if session.isThinking {
                            HStack {
                                ProgressView()
                                Text("Thinking about this ride…")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 4)
                            .id("thinking")
                        }
                    }
                    .padding()
                }
                .onChange(of: session.messages.count) { _, _ in
                    scrollToBottom(proxy)
                }
                .onChange(of: session.isThinking) { _, _ in
                    scrollToBottom(proxy)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            ContentUnavailableView(
                "Ask about this ride",
                systemImage: "sparkles",
                description: Text("Fuel stops, weather, distance, or how to plan in PerfectRouter.")
            )
            suggestedQuestions
            Spacer(minLength: 0)
        }
    }

    private var suggestedQuestions: some View {
        let questions = planner.rideContext().suggestedQuestions
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(questions, id: \.self) { question in
                    Button {
                        Task { await session.send(question: question, context: planner.rideContext()) }
                    } label: {
                        Text(question)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color(.secondarySystemBackground), in: Capsule())
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
        }
    }

    private func bubble(_ message: RideAssistantMessage) -> some View {
        HStack {
            if message.role == .user { Spacer(minLength: 40) }
            Text(message.text)
                .padding(12)
                .background(
                    message.role == .user ? Color.blue : Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 16)
                )
                .foregroundStyle(message.role == .user ? .white : .primary)
            if message.role == .assistant { Spacer(minLength: 40) }
        }
    }

    /// Same always-visible field pattern as Plan Ride search (works at any detent).
    private var composer: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Ask about this ride", text: $session.input, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .padding(10)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                .submitLabel(.send)
                .disabled(session.isThinking)
                .accessibilityIdentifier(AccessibilityID.askAssistantInput)
                .onSubmit {
                    Task { await session.send(context: planner.rideContext()) }
                }
            Button {
                Task { await session.send(context: planner.rideContext()) }
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title)
                    .symbolRenderingMode(.hierarchical)
            }
            .disabled(session.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || session.isThinking)
            .accessibilityIdentifier(AccessibilityID.askAssistantSend)
            .accessibilityLabel("Send")
        }
        .padding()
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        if session.isThinking {
            proxy.scrollTo("thinking", anchor: .bottom)
        } else if let last = session.messages.last {
            proxy.scrollTo(last.id, anchor: .bottom)
        }
    }
}

#Preview {
    RideAssistantView(planner: RoutePlannerViewModel())
}
