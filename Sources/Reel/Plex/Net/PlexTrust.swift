import CryptoKit
import Foundation
import Security

/// Judges a server's certificate as macOS does, and tells FFmpeg what macOS found. It never accepts what macOS refuses.
enum PlexTrust {
    /// `incomplete`: macOS accepts it, but had to fetch a link the server did not send. Then the system player is not used (PLAN.md 2.5).
    enum Verdict: Sendable, Equatable { case good, incomplete, refused(String) }

    /// macOS's own judgment, for this name. First with what the server sent, then allowed to fetch what is missing.
    static func evaluate(_ trust: SecTrust, host: String) -> Verdict {
        SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString))
        var error: CFError?
        return verdict { fetching in
            SecTrustSetNetworkFetchAllowed(trust, fetching)
            return SecTrustEvaluateWithError(trust, &error)
        } why: {
            error.map { CFErrorGetCode($0) }.map { "macOS does not trust it (\($0))" } ?? "macOS does not trust it"
        }
    }

    /// The order of the two questions, apart from macOS so that it can be tried.
    static func verdict(_ passes: (_ fetching: Bool) -> Bool, why: () -> String) -> Verdict {
        if passes(false) { return .good }
        if passes(true) { return .incomplete }
        return .refused(why())
    }

    /// For the words about a refusal, never to accept anything: would it be good if the highest certificate macOS could find were a root?
    static func onlyALinkIsMissing(_ trust: SecTrust, host: String) -> Bool {
        guard let certificates = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let top = certificates.last,
              let subject = SecCertificateCopyNormalizedSubjectSequence(top), let issuer = SecCertificateCopyNormalizedIssuerSequence(top),
              (subject as Data) != (issuer as Data) else { return false }
        var copy: SecTrust?
        guard SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateSSL(true, host as CFString), &copy) == errSecSuccess, let copy else { return false }
        SecTrustSetNetworkFetchAllowed(copy, false)
        SecTrustSetAnchorCertificates(copy, [top] as CFArray)
        return SecTrustEvaluateWithError(copy, nil)
    }

    /// The chain macOS built, the server's certificate first and the root last, each as DER.
    static func chain(of trust: SecTrust) -> [Data] {
        (SecTrustCopyCertificateChain(trust) as? [SecCertificate] ?? []).map { SecCertificateCopyData($0) as Data }
    }

    // MARK: The file for FFmpeg

    static let filesKept = 20

    /// Public data, but it names a server: in the caches, for this user only, not in backups. Tests and debug runs have a folder of their own.
    static let folder: URL = {
        if StateIsolation.isActive {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ReelPlexChains-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            ScratchFiles.removeAtExit(url)
            return url
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "local.reel.app", isDirectory: true).appendingPathComponent("Plex/Certificates", isDirectory: true)
    }()

    /// The chain macOS built, with its root, as a PEM file; its path goes into `OpenableMedia.certificateFile`.
    static func remember(_ trust: SecTrust, host: String) throws -> String { try remember(chain: chain(of: trust), host: host) }

    /// Written anew each time: certificates live some 90 days and the links above them change.
    static func remember(chain: [Data], host: String) throws -> String {
        guard !chain.isEmpty else { throw PlexError.certificateRefused }
        let text = chain.map { "-----BEGIN CERTIFICATE-----\n" + $0.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed]) + "\n-----END CERTIFICATE-----\n" }.joined()
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var hidden = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? hidden.setResourceValues(values)
        let name = SHA256.hash(data: Data(host.lowercased().utf8)).prefix(8).map { String(format: "%02x", $0) }.joined() + ".pem"
        let file = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: file, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        prune(keeping: file)
        return file.path
    }

    private static func prune(keeping: URL) {
        let manager = FileManager.default
        let files = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        guard files.count > filesKept else { return }
        func age(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        for old in files.filter({ $0.lastPathComponent != keeping.lastPathComponent }).sorted(by: { age($0) > age($1) }).dropFirst(filesKept - 1) {
            try? manager.removeItem(at: old)
        }
    }

    /// Signing out.
    static func forget() { try? FileManager.default.removeItem(at: folder) }
}
