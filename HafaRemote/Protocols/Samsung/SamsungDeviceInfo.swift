import Foundation

/// Capability details read from a Samsung TV before pairing.
/// The optional MAC is protected local metadata and must never be logged.
struct SamsungDeviceInfo: Equatable, Sendable {
    let reportedDeviceID: String
    let modelName: String
    let firmwareVersion: String?
    let supportsTokenAuthentication: Bool
    let networkConnection: SamsungNetworkConnection
    let macAddress: SamsungMACAddress?
    let powerState: TVPowerState
    let displayName: String?
    let discoveryDUID: String?

    init(
        reportedDeviceID: String,
        modelName: String,
        firmwareVersion: String?,
        supportsTokenAuthentication: Bool,
        networkConnection: SamsungNetworkConnection = .unavailable,
        macAddress: SamsungMACAddress? = nil,
        powerState: TVPowerState = .unknown,
        displayName: String? = nil,
        discoveryDUID: String? = nil
    ) {
        self.reportedDeviceID = reportedDeviceID
        self.modelName = modelName
        self.firmwareVersion = firmwareVersion
        self.supportsTokenAuthentication = supportsTokenAuthentication
        self.networkConnection = networkConnection
        self.macAddress = macAddress
        self.powerState = powerState
        self.displayName = displayName
        self.discoveryDUID = discoveryDUID
    }
}

protocol SamsungDeviceInfoProviding: Sendable {
    func fetchDeviceInfo(at address: PrivateIPv4Address) async throws -> SamsungDeviceInfo
}

/// Reads the reviewed pairing and wake fields from the television's local endpoint.
actor SamsungDeviceInfoClient: SamsungDeviceInfoProviding {
    private let session: URLSession
    private let redirectDelegate: SamsungRedirectRejectingDelegate?

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
            redirectDelegate = nil
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 6
            configuration.timeoutIntervalForResource = 8
            configuration.waitsForConnectivity = false
            let redirectDelegate = SamsungRedirectRejectingDelegate()
            self.redirectDelegate = redirectDelegate
            self.session = URLSession(
                configuration: configuration,
                delegate: redirectDelegate,
                delegateQueue: nil
            )
        }
    }

    func fetchDeviceInfo(at address: PrivateIPv4Address) async throws -> SamsungDeviceInfo {
        guard let url = URL(string: "http://\(address.rawValue):8001/api/v2/") else {
            throw SamsungDeviceInfoError.invalidEndpoint
        }

        do {
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                httpResponse.statusCode == 200
            else {
                throw SamsungDeviceInfoError.unavailable
            }

            return try SamsungDeviceInfoParser.parse(data)
        } catch let error as SamsungDeviceInfoError {
            throw error
        } catch is DecodingError {
            throw SamsungDeviceInfoError.invalidResponse
        } catch {
            throw SamsungDeviceInfoError.unavailable
        }
    }
}

final class SamsungRedirectRejectingDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    deinit {}

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

enum SamsungDeviceInfoParser {
    static func powerState(from value: String?) -> TVPowerState {
        switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "on": .on
        case "standby", "off": .standby
        default: .unknown
        }
    }

    static func parse(_ data: Data) throws -> SamsungDeviceInfo {
        let envelope: SamsungDeviceInfoEnvelope
        do {
            envelope = try JSONDecoder().decode(SamsungDeviceInfoEnvelope.self, from: data)
        } catch {
            throw SamsungDeviceInfoError.invalidResponse
        }

        let modelName = envelope.device.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let reportedDeviceID =
            envelope.device.id?.nonemptyTrimmed ?? envelope.device.duid?.nonemptyTrimmed
        guard !modelName.isEmpty, let reportedDeviceID else {
            throw SamsungDeviceInfoError.invalidResponse
        }

        let networkConnection =
            switch envelope.device.networkType?.nonemptyTrimmed?.lowercased() {
            case "wired", "ethernet":
                SamsungNetworkConnection.wired
            case "wireless", "wifi", "wi-fi":
                SamsungNetworkConnection.wireless
            default:
                SamsungNetworkConnection.unavailable
            }
        let macAddress =
            networkConnection == .wireless
            ? envelope.device.wifiMac?.nonemptyTrimmed.flatMap { try? SamsungMACAddress($0) }
            : nil

        return SamsungDeviceInfo(
            reportedDeviceID: reportedDeviceID,
            modelName: modelName,
            firmwareVersion: envelope.device.firmwareVersion?.nonemptyTrimmed,
            supportsTokenAuthentication: envelope.device.tokenAuthSupport?.lowercased() == "true",
            networkConnection: networkConnection,
            macAddress: macAddress,
            powerState: powerState(from: envelope.device.powerState?.value),
            displayName: envelope.device.name?.nonemptyTrimmed,
            discoveryDUID: envelope.device.duid?.nonemptyTrimmed
        )
    }
}

private struct SamsungDeviceInfoEnvelope: Decodable {
    let device: Device

    struct Device: Decodable {
        let id: String?
        let duid: String?
        let name: String?
        let modelName: String
        let firmwareVersion: String?
        let tokenAuthSupport: String?
        let networkType: String?
        let wifiMac: String?
        let powerState: SamsungReportedPowerState?

        enum CodingKeys: String, CodingKey {
            case id
            case duid
            case name
            case modelName
            case firmwareVersion
            case tokenAuthSupport = "TokenAuthSupport"
            case networkType
            case wifiMac
            case powerState = "PowerState"
        }
    }
}

extension String {
    fileprivate var nonemptyTrimmed: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

enum SamsungDeviceInfoError: LocalizedError, Equatable, Sendable {
    case invalidEndpoint
    case unavailable
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            "That TV address could not be used."
        case .unavailable:
            "Hafa Remote could not reach a compatible TV at that address. Check the address and Wi-Fi network."
        case .invalidResponse:
            "A device responded, but it did not identify itself as a supported TV."
        }
    }
}

private struct SamsungReportedPowerState: Decodable {
    let value: String?
    init(from decoder: Decoder) throws {
        value = try? decoder.singleValueContainer().decode(String.self)
    }
}
