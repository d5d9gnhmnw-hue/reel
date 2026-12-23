// xcrun swift tools/public-key.swift KEYFILE: prints the public key of an update key file (the form `generate_keys -x` writes).
import CryptoKit
import Foundation

guard CommandLine.arguments.count == 2,
      let text = try? String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8),
      let seed = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
      let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed)
else { exit(1) }
print(key.publicKey.rawRepresentation.base64EncodedString())
