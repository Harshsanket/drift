#!/bin/bash
# Compare steady-state rule evaluation with the previous release, in isolation.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sourcePath=Sources/Drift/State/TorrentScheduleStore.swift
for version in "${1:-604bcb7}" candidate; do
    if [[ "$version" == candidate ]]; then
        cp "$sourcePath" "$work/scheduler.swift"
    else
        git show "$version:$sourcePath" > "$work/scheduler.swift"
    fi
    cat >> "$work/scheduler.swift" <<'SWIFT'
enum Status { case stopped, seeding, completed, running, probing, done }
struct TorrentSummary { var id:String; var status:Status = .stopped; var progress = 0.5 }
struct DirectDownload {var id:String;var status:Status;func start(){};func pause(){}}
@main struct Benchmark {
    @MainActor static func main() throws {
        let suite = "bench." + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        for count in [0, 100, 1000] {
            let rows = (0..<count).map {TorrentSummary(id:String($0))}
            let rules = Dictionary(uniqueKeysWithValues: rows.map { ($0.id,TorrentSchedule(enabled:true,startMinutes:0,durationMinutes:120)) })
            defaults.set(try JSONEncoder().encode(rules),forKey:"drift.torrentSchedules")
            let store = TorrentScheduleStore(defaults:defaults)
            let start = Calendar.current.startOfDay(for:Date())
            var times = [Double]()
            for n in 0...100 {
                let before = ContinuousClock.now
                store.evaluate(torrents:rows,at:start.addingTimeInterval(Double(n)/5),start:{_ in},stop:{_ in})
                if n>0 {times.append(Double(before.duration(to:.now).components.attoseconds)/1e15)}
            }
            print(count,"ms median / p95",times.sorted()[50], times.sorted()[95])
        }
    }
}
SWIFT
    swiftc -parse-as-library -O "$work/scheduler.swift" -o "$work/measure"
    echo "$version"
    "$work/measure"
done
