// A throwaway EdDSA key for the update test, in the format Sparkle's --ed-key-file reads. Never touches the keychain.
//   swift make-key.swift PRIVATE_KEY_FILE      (prints the public key)
import CryptoKit
import Foundation

let key = Curve25519.Signing.PrivateKey()
try Data(key.rawRepresentation.base64EncodedString().utf8).write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
print(key.publicKey.rawRepresentation.base64EncodedString())
