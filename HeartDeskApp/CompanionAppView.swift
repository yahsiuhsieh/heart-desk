import SwiftUI
import ServiceManagement

struct CompanionAppView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: CompanionAppModel
    @ObservedObject var preferences: AppPreferences
    private var openHealth: () -> Void
    @State private var showsSyncDetails = false
    @State private var showsDisclosure = false
    @State private var showsResetConfirmation = false

    init(model: CompanionAppModel, preferences: AppPreferences, openHealth: @escaping () -> Void = {}) {
        self.openHealth = openHealth
        self.model = model
        self.preferences = preferences
        self.history = model.history
    }

    @ObservedObject private var history: DashboardHistoryModel

    private static let locale = Locale(identifier: "en_US")
    private static let timestampFormat = Date.FormatStyle.dateTime.month().day().hour().minute().locale(locale)
    private static let healthPolicyURL = URL(string: "https://developers.google.com/health/policies/health-api-developer-user-data-policy")!
    private static let healthSetupURL = URL(string: "https://developers.google.com/health/setup#link-google-health-before-oauth-consent")!

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                statusSection
                behaviorSection
                dataSection
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.locale, Self.locale)
        .task { preferences.refreshLoginStatus() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { preferences.refreshLoginStatus() }
        }
        .sheet(isPresented: $showsDisclosure) {
            connectionDisclosure
        }
        .confirmationDialog(
            "Sign Out of Google Health?",
            isPresented: $showsResetConfirmation
        ) {
            Button("Sign Out", role: .destructive) {
                Task { await model.signOut() }
            }
        } message: {
            Text("HeartDesk will remove this Mac’s saved connection and health data. It will also try to revoke Google access. Exported files and the Launch at Login setting stay on this Mac.")
        }
    }

    private var connectionDisclosure: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Connect Google Health")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Set up Google Health on your phone first. Use the same Google Account when you connect here.")
                    Link("Google Health setup instructions", destination: Self.healthSetupURL)

                    Divider()

                    Text("Health data access and use")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Text("HeartDesk reads steps, sleep, resting heart rate, heart rate variability (HRV), and heart rate. It shows these readings in the menu bar. Optional device settings access shows when your device last synced.")
                    Text("HeartDesk connects directly to Google and does not share your data with anyone else. It stores access tokens in the macOS Keychain and saves readings in local, sandboxed storage.")
                    Text("HeartDesk saves current readings, today’s five-minute heart rate summaries, device sync times, and daily history for today and the previous seven days. HeartDesk excludes these files from backups and does not sync them to iCloud. It does not store device identifiers or raw device responses.")
                    Text("Sign Out removes the local connection and health data, and tries to revoke Google access. Exported files remain where you saved them.")
                    Text("HeartDesk follows the Google Health API Developer and User Data Policy, including its Limited Use requirements.")
                    Link("Google Health data policy", destination: Self.healthPolicyURL)
                }
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            HStack {
                Button("Cancel", role: .cancel) { showsDisclosure = false }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Continue to Google") {
                    showsDisclosure = false
                    model.startConnection()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(model.activity != .idle || model.signOutCleanupFailed || !model.hasStateStore)
            }
        }
        .padding(24)
        .frame(width: 500, height: 460)
    }

    private var statusSection: some View {
        GroupBox("Google Health") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: statusSymbol)
                        .accessibilityHidden(true)
                        .foregroundStyle(statusColor)
                        .font(.title3)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.connectionTitle)
                            .font(.headline)
                        Text(model.connectionDetail)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 0)
                }

                actionSection

                if model.isConnected {
                    Divider()
                    DisclosureGroup("Sync details", isExpanded: $showsSyncDetails) {
                        VStack(alignment: .leading, spacing: 8) {
                            LabeledContent("Last Successful Update") {
                                if let updateDate = model.lastSuccessfulUpdate {
                                    Text(updateDate, format: Self.timestampFormat)
                                        .monospacedDigit()
                                } else {
                                    Text("Not yet")
                                        .foregroundStyle(.secondary)
                                }
                            }

                            LabeledContent("Last Device Sync") {
                                if let diagnostic = model.state.deviceSync,
                                   diagnostic.isCurrent(at: model.evaluationDate, calendar: HealthCalendar.local),
                                   let date = diagnostic.lastSyncTime {
                                    Text(date, format: Self.timestampFormat).monospacedDigit()
                                } else {
                                    Text("Unknown").foregroundStyle(.secondary)
                                }
                            }
                            if history.enabled {
                                LabeledContent("Daily History") {
                                    Text(history.statusText)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Text("The update time shows when this Mac read Google Health. Device sync shows when a paired device synced with the phone app. Review Permissions to enable device sync diagnostics.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.top, 6)
                    }
                }
                if let notice = model.signOutNotice {
                    Text(notice)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                    if model.needsManualRevocation {
                        Link("Open Google Account Connections…", destination: CompanionAppModel.googleAccountConnectionsURL)
                    }
                }
                if let message = model.message {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var behaviorSection: some View {
        GroupBox("Menu Bar") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Show Heart Rate Today", isOn: $preferences.showHeartRateChartInMenuBar)
                Toggle("Launch at Login", isOn: Binding(
                    get: { preferences.loginStatus == .enabled },
                    set: { preferences.setLaunchAtLogin($0) }
                ))
                .disabled(preferences.isChangingLogin)
                if preferences.loginStatus == .requiresApproval {
                    Text("Launch at Login requires approval in System Settings.")
                        .font(.caption)
                    Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                }
                if let error = preferences.loginError {
                    Text(error).font(.caption).foregroundStyle(.orange)
                }
            }
            .toggleStyle(.checkbox)
            .padding(4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var dataSection: some View {
        GroupBox("Data") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("Export My Data…") { model.exportMyData() }
                        .disabled(model.activity != .idle)
                    Spacer(minLength: 12)
                    if model.isConnected || model.signOutCleanupFailed {
                        signOutButton
                    }
                }
                Text("Save readings and history from this Mac as a JSON file.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let notice = model.exportNotice {
                    Text(notice)
                        .font(.subheadline)
                        .accessibilityAddTraits(.updatesFrequently)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var actionSection: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { connectionButtons }
            VStack(alignment: .leading, spacing: 8) { connectionButtons }
        }
    }

    @ViewBuilder private var connectionButtons: some View {
        if model.activity == .signingOut {
            ProgressView().controlSize(.small).accessibilityLabel("Signing Out")
            Text("Signing Out…")
        } else if model.activity != .idle {
            Button("Cancel") { model.cancelActivity() }
                .buttonStyle(.borderedProminent)
        } else if model.isConnected {
            if model.needsReconnection {
                Button("Reconnect Google Health") { showsDisclosure = true }
                    .disabled(model.signOutCleanupFailed)
                    .buttonStyle(.borderedProminent)
            } else {
                Button("Open Overview", action: openHealth)
                    .buttonStyle(.borderedProminent)
                Button(action: { model.refresh() }) {
                    Label("Refresh Now", systemImage: "arrow.clockwise")
                }
                .disabled(!model.canRefresh)

                Button("Review Permissions") { showsDisclosure = true }
                    .disabled(model.signOutCleanupFailed)
            }
        } else {
            Button("Connect Google Health") { showsDisclosure = true }
                .disabled(!model.hasStateStore || model.signOutCleanupFailed)
                .buttonStyle(.borderedProminent)
        }
    }

    private var signOutButton: some View {
        Button(role: .destructive) {
            showsResetConfirmation = true
        } label: {
            Label("Sign Out", systemImage: "rectangle.portrait.and.arrow.right")
        }
        .disabled(model.activity == .signingOut)
    }

    private var statusSymbol: String {
        if model.activity != .idle { return "arrow.triangle.2.circlepath" }
        if model.needsReconnection { return SyncIssue.reconnectRequired.symbolName }
        if case let .data(data) = model.state.content, let issue = data.lastSyncIssue { return issue.symbolName }
        return switch model.state.content {
        case .unconnected: "link.badge.plus"
        case .accountNotLinked: "person.crop.circle.badge.exclamationmark"
        case .initialSyncFailed: "exclamationmark.triangle.fill"
        case .data: "checkmark.circle.fill"
        }
    }

    private var statusColor: Color {
        if model.activity != .idle { return .accentColor }
        if model.needsReconnection { return SyncIssue.reconnectRequired.tint }
        if case let .data(data) = model.state.content, let issue = data.lastSyncIssue { return issue.tint }
        return switch model.state.content {
        case .unconnected: .secondary
        case .accountNotLinked, .initialSyncFailed: .orange
        case .data: .green
        }
    }
}

struct CompanionAppView_Previews: PreviewProvider {
    static var previews: some View {
        CompanionAppView(model: CompanionAppModel(stateStore: nil), preferences: AppPreferences())
    }
}
