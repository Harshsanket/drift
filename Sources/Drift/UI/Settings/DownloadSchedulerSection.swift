// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

struct DownloadSchedulerSection: View {
    let model: ListViewModel
    @Bindable private var store = TorrentScheduleStore.shared
    @State private var selection = Set<String>()
    @State private var draft = TorrentSchedule(enabled: true)
    @State private var end = 180
    @State private var hasEnd = false
    @State private var files: [String: [FileRow]] = [:]
    @State private var expanded = Set<String>()

    private var direct: [DirectDownload] { DownloadCenter.shared.downloads.filter { $0.status != .done } }
    private var ids: Set<String> {
        Set(model.torrents.map(\.id) + direct.map { "direct:" + $0.id })
    }

    var body: some View {
        Section("Download Scheduler") {
            if ids.isEmpty {
                Text("Add a torrent or direct download to schedule it.").foregroundStyle(.secondary)
            } else {
                Text("Select downloads to schedule together. Expand a torrent to choose its files.")
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(model.torrents) { torrent in
                            DisclosureGroup(isExpanded: Binding(get: { expanded.contains(torrent.id) }, set: { show in
                                if show {
                                    expanded.insert(torrent.id)
                                } else { expanded.remove(torrent.id) }
                            })) {
                                VStack(alignment: .leading) { fileList(torrent.id) }
                                    .task {
                                        guard files[torrent.id]?.isEmpty != false else { return }
                                        let rows = await model.schedulerFiles(for: torrent.id)
                                        if !Task.isCancelled { files[torrent.id] = rows }
                                    }
                            } label: {
                                row(torrent.id, torrent.name)
                            }
                        }
                        ForEach(direct, id: \.id) { item in
                            row("direct:" + item.id, item.fileName)
                        }
                    }.padding(4)
                }.frame(height: min(180, CGFloat(ids.count * 34 + expanded.count * 110)))
            }
            controls
            if AppSettings.shared.runInBackground {
                Text("Drift must be running for schedules to work.").font(.caption).foregroundStyle(.secondary)
            } else {
                Label("Keep Drift open or enable Run Drift in background in General.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.yellow)
            }
        }
        .onChange(of: model.scheduleControlsTargets, initial: true) { _, targets in
            guard let first = targets.first else { return }
            selection = Set(targets)
            load(first)
            model.scheduleControlsTargets = []
        }
        .onChange(of: ids) { _, available in selection.formIntersection(available) }
    }

    private func load(_ id: String) {
        draft = store.schedule(for: id)
        hasEnd = draft.enabled && draft.durationMinutes > 0
        end = (draft.startMinutes + (hasEnd ? draft.durationMinutes : 120)) % 1440
    }

    private func row(_ id: String, _ name: String) -> some View {
        HStack {
            Toggle(name, isOn: Binding(get: { selection.contains(id) }, set: { checked in
                if checked {
                    if selection.isEmpty { load(id) }
                    selection.insert(id)
                } else { selection.remove(id) }
            })).toggleStyle(.checkbox).lineLimit(1).help(name)
            Spacer()
            if let rule = store.allSchedules[id] {
                Button {
                    selection = [id]
                    load(id)
                } label: {
                    Label(summary(rule), systemImage: "clock")
                }.buttonStyle(.link).help("Edit this schedule")
                Button("Remove", role: .destructive) {
                    store.setSchedule(.init(), for: id)
                    selection.remove(id)
                }.controlSize(.small)
            }
        }
    }

    private func summary(_ rule: TorrentSchedule) -> String {
        let days = rule.weekdays.isEmpty ? "Daily" : rule.weekdays.sorted().map {
            Calendar.current.shortWeekdaySymbols[$0 - 1]
        }.joined(separator: " ")
        let time = { (m: Int) in String(format: "%02d:%02d", m / 60, m % 60) }
        return days + " " + time(rule.startMinutes) + (rule.durationMinutes == 0 ? " · Until finished" : "–" + time((rule.startMinutes + rule.durationMinutes) % 1440))
    }

    @ViewBuilder private func fileList(_ id: String) -> some View {
        let rows = files[id] ?? []
        if files[id] == nil {
            ProgressView().controlSize(.small)
        } else if rows.isEmpty {
            Text("File list unavailable. Reopen after metadata arrives.").foregroundStyle(.secondary)
        } else {
            ForEach(rows.indices, id: \.self) { index in
                Toggle(rows[index].name, isOn: Binding(get: { rows[index].priority != .ignored }, set: { checked in
                    if selection.isEmpty { load(id) }
                    selection.insert(id)
                    files[id]?[index].priority = checked ? .normal : .ignored
                })).toggleStyle(.checkbox).lineLimit(1).help(rows[index].name)
            }
        }
    }

    private var validFiles: Bool {
        selection.allSatisfy { id in
            guard let rows = files[id], !rows.isEmpty else { return true }
            return rows.contains { $0.priority != .ignored }
        }
    }

    private var controls: some View {
        Group {
            DatePicker("Start", selection: time($draft.startMinutes), displayedComponents: .hourAndMinute)
            LabeledContent("End") {
                Picker("End", selection: $hasEnd) {
                    Text("Until download finishes").tag(false)
                    Text("At a specific time").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                if hasEnd {
                    DatePicker("End time", selection: time($end), displayedComponents: .hourAndMinute)
                        .labelsHidden()
                }
            }
            HStack {
                Text("Repeat")
                Button("Every day") { draft.weekdays = [] }
                    .buttonStyle(.borderless)
                    .disabled(draft.weekdays.isEmpty)
                Spacer()
                ForEach([2,3,4,5,6,7,1], id: \.self) { day in
                    let selected = draft.weekdays.isEmpty || draft.weekdays.contains(day)
                    let lastDay = draft.weekdays == [day]
                    Button {
                        draft.toggleWeekday(day)
                    } label: {
                        Text(Calendar.current.shortWeekdaySymbols[day - 1])
                            .font(.callout.weight(.medium))
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .frame(minWidth: 38, minHeight: 24)
                            .background(selected ? Color.blue : Color.secondary.opacity(0.15),
                                        in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(lastDay)
                    .help(lastDay ? "Select another day before removing this one." : Calendar.current.weekdaySymbols[day - 1])
                    .accessibilityLabel(Calendar.current.weekdaySymbols[day - 1])
                    .accessibilityValue(selected ? "Selected" : "Unselected")
                }
            }
            Text((draft.weekdays.isEmpty ? "Every day. " : "On selected days. ") +
                (!hasEnd ? "Runs from the next start until finished or paused." :
                    end < draft.startMinutes ? "Pauses the following day." : "Pauses at the end time."))
                .font(.caption).foregroundStyle(.secondary)
            if selection.contains(where: { !$0.hasPrefix("direct:") }) {
                Toggle("Notify when a torrent finishes", isOn: $draft.notifyOnCompletion)
            }
            if !validFiles { Text("Choose at least one file per torrent.").foregroundStyle(.orange) }
            if hasEnd && end == draft.startMinutes { Text("Choose a different end time.").foregroundStyle(.orange) }
            HStack {
                Text(selection.isEmpty ? "Select a download to save a schedule." : "\(selection.count) selected")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Save Schedule", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(selection.isEmpty || !validFiles || (hasEnd && end == draft.startMinutes) || (!model.isConnected && selection.contains { !$0.hasPrefix("direct:") }))
            }
        }
    }

    private func time(_ minutes: Binding<Int>) -> Binding<Date> {
        Binding(get: {
            Calendar.current.date(bySettingHour: minutes.wrappedValue / 60, minute: minutes.wrappedValue % 60, second: 0, of: .now) ?? .now
        }, set: { value in
            minutes.wrappedValue = Calendar.current.component(.hour, from: value) * 60 + Calendar.current.component(.minute, from: value)
        })
    }

    private func save() {
        draft.enabled = true
        draft.intervalHours = 24
        draft.durationMinutes = hasEnd ? (end - draft.startMinutes + 1440) % 1440 : 0
        draft.scheduledFrom = hasEnd ? nil : Calendar.current.dateInterval(of: .minute, for: .now)?.start
        for id in selection.intersection(ids) {
            if let edits = files[id], let current = model.details(for: id)?.files {
                let wanted = Dictionary(edits.map { ($0.id, $0.priority) }, uniquingKeysWith: { first, _ in first })
                for file in current {
                    if let priority = wanted[file.id], priority != file.priority {
                        model.setFilePriority(file: file, priority: priority, torrentID: id)
                    }
                }
            }
            store.setSchedule(draft, for: id)
        }
        files.removeAll()
        expanded.removeAll()
        selection.removeAll()
        model.evaluateDownloadSchedules()
    }
}
