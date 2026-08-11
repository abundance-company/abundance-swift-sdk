import Foundation

/// Client for the fleet API — the cloud service that tracks every manufactured
/// device's firmware track. HTTPS with a bearer token on every request;
/// nothing here touches the device itself, so it works away from the camera's
/// SoftAP.
///
/// This is deliberately a single call. Factory Wi-Fi credentials and camera
/// calibration are sensitive and enumerable by factory UUID, so they are
/// delivered out of band as a batch (a zip handed to the customer), never
/// fetched live through this client.
///
/// Responses answer inside the fleet envelope
/// `{"success": bool, "data": ..., "error": {"message": ...}}`; an envelope
/// with `success == false` (or a non-2xx status) throws
/// `AbundanceError.cloud` carrying the server's message.
public struct AbundanceFleetClient: Sendable {
    private let baseURL: URL
    private let token: String
    private let session: URLSession

    public init(baseURL: URL, token: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
    }

    // MARK: - Calls

    /// Asks the fleet whether newer firmware exists for `deviceID` running
    /// `firmwareVersion` (`GET /v1/fleet/firmware/latest`).
    public func checkFirmware(deviceID: String, firmwareVersion: String) async throws -> FleetFirmwareCheck {
        try await getJSON("/v1/fleet/firmware/latest", query: [
            URLQueryItem(name: "device_id", value: deviceID),
            URLQueryItem(name: "firmware_version", value: firmwareVersion),
        ])
    }

    /// One-call launch check: reads the last paired device from `store` and
    /// asks the fleet whether newer firmware exists for it. Nil when nothing
    /// has been paired yet — no record means nothing to check.
    public func checkForUpdate(using store: PairedDeviceStore) async throws -> FleetFirmwareCheck? {
        guard let record = store.load() else { return nil }
        return try await checkFirmware(
            deviceID: record.deviceID,
            firmwareVersion: record.firmwareVersion
        )
    }

    // MARK: - Envelope plumbing

    private struct Envelope<T: Decodable>: Decodable {
        let success: Bool
        let data: T?
        let error: ErrorBody?
    }

    private struct ErrorBody: Decodable {
        let message: String
    }

    private func getJSON<T: Decodable & Sendable>(_ path: String, query: [URLQueryItem]) async throws -> T {
        let request = makeRequest(path, query: query, accept: "application/json")
        let (data, response) = try await perform(request)
        let envelope: Envelope<T>
        do {
            envelope = try JSONDecoder().decode(Envelope<T>.self, from: data)
        } catch {
            // A non-2xx body outside the envelope contract (a proxy error
            // page) reports the status, not a field-level decode failure.
            guard (200..<300).contains(response.statusCode) else {
                throw AbundanceError.unexpectedStatus(response.statusCode)
            }
            throw AbundanceError.decoding(String(describing: error))
        }
        guard (200..<300).contains(response.statusCode), envelope.success else {
            throw AbundanceError.cloud(
                message: envelope.error?.message
                    ?? "fleet API failure (HTTP \(response.statusCode))"
            )
        }
        guard let payload = envelope.data else {
            throw AbundanceError.decoding("fleet envelope claims success but carries no data")
        }
        return payload
    }

    // MARK: - Request plumbing

    private func makeRequest(_ path: String, query: [URLQueryItem], accept: String) -> URLRequest {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            preconditionFailure("unbuildable fleet URL from \(baseURL)")
        }
        let basePath = components.path.hasSuffix("/")
            ? String(components.path.dropLast())
            : components.path
        components.path = basePath + path
        components.queryItems = query
        guard let url = components.url else {
            preconditionFailure("unbuildable fleet URL for path \(path)")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw AbundanceError.transport(error.localizedDescription)
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw AbundanceError.transport("non-HTTP response")
        }
        return (data, httpResponse)
    }
}
