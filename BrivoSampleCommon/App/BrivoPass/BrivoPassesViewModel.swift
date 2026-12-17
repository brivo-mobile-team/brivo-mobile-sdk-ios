//
//  BrivoPassesViewModel.swift
//  BrivoSampleApp
//
//  Created by Catalin Demian on 13.03.2025.
//

import Foundation
import BrivoCore
import BrivoOnAir
import BrivoAccess

class BrivoPassesViewModel: ObservableObject {
    // MARK: - Properties

    var brivoOnAirPasses: [BrivoOnairPass] = []
    @MainActor
    private var brivoSDKAccess = BrivoSDKAccess.instance()

    @Published var brivoOnAirPassListItems: [BrivoOnAirPassListItem] = []
    @Published var isShowingBrivoRedeemSheet = false
    @Published var isSubmittingBrivoPass = false
    @Published var isShowingAlert = false
    @Published var brivoConfig: BrivoSDKConfiguration?
    @Published var isEURegion = false {
        didSet {
            handleRegionChange(isEURegion: isEURegion)
        }
    }
    @Published var alertTitle = ""
    @Published var alertMessage = ""
    
    @Published var passID = ""
    @Published var passCode = ""
    @Published var shouldShowDetailsBottomSheet: Bool = false
    
    @Published var passExtendedDetails: [ExtendedInfoItem] = []

    // SSO re-login (EPIC-001-bmp-sso reference flow)
    @Published var isShowingSSOConnectionPicker = false
    @Published var ssoConnections: [BrivoSsoConnection] = []
    private var ssoPassInFlight: BrivoOnairPass?
    /// The VM owns the re-login task's lifecycle (started from a synchronous call site, cancelled on
    /// re-entry / deinit).
    private var ssoReLoginTask: Task<Void, Never>?
    /// The redirect scheme the Auth0 session waits for. A real on-device run needs this scheme
    /// registered with Auth0 and in the sample's URL types; here it is a documented placeholder.
    static let ssoCallbackURLScheme = "brivopass"

    init() {
        cacheRegion(isEURegion: isEURegion)
        do {
            try setupBrivoConfiguration()
        } catch {
            onError(error)
        }
    }
    
    var brivoSDKVersion: String {
        "BrivoSDK \(BrivoSDK.sdkVersion)"
    }

    var shouldShowEmptyView: Bool {
        brivoOnAirPassListItems.isEmpty
    }
    
    @MainActor
    func redeemPass() async {
        do {
            isSubmittingBrivoPass = true
            _ = try await BrivoSDKOnAir.instance().redeemPass(passId: passID, passCode: passCode).get()
            passID = ""
            passCode = ""
            isSubmittingBrivoPass = false
            isShowingBrivoRedeemSheet = false
            await refreshPasses()
        } catch {
            isSubmittingBrivoPass = false
            onError(error)
        }
    }
    
    func resetPasses() {
        BrivoUserDefaults.setDictionary(value: [:], forKey: BrivoCore.Constants.KEY_PASSES)
        BrivoUserDefaults.setDictionary(value: [:], forKey: BrivoCore.Constants.KEY_PASSES_EU)
        brivoOnAirPasses = []
        updateUI()
    }
    
    func getPassUIModel(passItem: BrivoOnAirPassListItem) {
      passExtendedDetails = [
        ExtendedInfoItem(name: "Pass State", value: Self.stateDisplayName(passItem.onAirPass.state)),
        ExtendedInfoItem(name: "Can Unlock", value: passItem.onAirPass.canUnlock ? "Yes" : "No"),
        ExtendedInfoItem(name: "Pass Transfer Status", value: passItem.onAirPass.enablePassTransfer ? "Enabled" : "Disabled"),
        ExtendedInfoItem(name: "Brivo Wallet Pass Status", value:passItem.onAirPass.nfcEnabled ? "Enabled" : "Disabled"),
        ExtendedInfoItem(name: "Allegion BLE Credentials Status", value: passItem.onAirPass.hasAllegionBleCredentials ? "Enabled" : "Disabled"),
        ExtendedInfoItem(name: "HID Origo Mobile Pass", value: passItem.onAirPass.hasHidOrigoMobilePass ? "Enabled" : "Disabled"),
        ExtendedInfoItem(name: "HID Origo Wallet Pass Status", value: passItem.onAirPass.hidOrigoWalletPassEnabled ? "Enabled" : "Disabled"),
        ExtendedInfoItem(name: "Dormakaba Mobile Pass",
                         value: passItem.onAirPass.dormakabaMobilePassEnabled ? "Enabled" : "Disabled")
        ]
    }

    // MARK: - Pass state (integrator reference)

    /// Human label for a pass `state`. Sample-local: the SDK exposes the raw `BrivoPassState`; how it
    /// is presented is the integrator's choice. An unknown state surfaces its raw wire value so an
    /// integrator can log/report it.
    static func stateDisplayName(_ state: BrivoPassState) -> String {
        switch state {
        case .active:            return "Active"
        case .suspended:         return "Suspended"
        case .ssoRequired:       return "SSO re-login required"
        case .unknown(let raw):  return raw.isEmpty ? "Unknown" : "Unknown (\(raw))"
        @unknown default:        return "Unknown"
        }
    }

    /// The per-pass warning an integrator would surface for a non-usable pass, or `nil` when the
    /// pass is usable.
    static func stateWarning(for pass: BrivoOnairPass) -> String? {
        guard !pass.canUnlock else { return nil }
        switch pass.state {
        case .suspended:   return "This pass is suspended. Its doors can't be used until the suspension is cleared."
        case .ssoRequired: return "This pass requires SSO re-login before its doors can be used."
        case .unknown:     return "This pass is in an unrecognised state and can't be used."
        case .active:      return nil
        @unknown default:  return "This pass is in an unrecognised state and can't be used."
        }
    }

    /// Entry point for the `sso-required` re-login CTA. Resolves the user's SSO connections through
    /// the SDK, lets the user pick one (when more than one), then drives the SDK-owned Auth0 login.
    /// Reference flow for integrators (`EPIC-001-bmp-sso` / DEC-009 / DEC-019).
    @MainActor
    func startSSOReLogin(for pass: BrivoOnairPass) async {
        guard let tokens = pass.brivoOnairPassCredentials?.tokens else {
            showAlert(title: "SSO re-login", message: "This pass has no tokens to authenticate with.")
            return
        }
        do {
            switch try await BrivoSDKOnAir.instance().getSsoDetails(tokens: tokens) {
            case .success(let details):
                switch details {
                case .noConnections:
                    showAlert(title: "SSO re-login", message: "No SSO connections are configured for this user.")
                case .connections(let connections):
                    if connections.count == 1 {
                        await completeSSOReLogin(pass: pass, tokens: tokens, connection: connections[0])
                    } else {
                        // More than one connection: let the user choose (iOS-system-components picker).
                        ssoPassInFlight = pass
                        ssoConnections = connections
                        isShowingSSOConnectionPicker = true
                    }
                @unknown default:
                    showAlert(title: "SSO re-login", message: "Unrecognised SSO result.")
                }
            case .failure(let error):
                onError(error)
            }
        } catch {
            onError(error)
        }
    }

    /// Continues the flow after the user taps a connection in the picker. Synchronous entry point:
    /// the VM owns the async task's lifecycle so the call site (a `confirmationDialog` `Button`) needs
    /// no `Task` of its own. The async work runs on the main actor via the task below.
    func selectSSOConnection(_ connection: BrivoSsoConnection) {
        isShowingSSOConnectionPicker = false
        guard let pass = ssoPassInFlight, let tokens = pass.brivoOnairPassCredentials?.tokens else { return }
        ssoPassInFlight = nil
        ssoReLoginTask?.cancel()
        ssoReLoginTask = Task { @MainActor [weak self] in
            await self?.completeSSOReLogin(pass: pass, tokens: tokens, connection: connection)
        }
    }

    deinit {
        ssoReLoginTask?.cancel()
    }

    @MainActor
    private func completeSSOReLogin(pass: BrivoOnairPass, tokens: BrivoTokens, connection: BrivoSsoConnection) async {
        do {
            let sdk = try BrivoSDKOnAir.instance()
            // The backend resolves the URL for a specific pass, so a pass with no id cannot be re-authenticated.
            guard let passId = pass.passId else {
                showAlert(title: "SSO re-login", message: "This pass has no id.")
                return
            }
            // Resolve the Auth0 authorization URL for the chosen connection.
            let authUrlResult = await sdk.getSsoAuthUrl(tokens: tokens,
                                                        connectionId: connection.connectionId,
                                                        passId: passId)
            guard case .success(let response) = authUrlResult else {
                if case .failure(let error) = authUrlResult { onError(error) }
                return
            }
            guard let url = URL(string: response.url) else {
                showAlert(title: "SSO re-login", message: "The authorization URL was invalid.")
                return
            }
            // Run the SDK-owned Auth0 web-auth session.
            switch await sdk.authenticate(url: url, callbackURLScheme: Self.ssoCallbackURLScheme) {
            case .success:
                // On success the backend flips the pass to active; refresh to reflect it.
                showAlert(title: "SSO re-login", message: "Login succeeded. Refreshing passes…")
                await refreshPasses()
            case .failure(let error):
                onError(error)
            }
        } catch {
            onError(error)
        }
    }

    @MainActor
    func refreshPasses() async {
        var storedPasses = [BrivoOnairPass]()
        do {
            storedPasses = try await BrivoSDKOnAir.instance().retrieveSDKLocallyStoredPasses().get()
            var newPasses = [BrivoOnairPass]()
            for brivoOnAirPass in storedPasses {
                guard let tokens = brivoOnAirPass.brivoOnairPassCredentials?.tokens,
                      let refreshedPass = try await BrivoSDKOnAir.instance()
                        .refreshPass(brivoTokens: tokens)
                        .get()
                else {
                    throw BrivoPassesError.passListIncomplete
                }
                newPasses.append(refreshedPass)
            }
            brivoOnAirPasses = newPasses.sorted(by: { $0.accountName ?? "N/A" < $1.accountName ?? "N/A" })
            let refreshErrors = await brivoSDKAccess
                .refreshCredentials(passes: brivoOnAirPasses)
                .result
                .values
                .flatMap { $0 }
            if let refreshError = refreshErrors.first {
                onError(refreshError)
            }
        } catch {
            brivoOnAirPasses = storedPasses.sorted(by: { $0.accountName ?? "N/A" < $1.accountName ?? "N/A" })
            onError(error)
        }

        updateUI()
    }
    
    func handleRegionChange(isEURegion: Bool) {
        resetPasses()
        cacheRegion(isEURegion: isEURegion)
        do {
            try setupBrivoConfiguration()
        } catch {
            onError(error)
        }
    }

    // MARK: - Private
    private var previousUpdateTask: Task<Void, Never>?
    
    private func updateUI() {
        previousUpdateTask?.cancel()
        previousUpdateTask = Task { @MainActor  in
            var newBrivoOnAirPassListItems = [BrivoOnAirPassListItem]()
            for brivoOnAirPass in brivoOnAirPasses {
                guard !Task.isCancelled else { return }
                newBrivoOnAirPassListItems.append(.init(onAirPass: brivoOnAirPass))
            }
            guard !Task.isCancelled else { return }
            self.brivoOnAirPassListItems = newBrivoOnAirPassListItems
        }
    }
    
    private func cacheRegion(isEURegion: Bool) {
        UserDefaultsAccessService().setRegion((isEURegion ? Region.eu : Region.us).rawValue)
    }
    
    private func setupBrivoConfiguration() throws {
        let brivoConfiguration = try BrivoSDKConfiguration.Builder(
            clientId: Configuration.default.clientId,
            clientSecret: Configuration.default.clientSecret,
            useSDKStorage: true
        )
            .region(self.isEURegion ? .eu : .us)
            .authUrl(Configuration.default.brivoOnAirAuth)
            .apiUrl(Configuration.default.brivoOnAirAPI)
            .brivoBLEAllegionConfiguration()
            .brivoDormakabaConfiguration(
                .init(
                    mobileAppID: Configuration.default.dormakabaMobileAppID,
                    userName: Configuration.default.dormakabaUserName,
                    password: Configuration.default.dormakabaPassword,
                    serverURL: Configuration.default.dormakabaServerURL,
                    evoloSmartProjectId: Configuration.default.dormakabaEvoloSmartProjectID,
                    unlockTimeoutDuration: Configuration.default.dormakabaUnlockTimeoutDuration
                )
            )
            .brivoSDKHIDOrigoConfiguration()
            .brivoSaltoConfiguration()
            .build()
        BrivoSDK.instance.configure(brivoConfiguration: brivoConfiguration)
    }

    private func showAlert(title: String, message: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.alertTitle = title
            self.alertMessage = message
            self.isShowingAlert = true
        }
    }
    
    private func onError(_ error: Error) {
        guard let brivoError = error as? BrivoError else {
            showAlert(
                title: "Error",
                message: error.localizedDescription
            )
            return
        }
        showAlert(
            title: "Error",
            message: brivoError.localizedDescription + " " + "Status Code: \(brivoError.code)"
        )
    }
}

// MARK: - BrivoPassesError

enum BrivoPassesError: LocalizedError {
    case passListIncomplete

    var errorDescription: String? {
        """
        A pass could not be refreshed, so the pass list is incomplete. \
        Credentials were not refreshed: the SDK reads the list as authoritative, \
        and a missing pass unregisters that vendor's credential.
        """
    }
}

// MARK: - BrivoOnAirPassListItem

struct BrivoOnAirPassListItem: Identifiable, Hashable {
    var id: String { onAirPass.passId ?? UUID().uuidString }
    var title: String { "\(onAirPass.accountName ?? "") - \(onAirPass.firstName ?? "") \(onAirPass.lastName ?? "")" }
    let onAirPass: BrivoOnairPass
}
