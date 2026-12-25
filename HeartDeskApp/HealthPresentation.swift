import AppKit
import SwiftUI

struct UpdatedAgeText: View {
    let lastSuccessfulUpdate: Date

    static func formatStyle(for date: Date) -> UpdateAgeFormatStyle {
        UpdateAgeFormatStyle(date: date)
    }

    var body: some View {
        Text("Updated \(Text(.currentDate, format: Self.formatStyle(for: lastSuccessfulUpdate)))")
            .monospacedDigit()
            .multilineTextAlignment(.leading)
            .help(lastSuccessfulUpdate.formatted(date: .abbreviated, time: .shortened))
            // Relative-age wording is English UI; the help timestamp above keeps system formatting.
            .environment(\.locale, Locale(identifier: "en_US"))
    }

}

// Keep native minute-boundary scheduling while using compact English unit labels.
struct UpdateAgeFormatStyle: DiscreteFormatStyle {
    let date: Date

    private var reference: SystemFormatStyle.DateReference {
        SystemFormatStyle.DateReference(
            to: date, allowedFields: [.minute],
            maxFieldCount: 1, thresholdField: .year
        )
        .locale(Locale(identifier: "en_US"))
    }

    func format(_ value: Date) -> String {
        let minutes = Int(max(0, value.timeIntervalSince(date) / 60).rounded())
        guard minutes > 0 else { return "now" }
        let hours = minutes / 60
        let remainder = minutes % 60
        let minuteText = "\(remainder) " + (remainder == 1 ? "min" : "mins")
        guard hours > 0 else { return "\(minuteText) ago" }
        let hourText = "\(hours) " + (hours == 1 ? "hr" : "hrs")
        return remainder == 0 ? "\(hourText) ago" : "\(hourText) \(minuteText) ago"
    }

    func discreteInput(before input: Date) -> Date? {
        reference.discreteInput(before: input)
    }

    func discreteInput(after input: Date) -> Date? {
        reference.discreteInput(after: input)
    }
}

struct ReadingSurface: ViewModifier {
    var tint: Color = .clear
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content
            .background(tint.opacity(0.12), in: shape)
            .background(.thinMaterial, in: shape)
            .overlay {
                shape.strokeBorder(.primary.opacity(contrast == .increased ? 0.35 : 0.10))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

struct MetricLabel: View {
    let metric: MetricKind
    var title: String? = nil

    var body: some View {
        Label { Text(title ?? metric.title).foregroundStyle(.secondary) } icon: {
            Image(systemName: metric.symbolName).foregroundStyle(metric.tint)
        }
    }
}

struct SleepStageContent: View {
    let state: SleepStageState

    var body: some View {
        switch state {
        case let .available(stages):
            VStack(alignment: .leading, spacing: 8) {
                SleepStageBar(stages: stages)

                HStack(spacing: 8) {
                    ForEach(SleepStageKind.allCases) { stage in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(stage.tint)
                                    .frame(width: 7, height: 7)
                                Text(stage.title)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }

                            Text(durationText(stages.minutes(for: stage)))
                                .accessibilityLabel(accessibleDurationText(stages.minutes(for: stage)))
                                .font(.caption.weight(.semibold))
                                .monospacedDigit()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        case .processing:
            stageUnavailableLabel("Sleep stages are processing", symbol: "clock")

        case .unavailable:
            stageUnavailableLabel("Sleep stages unavailable", symbol: "minus.circle")
        }
    }

    private func stageUnavailableLabel(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SleepStageBar: View {
    let stages: SleepStages

    private var visibleStages: [SleepStageKind] {
        SleepStageKind.allCases.filter { (stages.minutes(for: $0) ?? 0) > 0 }
    }

    private var totalMinutes: Int {
        max(visibleStages.reduce(0) { $0 + (stages.minutes(for: $1) ?? 0) }, 1)
    }

    var body: some View {
        GeometryReader { proxy in
            let spacing = CGFloat(max(visibleStages.count - 1, 0)) * 4
            let availableWidth = max(proxy.size.width - spacing, 0)

            HStack(spacing: 4) {
                ForEach(visibleStages) { stage in
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(stage.tint)
                        .frame(
                            width: availableWidth * CGFloat(stages.minutes(for: stage) ?? 0) / CGFloat(totalMinutes)
                        )
                }
            }
        }
        .frame(height: 11)
        .accessibilityHidden(true)
    }
}

func durationText(_ minutes: Int?) -> String {
    guard let minutes else { return "—" }
    return minutes < 60 ? "\(max(0, minutes)) min" : "\(minutes / 60) hr \(minutes % 60) min"
}

// VoiceOver gets complete units rather than visual abbreviations or an em dash.
func accessibleDurationText(_ minutes: Int?) -> String {
    guard let minutes else { return "Unavailable" }
    let hours = minutes / 60
    let remainder = minutes % 60
    let minuteText = "\(remainder) " + (remainder == 1 ? "minute" : "minutes")
    guard hours > 0 else { return minuteText }
    let hourText = "\(hours) " + (hours == 1 ? "hour" : "hours")
    return remainder == 0 ? hourText : "\(hourText), \(minuteText)"
}

func timeText(_ time: ZonedInstant) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US")
    formatter.dateStyle = .none
    formatter.timeStyle = .short
    formatter.timeZone = TimeZone(secondsFromGMT: time.utcOffsetSeconds)
    return formatter.string(from: time.instant)
}

extension MetricKind {
    var unit: String {
        switch self {
        case .steps: "steps"
        case .restingHeartRate: "bpm"
        case .hrv: "ms"
        case .sleep: ""
        }
    }

    var tint: Color {
        switch self {
        case .steps: .green
        case .sleep: .indigo
        case .restingHeartRate: .red
        case .hrv: .cyan
        }
    }
}

func metricSourceDateText(_ value: DailyMetricValue, metric: MetricKind, evaluationDate: Date) -> String? {
    guard metric == .restingHeartRate || metric == .hrv else { return nil }
    let calendar = HealthCalendar.local
    guard value.sourceDay != LocalDay(date: evaluationDate, calendar: calendar),
          let sourceDate = value.sourceDay.date(in: calendar) else { return nil }
    return "Source \(sourceDate.formatted(.dateTime.month(.abbreviated).day().locale(Locale(identifier: "en_US"))))"
}

extension SleepStageKind {
    var tint: Color {
        switch self {
        case .awake: .orange
        case .light: .blue
        case .rem: .purple
        case .deep: .indigo
        }
    }
}

extension SyncIssue {
    var title: String {
        switch self {
        case .offline: "Offline"
        case .updateFailed: "Update Failed"
        case .reconnectRequired: "Reconnect in App"
        }
    }

    var symbolName: String {
        switch self {
        case .offline: "wifi.slash"
        case .updateFailed: "exclamationmark.triangle.fill"
        case .reconnectRequired: "person.crop.circle.badge.exclamationmark.fill"
        }
    }

    var tint: Color {
        switch self {
        case .offline: .orange
        case .updateFailed, .reconnectRequired: .red
        }
    }
}
