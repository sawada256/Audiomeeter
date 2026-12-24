import Foundation
import Combine

struct PluginCatalogEntry: Codable, Identifiable, Equatable {
    var name: String
    var manufacturer: String
    var category: String
    var identifier: String
    var path: String
    var id: String { path + "|" + identifier }
}

struct PluginScanRecord: Codable, Equatable {
    /// Raised when a newer scanner can find or explain more. Only records without any
    /// effect are scanned again for it: "nothing found" used to hide every load error.
    static let currentScanner = 2
    static let maximumAttempts = 3
    var fingerprint: String
    var entries: [PluginCatalogEntry]
    var error: String?
    var scanner: Int? = currentScanner
    /// Crashes and timeouts so far with this version of the plugin; nil for a final answer.
    /// They can depend on the moment (a busy Mac, a licence server), so the next few scans
    /// try again instead of listing the plugin as broken until a full rescan.
    var attempts: Int? = nil

    static func needsScan(_ record: PluginScanRecord?, fingerprint: String) -> Bool {
        guard let record, record.fingerprint == fingerprint else { return true }
        if let attempts = record.attempts { return attempts < maximumAttempts }
        return record.entries.isEmpty && record.scanner != currentScanner
    }
    /// What to remember after `result` replaces `previous`.
    static func merge(_ result: PluginScanRecord, previous: PluginScanRecord?) -> PluginScanRecord {
        guard result.attempts != nil, let previous, previous.fingerprint == result.fingerprint else { return result }
        var merged = result
        merged.attempts = (previous.attempts ?? 0) + 1
        merged.entries = previous.entries // An unchanged plugin that was usable still is.
        return merged
    }
}

/// One scanner process. Waits without occupying a thread, and ends with its task.
private final class PluginScanProcess: @unchecked Sendable {
    enum Outcome { case finished(Int32), timedOut, failed(String) }
    private let process = Process()
    private let lock = NSLock()
    private var expired = false

    func run(_ executable: URL, _ arguments: [String], limit: TimeInterval) async -> Outcome {
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let deadline = DispatchWorkItem { [self] in lock.withLock { expired = true }; stop() }
        defer { deadline.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                process.terminationHandler = { [self] process in
                    continuation.resume(returning: lock.withLock { expired } ? .timedOut : .finished(process.terminationStatus))
                }
                do { try process.run() } catch {
                    process.terminationHandler = nil
                    continuation.resume(returning: .failed(error.localizedDescription)); return
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + limit, execute: deadline)
                if Task.isCancelled { stop() } // Cancelled before the process existed.
            }
        } onCancel: { stop() }
    }
    // SIGKILL: a hung plugin can ignore SIGTERM, and a scanner has nothing to save.
    private func stop() { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
}

@MainActor
final class PluginCatalog: ObservableObject {
    static let shared = PluginCatalog()
    @Published private(set) var entries: [PluginCatalogEntry] = []
    @Published private(set) var scanning = false
    @Published private(set) var progress = ""
    @Published private(set) var failures: [String] = []
    private var records: [String: PluginScanRecord] = [:]
    private var scanTask: Task<Void, Never>?
    private let roots: [URL]
    private let cacheURL: URL
    nonisolated static let defaultRoots = [URL(fileURLWithPath: "/Library/Audio/Plug-Ins/VST3"),
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Audio/Plug-Ins/VST3")]
    nonisolated static let defaultCache = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Audiomeeter/plugin-catalog.json")
    /// Longer than one plugin needs, because several are scanned at a time.
    let scanLimit: TimeInterval
    /// Scanning is mostly waiting for disk, signature and licence checks; a few at a time
    /// shorten a first scan of a large library without starving the running mixer.
    nonisolated static let parallelScans = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))

    init(roots: [URL] = defaultRoots, cacheURL: URL = defaultCache, scanLimit: TimeInterval = 60) {
        self.roots = roots; self.cacheURL = cacheURL; self.scanLimit = scanLimit
        if let data = try? Data(contentsOf: cacheURL),
           let cache = try? JSONDecoder().decode([String: PluginScanRecord].self, from: data) {
            records = cache
        }
        publish()
    }

    func cancel() { scanTask?.cancel() }

    func scan(force: Bool = false) {
        guard !scanning else { return }
        guard PluginRuntime.shared.available else { progress = L10n.text("VST3ホストが利用できません。"); return }
        scanning = true
        scanTask = Task {
            let roots = self.roots, known = records, limit = scanLimit
            // Off the main thread: reading a few hundred bundles made opening the picker stall.
            let (paths, pending) = await Task.detached(priority: .utility) {
                let paths = Self.discover(roots)
                let pending = paths.map { ($0, Self.fingerprint($0)) }.filter { force || PluginScanRecord.needsScan(known[$0.0.path], fingerprint: $0.1) }
                return (paths, pending)
            }.value
            let pathSet = Set(paths.map(\.path))
            records = records.filter { pathSet.contains($0.key) }
            publish()
            var finished = paths.count - pending.count, saved = Date()
            await withTaskGroup(of: (URL, PluginScanRecord?).self) { group in
                var waiting = pending.makeIterator()
                func startNext() {
                    guard !Task.isCancelled, let (url, fingerprint) = waiting.next() else { return }
                    group.addTask(priority: .utility) { (url, await Self.inspect(url, fingerprint: fingerprint, limit: limit)) }
                }
                for _ in 0..<Self.parallelScans { startNext() }
                while let (url, record) = await group.next() {
                    finished += 1
                    progress = "\(finished) / \(paths.count) · \(url.deletingPathExtension().lastPathComponent)"
                    if let record {
                        records[url.path] = PluginScanRecord.merge(record, previous: records[url.path])
                        publish()
                        if Date().timeIntervalSince(saved) > 2 { save(); saved = Date() }
                    }
                    startNext()
                }
            }
            if !pending.isEmpty || records.count != known.count { save() }
            progress = Task.isCancelled ? L10n.text("スキャンを停止しました") : L10n.text("{0} エフェクト · {1} 件の読込エラー", [String(describing: entries.count), String(describing: failures.count)])
            scanning = false
            scanTask = nil
        }
    }

    private func publish() {
        entries = records.values.flatMap(\.entries).filter { FileManager.default.fileExists(atPath: $0.path) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        failures = records.sorted { $0.key < $1.key }.compactMap { path, record in
            record.error.map { "\(URL(fileURLWithPath: path).lastPathComponent): \($0)" }
        }
    }
    private func save() {
        try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(records) { try? data.write(to: cacheURL, options: .atomic) }
    }
    nonisolated private static func discover(_ roots: [URL]) -> [URL] {
        let manager = FileManager.default
        var results: [String: URL] = [:]
        for root in roots {
            guard let enumerator = manager.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in enumerator where url.pathExtension.lowercased() == "vst3" {
                results[url.resolvingSymlinksInPath().path] = url.resolvingSymlinksInPath()
                enumerator.skipDescendants()
            }
        }
        return results.values.sorted { $0.path < $1.path }
    }
    nonisolated private static func fingerprint(_ url: URL) -> String {
        let executable = Bundle(url: url)?.executableURL ?? url
        return [url, executable].map {
            let values = try? $0.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return "\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0):\(values?.fileSize ?? 0)"
        }.joined(separator: "|")
    }
    /// nil when the scan was cancelled.
    nonisolated private static func inspect(_ url: URL, fingerprint: String, limit: TimeInterval) async -> PluginScanRecord? {
        func failure(_ text: String, retry: Bool = false) -> PluginScanRecord {
            PluginScanRecord(fingerprint: fingerprint, entries: [], error: text, attempts: retry ? 1 : nil)
        }
        if let problem = PluginBundle.problem(url.path) { return failure(problem) }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("vm-scan-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: output) }
        let outcome = await PluginScanProcess().run(PluginRuntime.workerURL, ["--scan", url.path, output.path], limit: limit)
        if Task.isCancelled { return nil }
        struct Answer: Decodable { var entries: [PluginCatalogEntry]; var error: String }
        // The answer is written whole or not at all, so it counts however the process ended.
        if let data = try? Data(contentsOf: output), let answer = try? JSONDecoder().decode(Answer.self, from: data) {
            return answer.error.isEmpty ? PluginScanRecord(fingerprint: fingerprint, entries: answer.entries, error: nil) : failure(PluginBundle.describe(answer.error))
        }
        switch outcome {
        case .timedOut: return failure(L10n.text("{0}秒でタイムアウト", [String(Int(limit))]), retry: true)
        case .finished(let status): return failure(L10n.text("スキャン中にプラグインが異常終了しました（コード {0}）", [String(status)]), retry: true)
        case .failed(let reason): return failure(reason, retry: true)
        }
    }
}
