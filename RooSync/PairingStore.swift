import Foundation
import Network
import RooSyncCore

struct PairingInvite: Equatable, Sendable, Identifiable {
    let id: String
    let endpoint: String
    let address: String
    let network: String
    let fingerprint: String
    let url: String

    var endpointHost: String {
        if endpoint.hasPrefix("["), let closing = endpoint.firstIndex(of: "]") {
            return String(endpoint[endpoint.index(after: endpoint.startIndex)..<closing])
        }
        return endpoint.split(separator: ":").dropLast().joined(separator: ":")
    }

    static func parse(_ raw: String) throws -> PairingInvite {
        var error: NSError?
        let json = RoosyncmobileParsePairingInvite(raw, &error)
        if let error { throw error }
        guard let data = json.data(using: .utf8),
              let value = try JSONSerialization.jsonObject(with: data) as? [String: String],
              let id = value["id"], let endpoint = value["endpoint"],
              let address = value["address"], let network = value["network"],
              let fingerprint = value["fingerprint"], let url = value["url"] else {
            throw PairingError.invalidInvite
        }
        return PairingInvite(id: id, endpoint: endpoint, address: address, network: network, fingerprint: fingerprint, url: url)
    }
}

enum PairingError: LocalizedError {
    case invalidInvite
    case tailscaleNotFound
    case noTCPListener
    case selfInvite
    case duplicateDevice
    case pairingNotSaved
    case restrictionConflict(String)

    var errorDescription: String? {
        switch self {
        case .invalidInvite: "This is not a valid RooSync pairing invite."
        case .tailscaleNotFound: "No active Tailscale connection was found. Open the Tailscale app and connect to your tailnet first."
        case .noTCPListener: "Syncthing has no healthy TCP listener for the tailnet address. Enable a TCP listener in the connection settings first."
        case .selfInvite: "This invite belongs to this device itself; open it on the other device instead."
        case .duplicateDevice: "This device is already added."
        case .pairingNotSaved: "The pairing was not saved with the invited endpoint."
        case let .restrictionConflict(networks): "This device is restricted to \(networks), which excludes the invited tailnet address. Adjust the device entry yourself if you really want this pairing."
        }
    }
}

enum TailscaleInterface {
    static func tailscaleAddress() -> (host: String, isV6: Bool)? {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
        defer { freeifaddrs(interfaces) }
        var v6ByInterface: [String: String] = [:]
        var v4ByInterface: [String: String] = [:]
        var cursor = first
        while true {
            let interface = cursor.pointee
            let name = String(cString: interface.ifa_name)
            let isUp = (interface.ifa_flags & UInt32(IFF_UP)) != 0
            if name.hasPrefix("utun"), isUp, let address = interface.ifa_addr {
                let family = address.pointee.sa_family
                if family == sa_family_t(AF_INET6) {
                    var host = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { socket in
                        var sin = socket.pointee.sin6_addr
                        inet_ntop(AF_INET6, &sin, &host, socklen_t(INET6_ADDRSTRLEN))
                    }
                    let value = hostString(host)
                    if RoosyncmobileValidPairingNodeAddr(value), isTailscaleIPv6(value) {
                        v6ByInterface[name] = value
                    }
                } else if family == sa_family_t(AF_INET) {
                    var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { socket in
                        var sin = socket.pointee.sin_addr
                        inet_ntop(AF_INET, &sin, &host, socklen_t(INET_ADDRSTRLEN))
                    }
                    let value = hostString(host)
                    if RoosyncmobileValidPairingNodeAddr(value), value.hasPrefix("100.") {
                        v4ByInterface[name] = value
                    }
                }
            }
            guard let next = interface.ifa_next else { break }
            cursor = next
        }
        for (name, v6) in v6ByInterface {
            if let v4 = v4ByInterface[name] {
                return (v4, false)
            }
            return (v6, true)
        }
        return nil
    }

    private static func isTailscaleIPv6(_ host: String) -> Bool {
        guard let address = IPv6Address(host) else { return false }
        let bytes = address.rawValue
        return bytes[0] == 0xfd && bytes[1] == 0x7a && bytes[2] == 0x11 && bytes[3] == 0x5c
            && bytes[4] == 0xa1 && bytes[5] == 0xe0
    }

    private static func hostString(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

@MainActor
final class NetworkConfigGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

func intersectNetworksForLANOnly(_ rules: [String]) throws -> [String] {
    var error: NSError?
    let joined = rules.joined(separator: "\n")
    let result = RoosyncmobileIntersectNetworksForLANOnly(joined, &error)
    if let error { throw error }
    return result.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
}

func networkRulesAllow(_ rules: [String], host: String) -> Bool {
    var error: NSError?
    var allowed = ObjCBool(false)
    RoosyncmobilePairingRuleAllows(rules.joined(separator: "\n"), host, &allowed, &error)
    if error != nil { return false }
    return allowed.boolValue
}

@MainActor
extension SyncStore {
    var networkGate: NetworkConfigGate { Self.sharedNetworkGate }

    private static let sharedNetworkGate = NetworkConfigGate()

    func tailscaleInvite() async throws -> PairingInvite {
        try await coreStartupTask.value
        guard let tailscale = TailscaleInterface.tailscaleAddress() else {
            throw PairingError.tailscaleNotFound
        }
        let status = try await api.systemStatus()
        guard let myID = status["myID"] as? String, !myID.isEmpty else {
            throw APIError.invalidResponse
        }
        guard let services = status["connectionServiceStatus"] as? [String: Any] else {
            throw PairingError.noTCPListener
        }
        guard let port = tcpListenerPort(services: services, host: tailscale.host, isV6: tailscale.isV6) else {
            throw PairingError.noTCPListener
        }
        let endpoint: String
        if tailscale.isV6 {
            endpoint = "[\(tailscale.host)]:\(port)"
        } else {
            endpoint = "\(tailscale.host):\(port)"
        }
        let rawURL = "roosync://pair/v1?id=\(myID)&endpoint=\(endpoint.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? endpoint)"
        return try PairingInvite.parse(rawURL)
    }

    private func tcpListenerPort(services: [String: Any], host: String, isV6: Bool) -> Int? {
        var wildcardPort: Int?
        var exactPort: Int?
        for (listen, info) in services {
            guard listen.hasPrefix("tcp"), listen.contains("://") else { continue }
            if let entry = info as? [String: Any], let failure = entry["error"] as? String, !failure.isEmpty {
                continue
            }
            guard let schemeEnd = listen.range(of: "://") else { continue }
            let hostport = String(listen[schemeEnd.upperBound...])
            guard let (listenHost, port) = splitHostPort(hostport) else { continue }
            if listenHost == host {
                exactPort = port
            } else if listenHost == "0.0.0.0", !isV6 {
                wildcardPort = wildcardPort ?? port
            } else if listenHost == "::", isV6 {
                wildcardPort = wildcardPort ?? port
            }
        }
        return exactPort ?? wildcardPort
    }

    private func splitHostPort(_ hostport: String) -> (String, Int)? {
        if hostport.hasPrefix("["), let closing = hostport.firstIndex(of: "]") {
            let host = String(hostport[hostport.index(after: hostport.startIndex)..<closing])
            let rest = hostport[hostport.index(after: closing)...]
            guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()) else { return nil }
            return (host, port)
        }
        guard let colon = hostport.lastIndex(of: ":") else { return nil }
        let host = String(hostport[..<colon])
        guard let port = Int(hostport[hostport.index(after: colon)...]) else { return nil }
        return (host, port)
    }

    func connectInvite(_ invite: PairingInvite) async throws {
        try await coreStartupTask.value
        await networkGate.acquire()
        do {
            defer { networkGate.release() }
            let freshID = try await api.status()
            guard Self.canonicalID(invite.id) != Self.canonicalID(freshID) else {
                throw PairingError.selfInvite
            }
            let configurations = try await api.deviceConfigurations()
            let existing = configurations.first { configuration in
                guard let id = configuration["deviceID"] as? String else { return false }
                return Self.canonicalID(id) == Self.canonicalID(invite.id)
            }
            if let existing {
                let originalRules: [String]
                if preferences.lanOnly, let saved = originalAllowedNetworks(deviceID: invite.id) {
                    originalRules = saved
                } else {
                    originalRules = existing["allowedNetworks"] as? [String] ?? []
                }
                if !originalRules.isEmpty, !networkRulesAllow(originalRules, host: invite.endpointHost) {
                    throw PairingError.restrictionConflict(originalRules.joined(separator: ", "))
                }
            }
            var effectiveNetworks = [invite.network]
            if preferences.lanOnly {
                effectiveNetworks = try intersectNetworksForLANOnly([invite.network])
            }
            if existing != nil {
                try await api.pinDevice(invite.id, address: invite.address, networks: effectiveNetworks)
            } else {
                try await api.addPairedDevice(id: invite.id, address: invite.address, allowedNetworks: effectiveNetworks)
            }
            try await verifySavedPairing(invite, networks: effectiveNetworks)
            if preferences.lanOnly {
                setOriginalAllowedNetworks([invite.network], deviceID: invite.id)
            }
        }
        await refresh()
    }

    private func verifySavedPairing(_ invite: PairingInvite, networks: [String]) async throws {
        let configurations = try await api.deviceConfigurations()
        guard let saved = configurations.first(where: {
            guard let id = $0["deviceID"] as? String else { return false }
            return Self.canonicalID(id) == Self.canonicalID(invite.id)
        }) else {
            throw PairingError.pairingNotSaved
        }
        let addresses = saved["addresses"] as? [String] ?? []
        guard addresses.filter({ $0 == invite.address }).count == 1, addresses.count == 1 else {
            throw PairingError.pairingNotSaved
        }
        let savedNetworks = saved["allowedNetworks"] as? [String] ?? []
        guard savedNetworks == networks else {
            throw PairingError.pairingNotSaved
        }
    }

    static func canonicalID(_ value: String) -> String {
        canonicalDeviceID(value)
    }
}
