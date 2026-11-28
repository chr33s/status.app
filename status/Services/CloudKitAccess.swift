import CloudKit
import Foundation
#if os(macOS)
import Security
#endif

/// Opens the private quota container only when this process is entitled to it.
/// `CKContainer(identifier:)` traps when the entitlement is missing.
enum CloudKitAccess {
    struct Entitlements: Equatable {
        var iCloudServices: [String]
        var iCloudContainers: [String]

        func allowsContainer(_ identifier: String) -> Bool {
            iCloudServices.contains("CloudKit") && iCloudContainers.contains(identifier)
        }
    }

    static func open(_ identifier: String) -> CKContainer? {
        #if os(macOS)
        guard currentEntitlements()?.allowsContainer(identifier) == true else { return nil }
        return CKContainer(identifier: identifier)
        #else
        return CKContainer(identifier: identifier)
        #endif
    }

    /// Parses CloudKit entitlement keys from a decoded entitlements plist dictionary.
    static func entitlements(from plist: [String: Any]) -> Entitlements {
        Entitlements(
            iCloudServices: plist["com.apple.developer.icloud-services"] as? [String] ?? [],
            iCloudContainers: plist["com.apple.developer.icloud-container-identifiers"] as? [String] ?? []
        )
    }

    /// Decodes a codesign embedded-entitlements blob.
    /// Layout is `CSMAGIC_EMBEDDED_ENTITLEMENTS` (`0xFADE7171`), a big-endian length, then the plist.
    static func entitlements(from blob: Data) -> Entitlements? {
        guard blob.count >= 8 else { return nil }
        let magic = blob.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let declared = blob.dropFirst(4).prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard magic == 0xFADE7171, declared >= 8, Int(declared) <= blob.count else { return nil }
        let payload = blob.subdata(in: 8..<Int(declared))
        guard let object = try? PropertyListSerialization.propertyList(from: payload, format: nil),
              let plist = object as? [String: Any] else { return nil }
        return entitlements(from: plist)
    }

    #if os(macOS)
    private static func currentEntitlements() -> Entitlements? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let plist = dict[kSecCodeInfoEntitlementsDict as String] as? [String: Any] else {
            return nil
        }
        return entitlements(from: plist)
    }
    #endif
}
