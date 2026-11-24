import Charts
import SwiftUI

/// How much mail came in, how much of it Stacks sorted, and who made each call: a sender
/// with a known home (no model), the on-device model, or Claude. Counted on this device from
/// the day it started counting (`MailStats`).
struct AnalyticsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    @State private var period: Period = .week
    @State private var selectedDate: Date?

    private var isCompact: Bool {
        #if os(iOS)
        sizeClass == .compact
        #else
        false
        #endif
    }

    enum Period: String, CaseIterable, Identifiable {
        case week = "7 Days", month = "30 Days", all = "All Time"
        var id: String { rawValue }
    }

    /// Fixed order, so a sorter keeps its color whatever the period shows. Slots 1–3 of the
    /// validated chart palette, each stepped for its surface.
    private static let sorterColors: [MailStats.Sorter: Color] = [
        .knownSender: Color(light: "#2a78d6", dark: "#3987e5"),
        .onDevice: Color(light: "#eb6834", dark: "#d95926"),
        .claude: Color(light: "#1baf7a", dark: "#199e70"),
    ]
    private static let newMailColor = Color(light: "#52514e", dark: "#c3c2b7")
    private static let newMailTitle = "New mail"

    var body: some View {
        let summary = Summary(stats: model.stats, period: period)

        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "chart.bar.xaxis").foregroundStyle(.secondary)
                    Text("Analytics").font(.system(.title2, design: .rounded, weight: .bold))
                    Spacer()
                    if !isCompact {
                        periodPicker.fixedSize()
                    }
                }
                if isCompact {
                    periodPicker
                }
            }
            .padding(.horizontal, isCompact ? 16 : 20)
            .padding(.vertical, 12)
            Divider()

            if model.stats.arrivals.isEmpty && model.stats.sorts.isEmpty {
                QuietEmptyState(
                    title: "Nothing counted yet",
                    detail: "Stacks started counting on \(model.stats.since.formatted(date: .abbreviated, time: .omitted)). New mail, and what the sorter does with it, will show up here.",
                    systemImage: "chart.bar.xaxis"
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        tiles(summary)
                        sorters(summary)
                        chart(summary)
                        Text("Counted on this device since \(model.stats.since.formatted(date: .abbreviated, time: .omitted)). Sorted means moved into a lane or Spam by auto-sort or Sort Inbox; mail you file yourself isn't counted.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(16)
                    .frame(maxWidth: 820)
                    .frame(maxWidth: .infinity)
                    .animation(reduceMotion ? nil : .smooth(duration: 0.35), value: period)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.canvasBackground)
        .onChange(of: period) { selectedDate = nil }
    }

    // MARK: Headline numbers

    private var periodPicker: some View {
        Picker("Period", selection: $period) {
            ForEach(Period.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    private func tiles(_ summary: Summary) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 10)], spacing: 10) {
            tile("New mail", value: summary.arrived, detail: "Conversations that came in")
            tile("Sorted", value: summary.moved, detail: summary.toSpam > 0
                ? "\(summary.moved - summary.toSpam) into lanes, \(summary.toSpam) to Spam"
                : "Moved into lanes")
            tile("Left for you", value: summary.stayed, detail: "Read, but not sure enough to move")
        }
    }

    private func tile(_ title: String, value: Int, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(.subheadline, design: .rounded, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value.formatted())
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(value)))
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2, reservesSpace: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }

    // MARK: Who sorted it

    private func sorters(_ summary: Summary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Who sorted it")
                .font(.system(.headline, design: .rounded))

            // One bar split by share: how the work divides up at a glance.
            GeometryReader { proxy in
                HStack(spacing: 2) {
                    ForEach(MailStats.Sorter.allCases, id: \.self) { sorter in
                        let count = summary.bySorter[sorter, default: 0]
                        if count > 0 {
                            Self.sorterColors[sorter]
                                .frame(width: max(4, (proxy.size.width - 4) * Double(count) / Double(max(summary.moved, 1))))
                        }
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 8)
            .background(.fill.quaternary, in: Capsule())
            .accessibilityHidden(true)

            ForEach(MailStats.Sorter.allCases, id: \.self) { sorter in
                let count = summary.bySorter[sorter, default: 0]
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Circle()
                        .fill(Self.sorterColors[sorter] ?? .gray)
                        .frame(width: 10, height: 10)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(sorter.title).font(.system(.body, design: .rounded, weight: .medium))
                        Text(explanation(of: sorter)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Text(count.formatted())
                        .font(.system(.body, design: .rounded, weight: .semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(count)))
                    Text(summary.moved > 0 ? (Double(count) / Double(summary.moved)).formatted(.percent.precision(.fractionLength(0))) : "–")
                        .font(.system(.callout, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(14)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 12))
    }

    private func explanation(of sorter: MailStats.Sorter) -> String {
        switch sorter {
        case .knownSender: "No model needed: you'd filed this sender before, or their mail all sits in one lane"
        case .onDevice: "Apple's model, running on this device"
        case .claude: "Asked when the on-device model was unsure or unavailable"
        }
    }

    // MARK: By day

    private func chart(_ summary: Summary) -> some View {
        let selected = selectedDate.flatMap { date in
            summary.buckets.first { Calendar.current.isDate(date, equalTo: $0.date, toGranularity: summary.unit) }
        }

        return VStack(alignment: .leading, spacing: 12) {
            Text(summary.unit == .day ? "By day" : "By week")
                .font(.system(.headline, design: .rounded))

            Chart {
                ForEach(summary.buckets) { bucket in
                    ForEach(MailStats.Sorter.allCases, id: \.self) { sorter in
                        BarMark(
                            x: .value("Date", bucket.date, unit: summary.unit),
                            y: .value("Emails", bucket.sorted[sorter, default: 0])
                        )
                        .foregroundStyle(by: .value("Series", sorter.title))
                    }
                }
                ForEach(summary.buckets) { bucket in
                    LineMark(
                        x: .value("Date", bucket.date, unit: summary.unit),
                        y: .value("Emails", bucket.arrived),
                        series: .value("Series", Self.newMailTitle)
                    )
                    .foregroundStyle(by: .value("Series", Self.newMailTitle))
                    .lineStyle(StrokeStyle(lineWidth: 2))
                    .symbol(.circle)
                    .symbolSize(36)
                }
                if let selected {
                    RuleMark(x: .value("Date", selected.date, unit: summary.unit))
                        .foregroundStyle(.secondary.opacity(0.35))
                        .annotation(position: .top, spacing: 4, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                            tooltip(selected, unit: summary.unit)
                        }
                }
            }
            .chartForegroundStyleScale(
                domain: MailStats.Sorter.allCases.map(\.title) + [Self.newMailTitle],
                range: MailStats.Sorter.allCases.map { Self.sorterColors[$0] ?? .gray } + [Self.newMailColor]
            )
            .chartLegend(position: .top, alignment: .leading, spacing: 12)
            .chartXSelection(value: $selectedDate)
            .chartYAxis {
                AxisMarks(position: .leading) { _ in
                    AxisGridLine().foregroundStyle(.secondary.opacity(0.2))
                    AxisValueLabel()
                }
            }
            .frame(height: 240)
            .padding(.top, 28)

            Text("Bars are mail sorted, by who sorted it; the line is new mail.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: 12))
    }

    private func tooltip(_ bucket: Summary.Bucket, unit: Calendar.Component) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(unit == .day
                 ? bucket.date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
                 : "Week of \(bucket.date.formatted(.dateTime.month(.abbreviated).day()))")
                .font(.system(.caption, design: .rounded, weight: .semibold))
            row(Self.newMailTitle, bucket.arrived, color: Self.newMailColor)
            ForEach(MailStats.Sorter.allCases, id: \.self) { sorter in
                row(sorter.title, bucket.sorted[sorter, default: 0], color: Self.sorterColors[sorter] ?? .gray)
            }
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }

    private func row(_ title: String, _ count: Int, color: Color) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(title)
            Spacer(minLength: 12)
            Text(count.formatted()).monospacedDigit()
        }
        .font(.system(.caption, design: .rounded))
    }
}

/// The numbers for one period.
private struct Summary {
    struct Bucket: Identifiable {
        let date: Date
        var arrived = 0
        var sorted: [MailStats.Sorter: Int] = [:]
        var id: Date { date }
    }

    var arrived = 0
    var bySorter: [MailStats.Sorter: Int] = [:]
    var toSpam = 0
    var stayed = 0
    var moved: Int { bySorter.values.reduce(0, +) }
    let unit: Calendar.Component
    var buckets: [Bucket] = []

    init(stats: MailStats, period: AnalyticsView.Period) {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        let counting = calendar.startOfDay(for: stats.since)
        let start = switch period {
        case .week: max(counting, calendar.date(byAdding: .day, value: -6, to: today) ?? today)
        case .month: max(counting, calendar.date(byAdding: .day, value: -29, to: today) ?? today)
        case .all: counting
        }
        // Past two months, days are too thin to read; weeks aren't.
        let days = calendar.dateComponents([.day], from: start, to: today).day ?? 0
        let unit: Calendar.Component = days > 60 ? .weekOfYear : .day
        self.unit = unit

        func bucketStart(_ date: Date) -> Date {
            calendar.dateInterval(of: unit, for: date)?.start ?? calendar.startOfDay(for: date)
        }
        var byStart: [Date: Bucket] = [:]
        var cursor = bucketStart(start)
        while cursor <= today {
            byStart[cursor] = Bucket(date: cursor)
            guard let next = calendar.date(byAdding: unit, value: 1, to: cursor) else { break }
            cursor = next
        }

        for date in stats.arrivals.values where date >= start {
            arrived += 1
            byStart[bucketStart(date), default: Bucket(date: bucketStart(date))].arrived += 1
        }
        for record in stats.sorts.values where record.date >= start {
            guard record.moved else {
                stayed += 1
                continue
            }
            bySorter[record.sorter, default: 0] += 1
            if record.outcome == .spam { toSpam += 1 }
            byStart[bucketStart(record.date), default: Bucket(date: bucketStart(record.date))].sorted[record.sorter, default: 0] += 1
        }
        buckets = byStart.values.sorted { $0.date < $1.date }
    }
}
