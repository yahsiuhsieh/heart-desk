import AppKit
import SwiftUI

struct HeartRateTodayCard: View {
    let cache: HeartRateChartCache?
    let permitted: Bool
    let evaluationDate: Date
    var isRefreshing = false
    @State private var hoverFraction: CGFloat?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var reading: HeartRateDay? {
        guard permitted, let reading = cache?.reading,
              reading.isCurrent(at: evaluationDate, calendar: HealthCalendar.local) else { return nil }
        return reading
    }

    private var tint: Color {
        colorScheme == .dark ? Color(red: 241 / 255, green: 120 / 255, blue: 131 / 255)
            : Color(red: 201 / 255, green: 79 / 255, blue: 97 / 255)
    }

    private var rangeText: String? {
        guard let intervals = reading?.intervals,
              let minimum = intervals.map(\.minimum).min(),
              let maximum = intervals.map(\.maximum).max() else { return nil }
        return "\(Int(minimum.rounded()))–\(Int(maximum.rounded())) bpm"
    }

    var body: some View {
        let day = reading
        let range = day?.plotRange
        let selection = hoverFraction.flatMap { day?.plotSelection(at: $0) }
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Label {
                    Text("Heart Rate Today")
                } icon: {
                    Image(systemName: MetricKind.restingHeartRate.symbolName).foregroundStyle(tint)
                }
                .font(.subheadline.weight(.semibold))
                Spacer(minLength: 2)
                if let selection {
                    HStack(spacing: 4) {
                        Text(selection.time, format: .dateTime.hour().minute())
                        Text("·")
                        if let interval = selection.interval {
                            Text("\(Int(interval.average.rounded())) bpm avg").fontWeight(.semibold)
                        } else {
                            Text("No data")
                        }
                    }
                    .font(.caption)
                    .monospacedDigit()
                } else {
                    let seconds = day?.aggregationSeconds ?? HeartRateDay.windowSeconds
                    Text(seconds.isMultiple(of: 60) ? "\(seconds / 60)-min avg" : "\(seconds)-sec avg")
                        .font(.caption2).foregroundStyle(Color.primary.opacity(0.8))
                        .help("Move the pointer over the chart to inspect interval averages. Dashed lines mark the recorded minimum and maximum.")
                }
            }
            if let reading = day, let plotRange = range {
                plot(reading, range: plotRange, selection: selection)
                    .frame(height: 80)
                    .onDisappear { hoverFraction = nil }
                    .accessibilityLabel("Today’s heart rate, \(rangeText ?? ""), \(reading.aggregationSeconds ?? 300)-second averages. Gaps indicate missing measurements.")
                HStack {
                    Text(plotRange.lowerBound, format: .dateTime.hour().minute())
                    Spacer()
                    Text(plotRange.lowerBound.addingTimeInterval(plotRange.upperBound.timeIntervalSince(plotRange.lowerBound) / 2),
                         format: .dateTime.hour().minute())
                    Spacer()
                    Text(plotRange.upperBound, format: .dateTime.hour().minute())
                }
                .font(.caption2).foregroundStyle(Color.primary.opacity(0.8)).accessibilityHidden(true)
            } else {
                Text(!permitted ? "Permission Required"
                    : isRefreshing ? "Loading Heart Rate…" : "No Data Today")
                    .font(.caption).foregroundStyle(Color.primary.opacity(0.8))
                    .frame(maxWidth: .infinity, minHeight: 55, alignment: .leading)
            }
            if permitted {
                if let issue = cache?.lastSyncIssue {
                    Label(issue == .offline ? (reading == nil ? "Offline · Heart rate unavailable" : "Offline · Cached heart rate")
                          : "Heart rate update failed",
                          systemImage: issue.symbolName)
                        .foregroundStyle(Color.primary.opacity(0.8))
                    if let retry = cache?.nextAttempt, retry > evaluationDate {
                        Text("Try again after \(retry.formatted(date: .omitted, time: .shortened))")
                            .foregroundStyle(Color.primary.opacity(0.8))
                    }
                }
                if cache?.lastSyncIssue == nil, let updated = cache?.lastSuccessfulUpdate,
                   reading != nil, evaluationDate.timeIntervalSince(updated) > 6 * 3600 {
                    Label("Stale heart rate", systemImage: "clock.badge.exclamationmark")
                        .foregroundStyle(Color.primary.opacity(0.8))
                }
            }
        }
        .font(.caption2)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(ReadingSurface())
        .accessibilityElement(children: .contain)
    }

    private func plot(_ reading: HeartRateDay, range: ClosedRange<Date>, selection: HeartRatePlotSelection?) -> some View {
        let start = range.lowerBound
        let duration = range.upperBound.timeIntervalSince(start)
        let color = tint
        let increasedContrast = contrast == .increased
        return Canvas { context, size in
            let intervals = reading.intervals
            let minimum = intervals.map(\.minimum).min() ?? 0
            let maximum = intervals.map(\.maximum).max() ?? 1
            let span = maximum - minimum
            // Labels sit outside the measured range, never on top of the curve.
            let inset: CGFloat = 14
            let plotHeight = size.height - inset * 2
            func y(_ value: Double) -> CGFloat {
                span > 0 ? inset + (1 - (value - minimum) / span) * plotHeight : size.height / 2
            }
            func point(_ interval: HeartRateInterval) -> CGPoint {
                let x = intervals.count == 1 ? size.width / 2
                    : interval.start.timeIntervalSince(start) / duration * size.width
                return CGPoint(x: x,
                               y: y(interval.average))
            }
            let limits = minimum == maximum ? [minimum] : [minimum, maximum]
            for value in limits {
                var guide = Path()
                guide.move(to: CGPoint(x: 0, y: y(value)))
                guide.addLine(to: CGPoint(x: size.width, y: y(value)))
                context.stroke(guide, with: .color(color.opacity(increasedContrast ? 0.55 : 0.3)),
                               style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
            for segment in reading.segments {
                let points = segment.map(point)
                guard let first = points.first, let last = points.last else { continue }
                if points.count == 1 {
                    context.fill(Path(ellipseIn: CGRect(x: first.x - 2, y: first.y - 2, width: 4, height: 4)), with: .color(color))
                } else {
                    var line = Path()
                    line.addLines(points)
                    var fill = line
                    fill.addLine(to: CGPoint(x: last.x, y: size.height))
                    fill.addLine(to: CGPoint(x: first.x, y: size.height))
                    fill.closeSubpath()
                    context.fill(fill, with: .color(color.opacity(increasedContrast ? 0.14 : 0.08)))
                    context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: increasedContrast ? 2.5 : 1.8,
                        lineCap: .round, lineJoin: .round))
                }
            }
            if let selection {
                let x = selection.interval.map { point($0).x }
                    ?? selection.time.timeIntervalSince(start) / duration * size.width
                var cursor = Path()
                cursor.move(to: CGPoint(x: x, y: 0))
                cursor.addLine(to: CGPoint(x: x, y: size.height))
                context.stroke(cursor, with: .color(.primary.opacity(increasedContrast ? 0.85 : 0.6)),
                               style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                if let interval = selection.interval {
                    let center = point(interval)
                    let marker = Path(ellipseIn: CGRect(x: center.x - 3, y: center.y - 3, width: 6, height: 6))
                    context.fill(marker, with: .color(color))
                    context.stroke(marker, with: .color(.primary), lineWidth: 1)
                }
            }
            for value in limits {
                let label = Text("\(Int(value.rounded())) bpm")
                    .font(.system(size: 9, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(color)
                let isMaximum = value == maximum
                context.draw(label, at: CGPoint(x: size.width, y: y(value) + (isMaximum ? -3 : 3)),
                             anchor: isMaximum ? .bottomTrailing : .topTrailing)
            }
        }
        .overlay {
            GeometryReader { geometry in
                Color.clear.contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case let .active(location) where geometry.size.width > 0:
                            hoverFraction = location.x / geometry.size.width
                        default:
                            hoverFraction = nil
                        }
                    }
            }
        }
        .accessibilityElement(children: .ignore)
    }
}

struct HeartRatePlotSelection {
    let time: Date
    let interval: HeartRateInterval?
}

extension HeartRateDay {
    var plotRange: ClosedRange<Date>? {
        guard let first = intervals.first, let last = intervals.last else { return nil }
        // Points represent bucket starts. A single point is centered over its bucket.
        return first.start...(last.start > first.start ? last.start : last.end)
    }

    func plotSelection(at fraction: CGFloat) -> HeartRatePlotSelection? {
        guard fraction.isFinite, let range = plotRange else { return nil }
        let duration = range.upperBound.timeIntervalSince(range.lowerBound)
        let time = range.lowerBound.addingTimeInterval(duration * min(1, max(0, fraction)))
        let interval = intervals.count == 1 ? intervals.first : intervals.first { $0.start <= time && time < $0.end }
        return HeartRatePlotSelection(time: interval?.start ?? time, interval: interval)
    }
}
