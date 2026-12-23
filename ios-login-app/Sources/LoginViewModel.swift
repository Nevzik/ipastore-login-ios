import Foundation
import SwiftUI
import UIKit
import SideSign

struct FreeappleBlobPayload: Codable {
    let adsid: String
    let gsToken: String
    let teamId: String
    let udid: String
    let deviceName: String
    let appleId: String
    let keyPem: String
    let certPem: String
    let certReused: Bool
    let profileDerB64: String
    let expiresAt: String
    let lcAppId: String
}

@MainActor
final class LoginViewModel: ObservableObject {
    @Published var appleId: String = ""
    @Published var password: String = ""
    @Published var udid: String = ""
    @Published var twoFactorCode: String = ""

    @Published var isBusy: Bool = false
    @Published var statusText: String = ""
    @Published var errorText: String = ""
    @Published var selectedServerIndex: Int = 0

    let anisetteServers: [URL] = [
        URL(string: "https://ani.sidestore.io")!,
        URL(string: "https://ani.sidestore.app")!,
        URL(string: "https://ani.sidestore.zip")!,
        URL(string: "https://mac-ani.jkcoxson.com")!,
        URL(string: "https://new.ani.sidestore.io")!,
    ]

    @Published var needsTwoFactor: Bool = false
    @Published var twoFactorPrompt: String = "Введите 6-значный код подтверждения Apple ID"

    @Published var blobText: String? = nil
    @Published var blobFileURL: URL? = nil

    private var twoFactorContinuation: CheckedContinuation<TwoFactorResponse, Never>?

    func submitTwoFactor() {
        let code = twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        needsTwoFactor = false
        twoFactorCode = ""
        twoFactorContinuation?.resume(returning: .verificationCode(code))
        twoFactorContinuation = nil
    }

    func cancelTwoFactor() {
        needsTwoFactor = false
        twoFactorCode = ""
        twoFactorContinuation?.resume(returning: .cancel)
        twoFactorContinuation = nil
    }

    func startLogin() async {
        let email = appleId.trimmingCharacters(in: .whitespacesAndNewlines)
        let pwd = password
        let customUdid = udid.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !email.isEmpty, !pwd.isEmpty else {
            errorText = "Введите Apple ID и пароль"
            return
        }

        isBusy = true
        errorText = ""
        blobText = nil
        blobFileURL = nil
        statusText = "Подключаем Anisette…"

        defer {
            isBusy = false
        }

        do {
            let portal = DeveloperPortal.shared
            var headers = portal.customHeaders
            headers.grandSlam.userAgent = "akd/1.0 CFNetwork/1404.0.5 Darwin/22.3.0"
            headers.appleAuth.userAgent = "akd/1.0 CFNetwork/1404.0.5 Darwin/22.3.0"
            portal.customHeaders = headers

            let authSession = try await authenticateWithFreshAnisette(
                portal: portal,
                email: email,
                pwd: pwd
            )

            let session = authSession.session
            statusText = "Загружаем аккаунт и команду…"
            let account = try await portal.fetchAccount(session: session)
            let teams = try await portal.fetchTeams(for: account, session: session)
            guard let team = teams.first(where: { $0.type == .free }) ?? teams.first else {
                throw NSError(domain: "IpaStoreLogin", code: 1, userInfo: [NSLocalizedDescriptionKey: "Не найдена команда Apple Developer"])
            }

            statusText = "Регистрируем устройство…"
            let deviceName = UIDevice.current.name
            let devices = try await portal.fetchDevices(for: team, types: .iPhone, session: session)
            let resolvedUdid: String
            if !customUdid.isEmpty {
                if !devices.contains(where: { $0.identifier.caseInsensitiveCompare(customUdid) == .orderedSame }) {
                    _ = try await portal.registerDevice(name: deviceName, identifier: customUdid, type: .iPhone, team: team, session: session)
                }
                resolvedUdid = customUdid
            } else if let existing = devices.first {
                resolvedUdid = existing.identifier
            } else {
                throw NSError(
                    domain: "IpaStoreLogin",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Укажите UDID вашего iPhone (его можно скопировать в профиле @appsavedbot)"]
                )
            }

            statusText = "Выпускаем сертификат разработчика…"
            let existingCerts = try await portal.fetchCertificates(for: team, session: session)
            let keyStore: KeyStore
            do {
                keyStore = try await portal.addCertificate(machineName: "IpaStore", type: .iosDevelopment, to: team, session: session)
            } catch {
                // Free Apple ID allows max 2 dev certs — revoke oldest and retry once
                if let oldest = existingCerts.first {
                    _ = try? await portal.revokeCertificate(oldest, for: team, session: session)
                }
                keyStore = try await portal.addCertificate(machineName: "IpaStore", type: .iosDevelopment, to: team, session: session)
            }

            guard let certData = keyStore.certificate.data else {
                throw NSError(domain: "IpaStoreLogin", code: 3, userInfo: [NSLocalizedDescriptionKey: "Сертификат не содержит данных"])
            }
            let certPem = toPem(certData, label: "CERTIFICATE")
            let keyPem = toPem(keyStore.privateKey, label: "PRIVATE KEY")

            statusText = "Создаём App ID и профиль LiveContainer…"
            let lcBundleId = "com.kdt.livecontainer.\(team.identifier)"
            let appIDs = try await portal.fetchAppIDs(for: team, session: session)
            let lcAppId: AppID
            if let existing = appIDs.first(where: { $0.bundleIdentifier == lcBundleId }) {
                lcAppId = existing
            } else {
                lcAppId = try await portal.addAppID(withName: "LiveContainer", bundleIdentifier: lcBundleId, team: team, session: session)
            }

            let profile = try await portal.downloadProvisioningProfile(
                for: lcAppId,
                isTeamProfile: true,
                type: .iOS,
                team: team,
                session: session
            )

            let iso = ISO8601DateFormatter()
            let payload = FreeappleBlobPayload(
                adsid: session.dsid,
                gsToken: session.authToken,
                teamId: team.identifier,
                udid: resolvedUdid,
                deviceName: deviceName,
                appleId: email,
                keyPem: keyPem,
                certPem: certPem,
                certReused: false,
                profileDerB64: profile.data.base64EncodedString(),
                expiresAt: iso.string(from: profile.expirationDate),
                lcAppId: lcBundleId
            )

            let jsonData = try JSONEncoder().encode(payload)
            let blob = "IPA-FREE-CERT:v1:\(jsonData.base64EncodedString())"
            let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("freeapple-blob.txt")
            try blob.write(to: fileURL, atomically: true, encoding: .utf8)

            self.blobText = blob
            self.blobFileURL = fileURL
            self.statusText = "Сертификат готов! Отправьте файл в @appsavedbot"
        } catch {
            self.statusText = ""
            self.errorText = error.localizedDescription
        }
    }

    private func toPem(_ data: Data, label: String) -> String {
        if let s = String(data: data, encoding: .utf8), s.contains("-----BEGIN ") {
            return s
        }
        let b64 = data.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(b64)\n-----END \(label)-----\n"
    }

    private func sanitizeClientInfo(_ raw: String) -> String {
        // Rewrite <macOS; -> <Mac OS X; and stale 10.12.6 -> 15.2;24C101, keeping (com.apple.akd/1.0)
        var s = raw
            .replacingOccurrences(of: "<macOS;", with: "<Mac OS X;")
            .replacingOccurrences(of: "10.12.6;16G29", with: "15.2;24C101")
        if s.contains("com.apple.dt.Xcode") || s.isEmpty {
            s = "<MacBookPro13,3> <Mac OS X;15.2;24C101> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
        }
        return s
    }

    private func stableDeviceId() -> UUID {
        let key = "ipastore.anisette.deviceId"
        if let s = UserDefaults.standard.string(forKey: key), let u = UUID(uuidString: s) {
            return u
        }
        let u = UUID()
        UserDefaults.standard.set(u.uuidString, forKey: key)
        return u
    }

    private func authenticateWithFreshAnisette(
        portal: DeveloperPortal,
        email: String,
        pwd: String
    ) async throws -> AuthSession {
        var lastErr: Error?
        var traces: [String] = []
        let deviceId = stableDeviceId()

        // Start from user-selected server, then failover through the rest
        let ordered = Array(anisetteServers[selectedServerIndex...]) + Array(anisetteServers[..<selectedServerIndex])

        for url in ordered {
            let host = url.host ?? url.absoluteString
            let blobKey = "ipastore.anisette.blob.\(host)"

            for attempt in 1...2 {
                do {
                    statusText = attempt == 1 ? "Anisette: \(host)…" : "Обновляем OTP (\(host))…"
                    let mgr = AnisetteDataManager(mode: .remote(server: url))
                    let existingBlob = UserDefaults.standard.data(forKey: blobKey)
                    let res = try await mgr.fetchAnisetteData(
                        identifier: deviceId,
                        existingAdiBlob: existingBlob
                    )
                    if let newBlob = res.newAdiBlob {
                        UserDefaults.standard.set(newBlob, forKey: blobKey)
                    }
                    var anisette = res.data
                    anisette.clientInfo = sanitizeClientInfo(anisette.clientInfo)
                    anisette.userAgent = "akd/1.0 CFNetwork/1404.0.5 Darwin/22.3.0"

                    statusText = "Входим в Apple ID (\(host))…"
                    return try await portal.authenticate(
                        appleID: email,
                        password: pwd,
                        anisetteData: anisette,
                        xcodeVersion: "16.2",
                        verificationHandler: { [weak self] request in
                            guard let self else { return .cancel }
                            return await self.handleTwoFactor(request: request)
                        }
                    )
                } catch {
                    lastErr = error
                    let msg = error.localizedDescription
                    traces.append("\(host)#\(attempt): \(msg)")
                    if msg.contains("-22406") || msg.contains("-20970") || msg.contains("cancel") || msg.contains("incorrect") {
                        throw error
                    }
                    if attempt == 1 && msg.contains("-22410") {
                        continue
                    }
                    break
                }
            }
        }
        let summary = traces.suffix(3).joined(separator: "\n")
        throw NSError(
            domain: "IpaStoreLogin",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: summary.isEmpty ? (lastErr?.localizedDescription ?? "Ошибка входа") : summary]
        )
    }

    private func handleTwoFactor(request: TwoFactorRequest) async -> TwoFactorResponse {
        switch request {
        case .selectDeliveryMethod(_, let phones):
            if let first = phones.first {
                return .requestTrustedDevice
            }
            return .requestTrustedDevice
        case .trustedDevice(let err):
            twoFactorPrompt = err ?? "Введите 6-значный код с вашего iPhone (Настройки → Apple Account → Вход и безопасность)"
        case .sms(_, _, let err):
            twoFactorPrompt = err ?? "Введите 6-значный код из SMS"
        case .voice(_, _, let err):
            twoFactorPrompt = err ?? "Введите 6-значный код из звонка"
        }

        needsTwoFactor = true
        return await withCheckedContinuation { cont in
            self.twoFactorContinuation = cont
        }
    }
}
