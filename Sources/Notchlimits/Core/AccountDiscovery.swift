import Foundation

/// Поиск доступных аккаунтов. Вызывается на каждом цикле обновления,
/// чтобы новые профили подхватывались без перезапуска.
protocol AccountDiscovery {
    func discover() -> [DiscoveredAccount]
    func discover(knownAccounts: [DiscoveredAccount]) -> AccountDiscoveryResult
}

struct AccountDiscoveryResult {
    let accounts: [DiscoveredAccount]
    var unavailable: Set<String> = []
}

extension AccountDiscovery {
    func discover(knownAccounts: [DiscoveredAccount]) -> AccountDiscoveryResult {
        AccountDiscoveryResult(accounts: discover())
    }
}
