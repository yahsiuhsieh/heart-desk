import Charts
import SwiftUI

struct HealthPanelView: View {
    @ObservedObject var model: HealthPanelModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var openSettings: () -> Void = {}
    var quit: () -> Void = {}
    var onContentHeightChange: (UUID, CGFloat, Bool) -> Void = { _, _, _ in }

    var body: some View {
        let page = model.page
        let animate = page.animated && !reduceMotion
        let slideDistance: CGFloat = reduceMotion ? 0 : 32
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                header
                Divider().opacity(0.5)
            }
            .measurePanelHeight { PanelHeight(chrome: $0) }
            ZStack(alignment: .top) {
                overview(page: page)
                    .id(model.presentationID)
                    .offset(x: page.metric == nil ? 0 : -slideDistance)
                    .opacity(page.metric == nil ? 1 : 0)
                    .allowsHitTesting(page.metric == nil)
                    .disabled(page.metric != nil)
                    .accessibilityHidden(page.metric != nil)
                if let metric = page.metric {
                    detail(metric, pageID: page.id)
                        .id(page.id)
                        .zIndex(1)
                        .transition(.offset(x: slideDistance, y: 0).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .animation(animate ? .timingCurve(0.18, 0.75, 0.25, 1, duration: 0.22) : nil, value: page.id)
            VStack(spacing: 0) {
                Divider().opacity(0.5)
                footer
            }
            .measurePanelHeight { PanelHeight(chrome: $0) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .environment(\.locale, HealthPanelModel.locale)
        .environment(\.calendar, HealthPanelModel.calendar)
        .environment(\.timeZone, HealthPanelModel.calendar.timeZone)
        .onPreferenceChange(PanelHeightKey.self) { measurement in
            guard let height = measurement.content[page.id], measurement.chrome > 0 else { return }
            onContentHeightChange(page.id, height + measurement.chrome, animate)
        }
    }

    private var header: some View {
        let dateLabel: String
        if model.detail == nil {
            dateLabel = HealthPanelModel.dateText(model.todayDate, "EEE, MMM d")
        } else {
            let days = model.days(model.detail ?? .steps)
            let start = HealthPanelModel.dateText(days[0].date, "MMM d")
            let end = HealthPanelModel.dateText(days[6].date, "MMM d")
            dateLabel = "\(start) – \(end)"
        }
        return HStack(spacing: 10) {
            if model.detail != nil {
                Button { model.returnToOverview(animated: true) } label: {
                    Image(systemName: "chevron.left").font(.system(size: 14, weight: .semibold))
                        .frame(width: 28, height: 32)
                }
                .buttonStyle(.borderless)
                .help("Back to overview")
                .accessibilityLabel("Back to overview")
                .keyboardShortcut(.leftArrow, modifiers: .command)
            }
            let titleLayout = model.detail == nil
                ? AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 9))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            titleLayout {
                HStack(spacing: 6) {
                    if let metric = model.detail {
                        Image(systemName: metric.symbolName)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(metric.tint)
                            .accessibilityHidden(true)
                    }
                    Text(model.detail?.title ?? "Today")
                        .font(.system(size: 21, weight: .bold, design: .rounded))
                        .accessibilityAddTraits(.isHeader)
                }
                Text(dateLabel)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button(action: openSettings) {
                Image(systemName: "gearshape").font(.system(size: 16)).frame(width: 30, height: 30)
            }
            .buttonStyle(.borderless)
            .help("Open Settings")
            .accessibilityLabel("Open Settings")
            .keyboardShortcut(",", modifiers: .command)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func overview(page: HealthPanelPage) -> some View {
        ScrollView {
            VStack(spacing: 8) {
                banner
                if model.connected {
                    if model.metrics.contains(.sleep) { sleepCard }
                    let metrics = model.metrics.filter { $0 != .sleep }
                    if !metrics.isEmpty {
                        HStack(spacing: 0) {
                            ForEach(metrics) { metric in
                                if metric != metrics.first { Divider().padding(.vertical, 12) }
                                compactMetricCard(metric)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .modifier(ReadingSurface())
                    }
                    if model.showsHeartRate && model.hasReadings { heartRateCard }
                    if model.scenario == .partial {
                        Button(action: openSettings) {
                            Label("Manage health permissions", systemImage: "lock.shield")
                                .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.borderless).padding(.vertical, 5)
                    }
                } else {
                    ContentUnavailableView {
                        Label("Your health, on your Mac", systemImage: "heart")
                    } description: {
                        Text("Connect Google Health in Settings to see your readings here.")
                    } actions: {
                        Button("Open Settings", action: openSettings).buttonStyle(.borderedProminent)
                    }
                    .padding(.vertical, 45)
                }
            }
            .padding(12)
            .measurePanelHeight { height in
                PanelHeight(content: page.metric == nil ? [page.id: height] : [:])
            }
        }
        .accessibilityIdentifier("health-overview")
    }

    @ViewBuilder private var banner: some View {
        if let title = model.bannerTitle {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: model.syncIssue?.symbolName
                      ?? (model.scenario == .initialLoadFailed ? SyncIssue.updateFailed.symbolName : "arrow.clockwise"))
                    .padding(.top, 2).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.callout.weight(.medium))
                    Text(model.bannerDetail)
                        .font(.caption).foregroundStyle(Color.primary.opacity(0.8))
                }
                Spacer(minLength: 0)
                if model.scenario == .reconnect {
                    Button("Settings", action: openSettings).controlSize(.small)
                }
            }
            .padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private var sleepCard: some View {
        metricButton(.sleep) {
            VStack(alignment: .leading, spacing: 8) {
                cardTitle(.sleep, title: "Latest sleep")
                Text(panelValue(model.current(.sleep), metric: .sleep))
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                if model.current(.sleep) != nil {
                    HStack {
                        Label(model.sleepTimeText, systemImage: "clock")
                        Spacer()
                        Text(model.sleepDayText)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Divider()
                    if let status = model.stageStatus {
                        Text(status).font(.caption).foregroundStyle(Color.primary.opacity(0.8))
                    } else {
                        PanelSleepStages(stages: model.latestStages).allowsHitTesting(false)
                    }
                } else {
                    Text(model.hasReadings ? "No sleep session available." : model.currentMissingText)
                        .font(.callout).foregroundStyle(Color.primary.opacity(0.8))
                }
            }
            .modifier(PanelCard(tint: MetricKind.sleep.tint))
        }
    }

    private func compactMetricCard(_ metric: MetricKind) -> some View {
        metricButton(metric) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: metric.symbolName).foregroundStyle(metric.tint).accessibilityHidden(true)
                    Text(metric == .restingHeartRate ? "RHR" : metric.title).foregroundStyle(Color.primary.opacity(0.8))
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary).accessibilityHidden(true)
                }.font(.system(size: 10, weight: .medium))
                Text(panelValue(model.current(metric), metric: metric))
                    .font(.system(size: 23, weight: .medium, design: .rounded)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.75)
                Text(model.current(metric) == nil ? model.currentMissingText : metric == .steps ? "steps so far" : metric.unit + (model.sourceLabel(metric).map { " · " + $0 } ?? ""))
                    .font(.system(size: 10)).foregroundStyle(Color.primary.opacity(0.8)).lineLimit(1)
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .accessibilityLabel(metric.title)
        .accessibilityValue(model.current(metric).map { "\(panelValue($0, metric: metric)) \(metric == .steps ? "steps so far" : metric.unit)" } ?? model.currentMissingText)
    }

    private var heartRateCard: some View {
        HeartRateTodayCard(cache: model.source.state.heartRateChart,
            permitted: model.source.state.permissions.allows(.restingHeartRate),
            evaluationDate: model.source.evaluationDate, isRefreshing: model.refreshing)
    }

    private func cardTitle(_ metric: MetricKind, title: String? = nil) -> some View {
        HStack(spacing: 6) {
            Image(systemName: metric.symbolName).foregroundStyle(metric.tint).accessibilityHidden(true)
            Text(title ?? metric.title).foregroundStyle(.primary)
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary).accessibilityHidden(true)
        }
        .font(.subheadline.weight(.semibold))
    }

    private func metricButton<Content: View>(_ metric: MetricKind, @ViewBuilder content: () -> Content) -> some View {
        Button { model.open(metric, animated: true) } label: { content().contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .help("View \(metric.title) for the past seven days")
            .accessibilityHint("Opens seven-day history and daily details.")
            .accessibilityIdentifier("open-\(metric.rawValue)")
    }

    private func detail(_ metric: MetricKind, pageID: UUID) -> some View {
        let days = model.days(metric)
        let selected = days[model.selectedIndex]
        let statistics = HealthPanelStatistics(days: days)
        let loadedCount = days.filter(\.isFetched).count
        return ScrollView {
            VStack(spacing: 8) {
                if let statistics {
                    HStack(spacing: 8) {
                        statisticCard("Average", label: "Seven-day average", value: statistics.average, metric: metric)
                        statisticCard("Low", label: "Seven-day minimum", value: statistics.minimum, metric: metric)
                        statisticCard("High", label: "Seven-day maximum", value: statistics.maximum, metric: metric)
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        dayButton(offset: -1)
                        selectedDate(selected, metric: metric)
                        dayButton(offset: 1)
                    }
                    Divider()
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(metric == .sleep ? "Sleep duration · hours" : metric.unit)
                            .font(.caption2).foregroundStyle(Color.primary.opacity(0.8))
                        Spacer(minLength: 0)
                        Text(model.source.history.storageFailed ? "Coverage unavailable" : "\(statistics?.count ?? 0) of 7 \(metric == .sleep ? "nights" : "days") recorded")
                            .font(.caption2).foregroundStyle(Color.primary.opacity(0.8))
                            .help("\(loadedCount) of 7 dates loaded. \(statistics?.count ?? 0) have readings.")
                    }
                    if let notice = model.source.history.notice {
                        Text(notice).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if statistics != nil {
                        PanelHistoryChart(model: model, metric: metric, days: days)
                            .frame(height: metric == .sleep ? 190 : 158)
                            .transaction { transaction in
                                transaction.animation = nil
                                transaction.disablesAnimations = true
                            }
                    } else {
                        ContentUnavailableView(model.source.history.storageFailed ? "History unavailable" : "No data",
                                               systemImage: metric.symbolName,
                                               description: Text(model.source.history.storageFailed ? "Open Settings for recovery options."
                                               : loadedCount < 7 ? "Try Refresh Now when available."
                                               : "No data for these seven days."))
                            .frame(height: 170)
                    }
                    if selected.stages != nil {
                        Divider().opacity(0.5)
                    }
                    if let time = selected.timeRange {
                        Label(time, systemImage: "clock").font(.caption).foregroundStyle(Color.primary.opacity(0.8))
                    }
                    if let stages = selected.stages {
                        PanelSleepStages(stages: stages)
                    }
                    if let status = selected.stageStatus {
                        Text(status).font(.caption).foregroundStyle(Color.primary.opacity(0.8))
                    }
                }
                .modifier(PanelCard())
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("chart-inspector")
            }
            .padding(12)
            .measurePanelHeight { PanelHeight(content: [pageID: $0]) }
        }
        .accessibilityIdentifier("health-detail")
    }

    private func statisticCard(_ title: String, label: String, value: Double, metric: MetricKind) -> some View {
        let reading = panelReading(value, metric: metric)
        return VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.primary.opacity(0.8))
            Text(reading)
                .font(.system(.callout, design: .rounded).weight(.medium))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .modifier(PanelCard(padding: 9))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(reading)
    }

    private func dayButton(offset: Int) -> some View {
        let target = model.selectedIndex + offset
        let title = offset < 0 ? "Previous day" : "Next day"
        return Button { model.select(target) } label: {
            Image(systemName: offset < 0 ? "chevron.left" : "chevron.right")
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.borderless)
        .disabled(!(0..<7).contains(target))
        .accessibilityLabel(title)
        .help(title)
    }

    private func selectedDate(_ day: HealthPanelDay, metric: MetricKind) -> some View {
        let date = HealthPanelModel.dateText(day.date, "EEEE, MMM d")
        return VStack(spacing: 3) {
            Text(date).font(.callout.weight(.semibold))
            Text("Yesterday")
                .font(.caption).foregroundStyle(Color.primary.opacity(0.8))
                .opacity(day.index == 6 ? 1 : 0)
        }
        .frame(maxWidth: .infinity)
        .focusable(interactions: .edit)
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
            guard press.modifiers.intersection([.command, .option, .control]).isEmpty else { return .ignored }
            model.select(model.selectedIndex + (press.key == .leftArrow ? -1 : 1))
            return .handled
        }
        .help("Use the Left and Right Arrow keys to change the date.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(date)
        .accessibilityValue(day.value.map { panelReading($0, metric: metric) } ?? day.missingText)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .decrement: model.select(model.selectedIndex - 1)
            case .increment: model.select(model.selectedIndex + 1)
            @unknown default: break
            }
        }
        .accessibilityIdentifier("selected-history-date")
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 5) {
            if model.showsDeviceSyncHint {
                Text(SavedHealthState.deviceSyncHint)
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            if let status = model.historyFooterText {
                Text(status).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            footerActions
        }
        .foregroundStyle(Color.primary.opacity(0.8))
        .padding(.horizontal, 14).padding(.vertical, 7)
    }

    private var footerActions: some View {
        HStack(spacing: 8) {
            if model.refreshing { ProgressView().controlSize(.mini) }
            VStack(alignment: .leading, spacing: 2) {
                Group {
                    if !model.connected { Text("Not connected") }
                    else if let date = model.source.lastSuccessfulUpdate {
                        UpdatedAgeText(lastSuccessfulUpdate: date)
                    } else { Text("Not updated yet") }
                }.font(.caption)
                if model.refreshing { Text("Updating…").font(.caption2) }
                Text("Google Health").font(.caption2).foregroundStyle(Color.primary.opacity(0.8))
            }
            Spacer()
            Button { model.refresh() } label: {
                Image(systemName: "arrow.clockwise").frame(width: 30, height: 30)
            }
            .buttonStyle(.borderless)
            .disabled(!model.source.canRefresh)
            .accessibilityLabel("Refresh Now")
            .help("Refresh Now")
            .keyboardShortcut("r", modifiers: .command)
            Menu {
                Button("Settings…", action: openSettings)
                Divider()
                Button("Quit HeartDesk", action: quit)
            } label: { Image(systemName: "ellipsis").frame(width: 24, height: 30) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("More actions")
        }
    }
}

private struct PanelHeight: Equatable {
    var chrome: CGFloat = 0
    var content: [UUID: CGFloat] = [:]
}

private struct PanelHeightKey: PreferenceKey {
    static let defaultValue = PanelHeight()

    static func reduce(value: inout PanelHeight, nextValue: () -> PanelHeight) {
        let next = nextValue()
        value.chrome += next.chrome
        value.content.merge(next.content, uniquingKeysWith: { _, height in height })
    }
}

private extension View {
    func measurePanelHeight(_ measurement: @escaping (CGFloat) -> PanelHeight) -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(key: PanelHeightKey.self, value: measurement(geometry.size.height))
            }
        }
    }
}

private struct PanelCard: ViewModifier {
    var padding: CGFloat = 12
    var tint: Color = .clear

    func body(content: Content) -> some View {
        content.padding(padding).frame(maxWidth: .infinity, alignment: .leading)
            .modifier(ReadingSurface(tint: tint))
    }
}

private struct PanelHistoryChart: View {
    @ObservedObject var model: HealthPanelModel
    let metric: MetricKind
    let days: [HealthPanelDay]

    var body: some View {
        let values = days.compactMap(\.value).map { metric == .sleep ? $0 / 60 : $0 }
        let maximum = values.max() ?? 1
        let minimum = values.min() ?? 0
        let yDomain: ClosedRange<Double> = metric == .steps || metric == .sleep
            ? 0...max(1, maximum * 1.25) : max(0, minimum - 5)...(maximum + 5)
        Chart {
            ForEach(days) { day in
                if let value = day.value {
                    if metric == .steps {
                        BarMark(x: .value("Day", Double(day.index)), y: .value(metric.title, value), width: .fixed(17))
                            .foregroundStyle(metric.tint.opacity(day.index == model.selectedIndex ? 1 : 0.55))
                            .cornerRadius(3)
                            .accessibilityLabel(HealthPanelModel.dateText(day.date, "EEEE, MMM d"))
                            .accessibilityValue(panelReading(value, metric: metric))
                            .annotation(position: .top, spacing: 5,
                                        overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                                valueLabel(value, index: day.index)
                            }
                        if value == 0 {
                            PointMark(x: .value("Day", Double(day.index)), y: .value(metric.title, 0))
                                .foregroundStyle(metric.tint).symbolSize(18)
                        }
                    } else {
                        LineMark(x: .value("Day", Double(day.index)),
                                 y: .value(metric.title, metric == .sleep ? value / 60 : value),
                                 series: .value("Continuous readings", day.segment))
                            .foregroundStyle(metric.tint).lineStyle(StrokeStyle(lineWidth: 2.5))
                        PointMark(x: .value("Day", Double(day.index)),
                                  y: .value(metric.title, metric == .sleep ? value / 60 : value))
                            .foregroundStyle(metric.tint).symbolSize(day.index == model.selectedIndex ? 55 : 22)
                            .accessibilityLabel(HealthPanelModel.dateText(day.date, "EEEE, MMM d"))
                            .accessibilityValue(panelReading(value, metric: metric))
                            .annotation(position: .top, spacing: 6,
                                        overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                                valueLabel(value, index: day.index)
                            }
                    }
                }
            }
            RuleMark(x: .value("Selected day", Double(model.selectedIndex)))
                .foregroundStyle(.secondary.opacity(0.4)).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .annotation(position: .top, spacing: 6,
                            overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                    if days[model.selectedIndex].value == nil {
                        Text(days[model.selectedIndex].missingText).font(.caption.weight(.medium))
                            .foregroundStyle(Color.primary)
                    }
                }
        }
        .chartLegend(.hidden)
        .chartXScale(domain: -0.5...6.5)
        .chartYScale(domain: yDomain)
        .chartXAxis {
            AxisMarks(values: (0..<7).map(Double.init)) { value in
                AxisValueLabel(centered: false, anchor: .top, collisionResolution: .disabled, offsetsMarks: false) {
                    if let index = value.as(Double.self).map({ Int($0.rounded()) }), days.indices.contains(index) {
                        Text(HealthPanelModel.dateText(days[index].date, "EEE"))
                            .font(.system(size: 10)).foregroundStyle(Color.primary.opacity(0.8)).fixedSize()
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let number = value.as(Double.self) {
                        Text(number, format: .number.precision(.fractionLength(0...1)).locale(HealthPanelModel.locale))
                            .foregroundStyle(Color.primary.opacity(0.8))
                    }
                }
            }
        }
        .chartXSelection(value: Binding<Double?>(get: { Double(model.selectedIndex) }, set: { index in
            guard let index, index.isFinite else { return }
            model.select(Int(index.rounded()))
        }))
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Color.clear.contentShape(Rectangle())
                    .onTapGesture { location in
                        inspectDay(at: location, proxy: proxy, geometry: geometry)
                    }
                    .onContinuousHover { phase in
                        guard case let .active(location) = phase else { return }
                        inspectDay(at: location, proxy: proxy, geometry: geometry)
                    }
            }
        }
        .accessibilityLabel("\(metric.title), seven complete days")
        .accessibilityHint("Use the selected date to inspect individual days.")
    }

    private func inspectDay(at location: CGPoint, proxy: ChartProxy, geometry: GeometryProxy) {
        guard let frame = proxy.plotFrame.map({ geometry[$0] }), frame.contains(location),
              let index: Double = proxy.value(atX: location.x - frame.minX), index.isFinite else { return }
        model.select(Int(index.rounded()))
    }

    private func valueLabel(_ value: Double, index: Int) -> some View {
        let minutes = Int(value.rounded())
        let label = metric == .sleep ? "\(minutes / 60)h\(minutes % 60)m" : panelValue(value, metric: metric)
        return Text(label)
            .font(.system(size: index == model.selectedIndex ? 10 : 9,
                          weight: index == model.selectedIndex ? .semibold : .regular))
            .monospacedDigit()
            .foregroundStyle(index == model.selectedIndex ? Color.primary : Color.primary.opacity(0.8))
            .fixedSize()
            .accessibilityHidden(true)
    }
}

private struct PanelSleepStages: View {
    let stages: SleepStages

    var body: some View {
        VStack(spacing: 6) {
            SleepStageBar(stages: stages)
            HStack(alignment: .top, spacing: 4) {
                ForEach(SleepStageKind.allCases) { stage in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Circle().fill(stage.tint).frame(width: 5, height: 5)
                            Text(stage.title).foregroundStyle(Color.primary.opacity(0.8))
                        }
                        Text(durationText(stages.minutes(for: stage))).monospacedDigit()
                    }
                    .font(.system(size: 10))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}
