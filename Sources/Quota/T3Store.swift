import Foundation
import Observation

@MainActor @Observable
final class T3Store {
    var accounts: [T3Account] = []
    var limitAccounts: [String: T3LimitAccount] = [:]
    var pools: [T3Pool] = []
    var errors: [String: String] = [:]
    var summary: T3Summary?
    var summaryError: String?
    var historyDate: Date?
    var refreshing = false
    var historyLoading = false
    var days = 30
    var metric = T3Metric.limits {
        didSet {
            if !suppressMetricSave {
                defaults.set(metric.rawValue, forKey: Self.metricKey)
                hasSavedMetric = true
            }
        }
    }
    var selectedProvider: T3Provider?
    var notices: [String] = []
    private static let metricKey = "t3-port-metric"
    private let defaults: UserDefaults
    private var hasSavedMetric = false
    private var suppressMetricSave = false
    private let poolEngine = T3PoolEngine()
    private var poolRevision = 0
    private let source: T3Source
    private let history: T3History
    private var timer: Task<Void, Never>?
    private var lastRefresh = Date.distantPast
    init(source: T3Source = T3Source(), defaults: UserDefaults = .standard) {
        self.source = source; self.defaults = defaults; history = T3History(source: source)
        accounts = source.accounts()
        if let saved = defaults.string(forKey: Self.metricKey), let restored = T3Metric(rawValue: saved) {
            suppressMetricSave = true; metric = restored; suppressMetricSave = false; hasSavedMetric = true
        }
        if let data = defaults.data(forKey: "t3-port-summary"), let cached = try? JSONDecoder().decode(T3Summary.self, from: data) { summary = cached }
        if let data = defaults.data(forKey: "t3-port-limits"), let cached = try? JSONDecoder().decode([String: T3LimitAccount].self, from: data) { limitAccounts = cached.filter { id, snapshot in snapshot.driver != "antigravity" && accounts.contains { $0.id == id } }; rebuildPools() }
    }
    func start() {
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
                await self?.refresh()
            }
        }
        Task { await refresh() }
    }
    func refresh() async {
        guard !refreshing, Date().timeIntervalSince(lastRefresh) > 5 else { return }
        refreshing = true; lastRefresh = Date(); accounts = source.accounts()
        let activeIDs = Set(accounts.map(\.id))
        limitAccounts = limitAccounts.filter { activeIDs.contains($0.key) }; errors = errors.filter { activeIDs.contains($0.key) }
        let reader = T3LimitReader(source: source)
        async let historyRefresh: () = refreshHistory(scan: true)
        await withTaskGroup(of: (String, Result<T3LimitAccount, Error>).self) { group in
            for account in accounts {
                group.addTask {
                    do { return (account.id, .success(try await reader.fetch(account))) }
                    catch { return (account.id, .failure(error)) }
                }
            }
            for await (id, result) in group {
                guard let account = accounts.first(where: { $0.id == id }) else { continue }
                switch result {
                case .success(let snapshot): limitAccounts[id] = snapshot; errors[id] = nil
                case .failure(let error):
                    if account.provider == .antigravity || account.provider == .opencode { limitAccounts[id] = nil }
                    errors[id] = (error as? UsageFailure)?.message ?? "Could not read limits."
                }
                rebuildPools()
            }
        }
        await historyRefresh
        if !hasSavedMetric && limitAccounts.isEmpty && (summary?.totalTokens ?? 0) > 0 && metric == .limits {
            suppressMetricSave = true; metric = .tokens; suppressMetricSave = false
        }
        if let data = try? JSONEncoder().encode(limitAccounts) { defaults.set(data, forKey: "t3-port-limits") }
        refreshing = false
    }
    func refreshHistory(scan: Bool = false) async {
        guard !historyLoading else { return }
        historyLoading = true
        let requestedDays = days, requestedProvider = selectedProvider
        do {
            let result = try await history.summary(days: requestedDays, provider: requestedProvider?.rawValue, scan: scan)
            summary = result.0; historyDate = result.1; notices = result.2; summaryError = nil
            if let data = try? JSONEncoder().encode(result.0) { defaults.set(data, forKey: "t3-port-summary") }
        } catch { summaryError = (error as? UsageFailure)?.message ?? "Could not read usage history." }
        historyLoading = false
        if days != requestedDays || selectedProvider != requestedProvider { await refreshHistory() }
    }
    func selectDays(_ value: Int) { days = value; Task { await refreshHistory() } }
    func selectProvider(_ provider: T3Provider?) { selectedProvider = provider; rebuildPools(); Task { await refreshHistory() } }
    func addAccount(provider: T3Provider, name: String) throws -> T3Account {
        let account = try source.localAccounts.add(provider: provider, name: name)
        accounts = source.accounts()
        return account
    }
    func removeAccount(_ account: T3Account) throws {
        try source.localAccounts.remove(account)
        accounts = source.accounts(); limitAccounts[account.id] = nil; errors[account.id] = nil
        rebuildPools()
        if let data = try? JSONEncoder().encode(limitAccounts) { defaults.set(data, forKey: "t3-port-limits") }
    }
    func restoreAccounts() throws { try source.localAccounts.restoreDiscovered(); accounts = source.accounts() }
    private func rebuildPools() {
        poolRevision += 1
        let revision = poolRevision
        let selected = Array(limitAccounts.values.filter { selectedProvider == nil || T3Provider.from(driver: $0.driver) == selectedProvider })
        guard !selected.isEmpty else { pools = []; return }
        Task {
            do {
                let result = try await poolEngine.pools(selected)
                guard revision == poolRevision else { return }
                pools = result
            } catch {
                if revision == poolRevision { summaryError = "Could not combine account limits." }
            }
        }
    }
}
