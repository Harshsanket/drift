#!/bin/bash
# Compare steady-state rule evaluation with the previous release, in isolation.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sourcePath=Sources/Drift/State/TorrentScheduleStore.swift
for version in "${1:-76f55e4}" candidate; do
    if [[ "$version" == candidate ]]; then
        cp "$sourcePath" "$work/scheduler.swift"
    else
        git show "$version:$sourcePath" > "$work/scheduler.swift"
    fi
    cat >> "$work/scheduler.swift" <<'SWIFT'
struct PowerManagementManager {
    static let shared = PowerManagementManager()
    func cancelFile(_ id: String) {}
    func cancelAutomaticResume(for ids: Set<String>) {}
}
enum Status { case idle, stopped, seeding, completed, running, probing, done }
struct TorrentSummary { var id:String; var status:Status = .stopped; var progress = 0.5 }
struct DirectDownload {var id:String;var status:Status;func start(){};func pause(){}}
@main struct Benchmark {
    @MainActor static func main() throws {
        for (count, scheduled) in [(0,0), (100,100), (1000,10), (1000,1000)] {
            let suite = "bench." + UUID().uuidString
            let defaults = UserDefaults(suiteName:suite)!
            defer { defaults.removePersistentDomain(forName:suite) }
            let rows = (0..<count).map {TorrentSummary(id:String($0))}
            let rules = Dictionary(uniqueKeysWithValues: rows.prefix(scheduled).map { ($0.id,TorrentSchedule(enabled:true,startMinutes:0,durationMinutes:120)) })
            defaults.set(try JSONEncoder().encode(rules),forKey:"drift.torrentSchedules")
            let store = TorrentScheduleStore(defaults:defaults)
            let start = Calendar.current.startOfDay(for:Date())
            var times = [Double]()
            var starts: [String] = []
            for n in 0...100 {
                let before = ContinuousClock.now
                store.evaluate(torrents:rows,at:start.addingTimeInterval(Double(n)/5),start:{starts.append(contentsOf: $0)},stop:{_ in})
                if n>0 {times.append(Double(before.duration(to:.now).components.attoseconds)/1e15)}
            }
            precondition(starts.count == scheduled && Set(starts) == Set(rules.keys), "Expected each scheduled transfer to start exactly once")
            print(count, "rows", scheduled, "scheduled ms median / p95",times.sorted()[50], times.sorted()[95])
        }
    }
}
SWIFT
    swiftc -parse-as-library -O "$work/scheduler.swift" -o "$work/measure"
    echo "$version"
    "$work/measure"
done
