import Foundation
import Network

@MainActor
class ServerBrowser: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    @Published var discoveredServers: [DiscoveredServer] = []
    var manualSelection = false
    /// QR で選んだ Mac の名前。見つかったら，ほかより先にこれにつなぐ。
    private(set) var preferredName: String?
    /// QR で受け取った PIN（Mac の名前ごと）。まだ見つかっていない Mac の分を，見つかったときに保存する。
    private var pendingPINs: [String: String] = [:]
    private let browser = NetServiceBrowser()

    /// QR で選んだ Mac を覚える。PIN があれば，見つかったときにその接続先へ保存する。
    func prefer(name: String?, pin: String?) {
        preferredName = name
        if let name, let pin { pendingPINs[name] = pin }
    }

    /// 自動でつなぐ先。QR で選んだ Mac が見つかっていればそれ，なければ最初に見つかったもの。
    func autoConnectTarget() -> DiscoveredServer? {
        if let preferredName,
           let preferred = discoveredServers.first(where: { $0.name == preferredName && $0.address != nil }) {
            return preferred
        }
        return discoveredServers.first { $0.address != nil }
    }

    /// 見つかっている Mac に，QR で受け取った PIN を保存する（保存したら覚えておく必要はない）。
    func applyPendingPIN(to server: DiscoveredServer) {
        guard let address = server.address, let pin = pendingPINs.removeValue(forKey: server.name) else { return }
        ServerAuth.setPIN(pin, for: address)
    }

    override init() {
        super.init()
        browser.delegate = self
    }

    func startBrowsing() {
        discoveredServers.removeAll()
        browser.searchForServices(ofType: "_myvideoserver._tcp.", inDomain: "local.")
    }

    func stopBrowsing() {
        browser.stop()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        let newServer = DiscoveredServer(name: service.name, service: service)
        if !discoveredServers.contains(where: { $0.name == newServer.name }) {
            discoveredServers.append(newServer)
            service.delegate = self
            service.resolve(withTimeout: 5.0)
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        discoveredServers.removeAll { $0.service == service }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let host = sender.hostName,
              let index = discoveredServers.firstIndex(where: { $0.service == sender }) else { return }

        let port = sender.port
        // Bonjour の完全修飾名を Cookie のホスト名に合わせる．
        let normalizedHost = host.hasSuffix(".") ? String(host.dropLast()) : host
        let addressString = "http://\(normalizedHost):\(port)"
        // QR で受け取った PIN を，つなぐ前に保存しておく（つないだときに PIN の入力を出さない）。
        if let pin = pendingPINs.removeValue(forKey: sender.name) {
            ServerAuth.setPIN(pin, for: addressString)
        }

        DispatchQueue.main.async {
            guard self.discoveredServers.indices.contains(index) else { return }
            self.discoveredServers[index].address = addressString
        }
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String : NSNumber]) {
        discoveredServers.removeAll { $0.service == sender }
    }
}
