import Foundation
import ImageIO
import CoreGraphics

/// The device's live footage screener: the pictures behind the problems it
/// flags while recording (hands out of view, device set down, lens covered,
/// a dark, blurred, or unchanging picture). Requires `control`, like the
/// live preview — these are pictures of the wearer's work.
///
/// The problems themselves also travel in the device's Bluetooth advert
/// while it records; this manager covers the pictures, which need the
/// device's Wi-Fi. Poll `moments()` while connected (the Field app does so
/// every 30 s while its live view is open) and fetch the pictures you have
/// not seen; they are gone once a new recording starts or the device
/// reboots.
public struct ScreenerManager: Sendable {
    private let connection: DeviceConnection
    private let now: @Sendable () -> Date

    init(connection: DeviceConnection, now: @escaping @Sendable () -> Date = { Date() }) {
        self.connection = connection
        self.now = now
    }

    /// The kept moments, newest first (`GET /v1/screener/moments`). Empty
    /// before the first recording of this boot, or when the screener is off.
    public func moments() async throws -> [ScreenerMoment] {
        let wire: WireScreenerMoments = try await connection.get("/v1/screener/moments")
        return wire.moments(receivedAt: now())
    }

    /// One moment's picture as JPEG bytes (`GET
    /// /v1/screener/moments/{id}`, 384x240). ~8 KB on a plain indoor scene
    /// (8.4 to 8.8 KB measured on 1.3.12 (42)); busier scenes are larger,
    /// dark ones as small as ~2 KB. The device encodes it on request; the
    /// bytes for an id never change, so cache them.
    ///
    /// Throws `.device(.notFound)` once the moment is gone (a new recording
    /// started, or the device rebooted) or for an id the device never
    /// listed.
    public func picture(of id: ScreenerMoment.ID) async throws -> Data {
        guard Self.isValidID(id) else {
            throw AbundanceError.device(DeviceError(status: 404, code: .notFound, message: "no such moment", retryable: false))
        }
        let (data, _) = try await connection.data("/v1/screener/moments/\(id)")
        return data
    }

    /// `picture(of:)` for a listed moment.
    public func picture(of moment: ScreenerMoment) async throws -> Data {
        try await picture(of: moment.id)
    }

    /// One moment's picture decoded to a `CGImage`, ready for
    /// `UIImage(cgImage:)` / `Image(decorative:scale:)`. Throws `.decoding`
    /// when the bytes are not a picture.
    public func image(of id: ScreenerMoment.ID) async throws -> CGImage {
        try Self.decodeImage(try await picture(of: id))
    }

    /// Decodes JPEG bytes from `picture(of:)` into a `CGImage`.
    public static func decodeImage(_ data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw AbundanceError.decoding("screener moment is not a decodable image")
        }
        return image
    }

    /// The device's id shape (`^[0-9a-f]{8}-[0-9]{1,20}$`); anything else is
    /// a 404 there, so it is refused here without a round trip — which also
    /// keeps the id from reshaping the request path.
    static func isValidID(_ id: String) -> Bool {
        let parts = id.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let head = parts[0], tail = parts[1]
        return head.count == 8
            && head.allSatisfy { $0.isASCII && ($0.isNumber || ("a"..."f").contains($0)) }
            && (1...20).contains(tail.count)
            && tail.allSatisfy { $0.isASCII && $0.isNumber }
    }
}
