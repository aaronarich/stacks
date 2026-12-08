import Foundation
import Network
import Observation

/// Watches system network reachability with `NWPathMonitor` and classifies transient connectivity
/// failures so Stacks can quietly retry with exponential backoff instead of popping up alerts on wake.
@Observable
final class NetworkMonitor {
    static let shared = NetworkMonitor()

    /// Posted on the main actor when the system network path transitions from unsatisfied to satisfied.
    nonisolated static let didBecomeReachable = Notification.Name("StacksNetworkDidBecomeReachable")

    private(set) var isPathSatisfied = true

    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private let queue = DispatchQueue(label: "com.aaronrich.Stacks.NetworkMonitor", qos: .utility)
    @ObservationIgnored private var started = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasSatisfied = self.isPathSatisfied
                self.isPathSatisfied = satisfied
                if !wasSatisfied && satisfied {
                    DiagnosticsLog.record(.info, category: "Network", "Network path became reachable")
                    NotificationCenter.default.post(name: Self.didBecomeReachable, object: nil)
                } else if wasSatisfied && !satisfied {
                    DiagnosticsLog.record(.info, category: "Network", "Network path unsatisfied")
                }
            }
        }
        monitor.start(queue: queue)
    }

    /// True for offline, DNS, wake-up socket reset, and timeout errors where retrying quietly is
    /// better than interrupting the user with a modal alert.
    nonisolated static func isConnectivityError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet,
                 .networkConnectionLost,
                 .cannotFindHost,
                 .cannotConnectToHost,
                 .dnsLookupFailed,
                 .timedOut,
                 .dataNotAllowed,
                 .internationalRoamingOff,
                 .callIsActive:
                return true
            default:
                break
            }
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            let code = URLError.Code(rawValue: nsError.code)
            switch code {
            case .notConnectedToInternet,
                 .networkConnectionLost,
                 .cannotFindHost,
                 .cannotConnectToHost,
                 .dnsLookupFailed,
                 .timedOut,
                 .dataNotAllowed,
                 .internationalRoamingOff,
                 .callIsActive:
                return true
            default:
                break
            }
        }

        if nsError.domain == NSPOSIXErrorDomain {
            switch Int32(nsError.code) {
            case ENETDOWN, ENETUNREACH, EHOSTDOWN, EHOSTUNREACH, ECONNRESET, ETIMEDOUT, ECONNREFUSED:
                return true
            default:
                break
            }
        }

        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isConnectivityError(underlying)
        }
        return false
    }
}
