import StoreKit
import SwiftUI

/// Rider preferences, persisted with `@AppStorage`. Changes take effect for
/// new rides; the per-ride fuel slider can still override the default in the
/// current session.
struct SettingsView: View {
    @AppStorage(AppSettings.Keys.defaultFuelRangeMiles)
    private var fuelRangeMiles = AppSettings.defaultFuelRangeMilesDefault

    @AppStorage(AppSettings.Keys.searchIntervalMiles)
    private var searchIntervalMiles = AppSettings.searchIntervalMilesDefault

    @AppStorage(AppSettings.Keys.routeStyle)
    private var routeStyle = AppSettings.routeStyleDefault

    @AppStorage(AppSettings.Keys.twistyPavedOnly)
    private var twistyPavedOnly = AppSettings.twistyPavedOnlyDefault

    @AppStorage(AppSettings.Keys.assistantAPIKey)
    private var assistantAPIKey = ""

    @AppStorage(AppSettings.Keys.assistantBaseURL)
    private var assistantBaseURL = ""

    @AppStorage(AppSettings.Keys.assistantModel)
    private var assistantModel = ""

    @Environment(\.dismiss) private var dismiss
    private var proStore = ProStore.shared
    @State private var showingPaywall = false
    @State private var showingManageSubscription = false
    @State private var restoreMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                // Paywall off: no paid tier to show, buy, restore or manage.
                if proStore.showsPaidTierUI {
                    Section {
                        if proStore.isPro {
                            Label("Pro is on", systemImage: "checkmark.seal.fill")
                            if let reminder = proStore.billingReminderText {
                                Text(reminder)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Button("Cancel or Change Plan") { showingManageSubscription = true }
                                .accessibilityIdentifier("settings.manageSubscription")
                        } else {
                            Button {
                                showingPaywall = true
                            } label: {
                                Label("Get Pro", systemImage: "sparkles")
                            }
                            .accessibilityIdentifier("settings.getPro")
                            Button("Restore Purchases") {
                                Task {
                                    let restored = await proStore.restore()
                                    restoreMessage = restored ? "Pro is on." : "No Pro subscription was found for this Apple Account."
                                }
                            }
                        }
                    } header: {
                        Text("PerfectRouter Pro")
                    }
                }

                Section {
                    Picker("Route style", selection: $routeStyle) {
                        ForEach(RouteStyle.allCases) { style in
                            Label(RouteStyle.label(style, proUnlocked: proStore.featuresUnlocked), systemImage: style.systemImage)
                                .tag(style)
                        }
                    }
                } header: {
                    Text("Route Style")
                } footer: {
                    Text(routeStyle.detail)
                }

                Section {
                    Toggle(isOn: $twistyPavedOnly) {
                        Label("Paved roads only", systemImage: "road.lanes")
                    }
                    .accessibilityIdentifier("settings.twistyPavedOnly")
                } header: {
                    Text("Twisty")
                } footer: {
                    Text("Twisty skips roads Apple Maps marks as unpaved, and never routes you into a dead end and back. Apple doesn't mark every gravel road, so check the map before you ride.")
                }

                Section {
                    DistanceSliderRow(
                        label: "Default tank range",
                        systemImage: "fuelpump.fill",
                        miles: $fuelRangeMiles,
                        milesRange: 50...300,
                        step: 10
                    )
                } header: {
                    Text("Default Tank Range")
                } footer: {
                    Text("New rides start with this range. You can still adjust it per ride.")
                }

                Section {
                    DistanceSliderRow(
                        label: "Search every",
                        systemImage: "magnifyingglass",
                        miles: $searchIntervalMiles,
                        milesRange: 10...60,
                        step: 5
                    )
                } header: {
                    Text("Suggestion Density")
                } footer: {
                    Text("How far apart stops are searched along the route. Smaller finds more but uses more lookups.")
                }

                Section {
                    SecureField("sk-… or leave blank", text: $assistantAPIKey)
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("settings.assistantAPIKey")
                    TextField("gpt-4o-mini", text: $assistantModel)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("settings.assistantModel")
                    TextField("https://api.openai.com/v1", text: $assistantBaseURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("settings.assistantBaseURL")
                } header: {
                    Text("Ride Assistant")
                } footer: {
                    Text("Optional. Stored on this device and used only to send your question plus a snapshot of the current ride (stop names, distance, fuel plan, weather warning) to an OpenAI-compatible Chat Completions API. Leave the key blank to use on-device answers. Default model is gpt-4o-mini; default URL is https://api.openai.com/v1. A local server such as Ollama works if you set the base URL to its /v1 endpoint. You can also set PERFECTROUTER_OPENAI_API_KEY or OPENAI_API_KEY in the Xcode scheme.")
                }
            }
            .navigationTitle("Settings")
            .sheet(isPresented: Binding(
                get: { proStore.showsPaidTierUI && showingPaywall },
                set: { showingPaywall = $0 }
            )) {
                PaywallView(feature: nil)
            }
            .manageSubscriptionsSheet(isPresented: Binding(
                get: { proStore.showsPaidTierUI && showingManageSubscription },
                set: { showingManageSubscription = $0 }
            ))
            .onChange(of: showingManageSubscription) { _, isShowing in
                if !isShowing { Task { await proStore.refreshEntitlements() } }
            }
            .alert("Restore Purchases", isPresented: Binding(
                get: { restoreMessage != nil },
                set: { if !$0 { restoreMessage = nil } }
            )) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(restoreMessage ?? "")
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

#Preview {
    SettingsView()
}
