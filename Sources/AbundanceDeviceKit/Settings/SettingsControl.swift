import Foundation

/// Device-wide capture settings. Reading requires `metrics`; changing them
/// requires `config` and is refused while a recording is active.
///
/// Ships with device firmware 1.1.0. On earlier firmware these endpoints
/// throw `AbundanceError.unexpectedStatus(404)`; feature-gate on
/// `device.firmwareVersion`.
///
/// Every value is per device and survives firmware updates once set. The
/// auto-exposure knobs are different in one respect: a knob you never set
/// tracks the firmware default across updates, naming it in a patch pins it,
/// and `aeReset` unpins it again. `DeviceSettings.aePinned` lists what is
/// pinned right now.
public struct SettingsControl: Sendable {
    private let connection: DeviceConnection

    init(connection: DeviceConnection) {
        self.connection = connection
    }

    /// The effective capture settings (`GET /v1/settings`), with the ranges
    /// the running firmware accepts.
    public func current() async throws -> DeviceSettings {
        try await connection.get("/v1/settings")
    }

    /// Applies a patch (`PUT /v1/settings`): only the fields you set change,
    /// and the response is the full effective settings. Refused with
    /// `.device(.recordingActive)` while a capture is running or starting;
    /// an out-of-range value is `.device(.validation)`. Bitrate takes effect
    /// at the next recording; anti-flicker and PWM mitigation at the next
    /// pipeline start.
    @discardableResult
    public func update(_ patch: DeviceSettingsPatch) async throws -> DeviceSettings {
        try await connection.send("PUT", "/v1/settings", body: patch)
    }

    /// Unpins auto-exposure knobs so they track the firmware default again.
    @discardableResult
    public func resetAutoExposure(_ knobs: [AutoExposureKnob]) async throws -> DeviceSettings {
        try await update(DeviceSettingsPatch(aeReset: knobs))
    }
}

// MARK: - Models

/// The mains frequency the camera's anti-flicker grid is aligned to.
public enum AntiFlicker: Sendable, Equatable {
    case hz50
    case hz60

    public var hertz: Int {
        switch self {
        case .hz50: 50
        case .hz60: 60
        }
    }

    init?(hertz: Int) {
        switch hertz {
        case 50: self = .hz50
        case 60: self = .hz60
        default: return nil
        }
    }
}

extension AntiFlicker: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(Int.self)
        guard let flicker = AntiFlicker(hertz: value) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "unsupported anti-flicker frequency \(value)"
            )
        }
        self = flicker
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hertz)
    }
}

/// The auto-exposure control-loop knobs, named as on the wire. The raw values
/// are the `ae_*` keys of `/v1/settings`.
public enum AutoExposureKnob: String, Sendable, Codable, CaseIterable, Equatable {
    case targetLuma = "ae_target_luma"
    case deadband = "ae_deadband"
    case damping = "ae_damping"
    case fullJumpRatio = "ae_full_jump_ratio"
    case fullJumpRestSeconds = "ae_full_jump_rest_s"
    case applyLatencySeconds = "ae_apply_latency_s"
    case minActuationGapSeconds = "ae_min_actuation_gap_s"
    case holdReapplySeconds = "ae_hold_reapply_s"
    case highlightTrim = "ae_highlight_trim"
}

/// The effective auto-exposure tuning (firmware 1.1.0+). Defaults at 1.1.19:
/// target luma 110, deadband 4, damping 0.7, full-jump ratio 2, full-jump
/// rest 2 s, apply latency 0.35 s, min actuation gap 0.35 s, hold reapply
/// 2 s (0 disables), highlight trim 0.10.
public struct AutoExposureTuning: Sendable, Equatable {
    public var targetLuma: Double
    public var deadband: Double
    public var damping: Double
    public var fullJumpRatio: Double
    public var fullJumpRestSeconds: Double
    public var applyLatencySeconds: Double
    public var minActuationGapSeconds: Double
    public var holdReapplySeconds: Double
    public var highlightTrim: Double

    public init(
        targetLuma: Double,
        deadband: Double,
        damping: Double,
        fullJumpRatio: Double,
        fullJumpRestSeconds: Double,
        applyLatencySeconds: Double,
        minActuationGapSeconds: Double,
        holdReapplySeconds: Double,
        highlightTrim: Double
    ) {
        self.targetLuma = targetLuma
        self.deadband = deadband
        self.damping = damping
        self.fullJumpRatio = fullJumpRatio
        self.fullJumpRestSeconds = fullJumpRestSeconds
        self.applyLatencySeconds = applyLatencySeconds
        self.minActuationGapSeconds = minActuationGapSeconds
        self.holdReapplySeconds = holdReapplySeconds
        self.highlightTrim = highlightTrim
    }

    /// The value of one knob.
    public subscript(knob: AutoExposureKnob) -> Double {
        switch knob {
        case .targetLuma: targetLuma
        case .deadband: deadband
        case .damping: damping
        case .fullJumpRatio: fullJumpRatio
        case .fullJumpRestSeconds: fullJumpRestSeconds
        case .applyLatencySeconds: applyLatencySeconds
        case .minActuationGapSeconds: minActuationGapSeconds
        case .holdReapplySeconds: holdReapplySeconds
        case .highlightTrim: highlightTrim
        }
    }
}

/// An inclusive numeric range the firmware accepts for one setting.
public struct AcceptedRange: Decodable, Sendable, Equatable {
    public let min: Double
    public let max: Double

    public init(min: Double, max: Double) {
        self.min = min
        self.max = max
    }
}

/// What the running firmware accepts (`accepted` in the settings response).
/// Ranges are the device's, not this SDK's: firmware 1.1.19 takes 2 to 10
/// Mbps per eye, 1.0.x took 4 to 20 for its single panorama.
public struct AcceptedSettings: Sendable, Equatable {
    public let antiFlickerHz: [Int]
    public let videoBitrateMbps: AcceptedRange
    /// PWM mitigation can be on only while anti-flicker is at
    /// `requiresAntiFlickerHz` (50 on 1.1.x).
    public let pwmMitigationRequiresAntiFlickerHz: Int?
    public let autoExposure: [AutoExposureKnob: AcceptedRange]

    public init(
        antiFlickerHz: [Int],
        videoBitrateMbps: AcceptedRange,
        pwmMitigationRequiresAntiFlickerHz: Int?,
        autoExposure: [AutoExposureKnob: AcceptedRange]
    ) {
        self.antiFlickerHz = antiFlickerHz
        self.videoBitrateMbps = videoBitrateMbps
        self.pwmMitigationRequiresAntiFlickerHz = pwmMitigationRequiresAntiFlickerHz
        self.autoExposure = autoExposure
    }
}

/// The effective capture settings (`GET`/`PUT /v1/settings` response).
public struct DeviceSettings: Sendable, Equatable {
    /// Local mains frequency the camera compensates for. Default 50 on
    /// 1.1.x (60 on 1.0.x); set 60 in the Americas and other 60 Hz regions.
    public let antiFlickerHz: AntiFlicker
    /// Recorder video bitrate in Mbps. Per eye, H.265, 2 to 10, default 5 on
    /// 1.1.x. The single-panorama 1.0.x range was 4 to 20.
    public let videoBitrateMbps: Int
    /// Shifts the exposure grid to defeat LED PWM aliasing; needs 50 Hz.
    /// False when the firmware predates the setting.
    public let pwmMitigation: Bool
    /// The auto-exposure knobs that are explicitly pinned on this device;
    /// every other knob tracks the firmware default across updates.
    public let aePinned: [AutoExposureKnob]
    /// The effective auto-exposure tuning; nil when the firmware does not
    /// expose it.
    public let autoExposure: AutoExposureTuning?
    /// What the running firmware accepts; nil when it does not report it.
    public let accepted: AcceptedSettings?

    public init(
        antiFlickerHz: AntiFlicker,
        videoBitrateMbps: Int,
        pwmMitigation: Bool = false,
        aePinned: [AutoExposureKnob] = [],
        autoExposure: AutoExposureTuning? = nil,
        accepted: AcceptedSettings? = nil
    ) {
        self.antiFlickerHz = antiFlickerHz
        self.videoBitrateMbps = videoBitrateMbps
        self.pwmMitigation = pwmMitigation
        self.aePinned = aePinned
        self.autoExposure = autoExposure
        self.accepted = accepted
    }
}

extension DeviceSettings: Decodable {
    // The settings document mixes flat ae_* keys with a nested `accepted`
    // block whose members have three different shapes, so this decoder is
    // explicit rather than synthesized. Every key is looked up under both
    // its wire spelling and the camelCase spelling `JSONDecoder.abundance`'s
    // snake-case strategy produces, so the document decodes either way.
    private struct Key: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ string: String) { stringValue = string }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    /// The camelCase form Foundation's `.convertFromSnakeCase` yields for a
    /// wire key: `ae_full_jump_rest_s` becomes `aeFullJumpRestS`.
    private static func camel(_ snake: String) -> String {
        let parts = snake.split(separator: "_", omittingEmptySubsequences: true)
        guard let first = parts.first else { return snake }
        return parts.dropFirst().reduce(String(first)) { $0 + $1.prefix(1).uppercased() + $1.dropFirst() }
    }

    private static func keys(_ snake: String) -> [Key] {
        let camel = camel(snake)
        return camel == snake ? [Key(snake)] : [Key(camel), Key(snake)]
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        func optional<T: Decodable>(_ type: T.Type, _ snake: String, in box: KeyedDecodingContainer<Key>) throws -> T? {
            for key in Self.keys(snake) where box.contains(key) {
                return try box.decode(T.self, forKey: key)
            }
            return nil
        }
        func required<T: Decodable>(_ type: T.Type, _ snake: String) throws -> T {
            guard let value = try optional(type, snake, in: container) else {
                throw DecodingError.keyNotFound(Key(snake), DecodingError.Context(
                    codingPath: container.codingPath,
                    debugDescription: "settings document has no \(snake)"
                ))
            }
            return value
        }

        antiFlickerHz = try required(AntiFlicker.self, "anti_flicker_hz")
        videoBitrateMbps = try required(Int.self, "video_bitrate_mbps")
        pwmMitigation = try optional(Bool.self, "pwm_mitigation", in: container) ?? false
        // A name this build does not know must not fail the whole document.
        let pinnedNames = try optional([String].self, "ae_pinned", in: container) ?? []
        aePinned = pinnedNames.compactMap(AutoExposureKnob.init(rawValue:))

        func knob(_ knob: AutoExposureKnob) throws -> Double? {
            try optional(Double.self, knob.rawValue, in: container)
        }
        if let targetLuma = try knob(.targetLuma),
           let deadband = try knob(.deadband),
           let damping = try knob(.damping),
           let fullJumpRatio = try knob(.fullJumpRatio),
           let fullJumpRest = try knob(.fullJumpRestSeconds),
           let applyLatency = try knob(.applyLatencySeconds),
           let minGap = try knob(.minActuationGapSeconds),
           let holdReapply = try knob(.holdReapplySeconds),
           let highlightTrim = try knob(.highlightTrim) {
            autoExposure = AutoExposureTuning(
                targetLuma: targetLuma,
                deadband: deadband,
                damping: damping,
                fullJumpRatio: fullJumpRatio,
                fullJumpRestSeconds: fullJumpRest,
                applyLatencySeconds: applyLatency,
                minActuationGapSeconds: minGap,
                holdReapplySeconds: holdReapply,
                highlightTrim: highlightTrim
            )
        } else {
            autoExposure = nil
        }

        if container.contains(Key("accepted")) {
            let accepted = try container.nestedContainer(keyedBy: Key.self, forKey: Key("accepted"))
            let flicker = try optional([Int].self, "anti_flicker_hz", in: accepted) ?? [50, 60]
            let bitrate = try optional(AcceptedRange.self, "video_bitrate_mbps", in: accepted)
                ?? AcceptedRange(min: 2, max: 10)
            var pwmRequires: Int?
            if let pwmKey = Self.keys("pwm_mitigation").first(where: { accepted.contains($0) }) {
                let pwm = try accepted.nestedContainer(keyedBy: Key.self, forKey: pwmKey)
                pwmRequires = try optional(Int.self, "requires_anti_flicker_hz", in: pwm)
            }
            var ranges: [AutoExposureKnob: AcceptedRange] = [:]
            for knob in AutoExposureKnob.allCases {
                if let range = try optional(AcceptedRange.self, knob.rawValue, in: accepted) {
                    ranges[knob] = range
                }
            }
            self.accepted = AcceptedSettings(
                antiFlickerHz: flicker,
                videoBitrateMbps: bitrate,
                pwmMitigationRequiresAntiFlickerHz: pwmRequires,
                autoExposure: ranges
            )
        } else {
            accepted = nil
        }
    }
}

/// A partial update for `PUT /v1/settings`: nil fields are left as they are.
/// Setting an auto-exposure knob pins it; listing it in `aeReset` unpins it.
/// Naming the same knob in both is refused by the device (422).
public struct DeviceSettingsPatch: Encodable, Sendable, Equatable {
    public var antiFlickerHz: AntiFlicker?
    public var videoBitrateMbps: Int?
    public var pwmMitigation: Bool?
    public var aeTargetLuma: Double?
    public var aeDeadband: Double?
    public var aeDamping: Double?
    public var aeFullJumpRatio: Double?
    public var aeFullJumpRestS: Double?
    public var aeApplyLatencyS: Double?
    public var aeMinActuationGapS: Double?
    public var aeHoldReapplyS: Double?
    public var aeHighlightTrim: Double?
    /// Knobs to unpin; encoded as `ae_reset`. Empty means none.
    public var aeReset: [AutoExposureKnob]

    public init(
        antiFlickerHz: AntiFlicker? = nil,
        videoBitrateMbps: Int? = nil,
        pwmMitigation: Bool? = nil,
        aeTargetLuma: Double? = nil,
        aeDeadband: Double? = nil,
        aeDamping: Double? = nil,
        aeFullJumpRatio: Double? = nil,
        aeFullJumpRestS: Double? = nil,
        aeApplyLatencyS: Double? = nil,
        aeMinActuationGapS: Double? = nil,
        aeHoldReapplyS: Double? = nil,
        aeHighlightTrim: Double? = nil,
        aeReset: [AutoExposureKnob] = []
    ) {
        self.antiFlickerHz = antiFlickerHz
        self.videoBitrateMbps = videoBitrateMbps
        self.pwmMitigation = pwmMitigation
        self.aeTargetLuma = aeTargetLuma
        self.aeDeadband = aeDeadband
        self.aeDamping = aeDamping
        self.aeFullJumpRatio = aeFullJumpRatio
        self.aeFullJumpRestS = aeFullJumpRestS
        self.aeApplyLatencyS = aeApplyLatencyS
        self.aeMinActuationGapS = aeMinActuationGapS
        self.aeHoldReapplyS = aeHoldReapplyS
        self.aeHighlightTrim = aeHighlightTrim
        self.aeReset = aeReset
    }

    /// Sets one knob by name.
    public mutating func set(_ knob: AutoExposureKnob, to value: Double) {
        switch knob {
        case .targetLuma: aeTargetLuma = value
        case .deadband: aeDeadband = value
        case .damping: aeDamping = value
        case .fullJumpRatio: aeFullJumpRatio = value
        case .fullJumpRestSeconds: aeFullJumpRestS = value
        case .applyLatencySeconds: aeApplyLatencyS = value
        case .minActuationGapSeconds: aeMinActuationGapS = value
        case .holdReapplySeconds: aeHoldReapplyS = value
        case .highlightTrim: aeHighlightTrim = value
        }
    }

    private enum CodingKeys: String, CodingKey {
        // Post-camel names; JSONEncoder.abundance converts them to the wire's
        // snake_case (aeFullJumpRestS becomes ae_full_jump_rest_s).
        case antiFlickerHz
        case videoBitrateMbps
        case pwmMitigation
        case aeTargetLuma
        case aeDeadband
        case aeDamping
        case aeFullJumpRatio
        case aeFullJumpRestS
        case aeApplyLatencyS
        case aeMinActuationGapS
        case aeHoldReapplyS
        case aeHighlightTrim
        case aeReset
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(antiFlickerHz, forKey: .antiFlickerHz)
        try container.encodeIfPresent(videoBitrateMbps, forKey: .videoBitrateMbps)
        try container.encodeIfPresent(pwmMitigation, forKey: .pwmMitigation)
        try container.encodeIfPresent(aeTargetLuma, forKey: .aeTargetLuma)
        try container.encodeIfPresent(aeDeadband, forKey: .aeDeadband)
        try container.encodeIfPresent(aeDamping, forKey: .aeDamping)
        try container.encodeIfPresent(aeFullJumpRatio, forKey: .aeFullJumpRatio)
        try container.encodeIfPresent(aeFullJumpRestS, forKey: .aeFullJumpRestS)
        try container.encodeIfPresent(aeApplyLatencyS, forKey: .aeApplyLatencyS)
        try container.encodeIfPresent(aeMinActuationGapS, forKey: .aeMinActuationGapS)
        try container.encodeIfPresent(aeHoldReapplyS, forKey: .aeHoldReapplyS)
        try container.encodeIfPresent(aeHighlightTrim, forKey: .aeHighlightTrim)
        // Omitted when empty: an older firmware that does not know the key
        // would otherwise reject the whole patch.
        if !aeReset.isEmpty {
            try container.encode(aeReset, forKey: .aeReset)
        }
    }
}
