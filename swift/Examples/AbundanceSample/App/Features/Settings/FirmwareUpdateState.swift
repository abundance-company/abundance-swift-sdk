enum FirmwareUpdateAction: Equatable {
    /// Pick the bundle and its signature in Files.
    case chooseFiles
    /// Stream the bundle to the camera, then reboot it.
    case send
    /// The camera rebooted into the updater: reconnect and read the verdict.
    case checkResult
    case none
}

/// The one action the update screen offers next. Choosing files and sending
/// never need anything else first; the result check only follows a send.
func selectFirmwareUpdateAction(
    hasBundle: Bool,
    hasSignature: Bool,
    awaitsResult: Bool,
    isBusy: Bool
) -> FirmwareUpdateAction {
    if isBusy { return .none }
    if awaitsResult { return .checkResult }
    if !hasBundle || !hasSignature { return .chooseFiles }
    return .send
}
