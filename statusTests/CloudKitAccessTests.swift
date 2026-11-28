import Foundation
import Testing
@testable import status

struct CloudKitAccessTests {
    /// Bytes of the `CSMAGIC_EMBEDDED_ENTITLEMENTS` blob from a `codesign --entitlements` Mach-O.
    /// Magic `0xFADE7171`, big-endian length, then the plist. Not executed: an ad-hoc signature is killed here.
    private let signedBlob = Data(base64Encoded: """
    +t5xcQAAAZ88P3htbCB2ZXJzaW9uPSIxLjAiIGVuY29kaW5nPSJVVEYtOCI/Pgo8IURPQ1RZUEUgcGxpc3QgUFVCTElDICItLy9BcHBsZS8vRFREIFBMSVNUIDEuMC8vRU4iICJodHRwOi8vd3d3LmFwcGxlLmNvbS9EVERzL1Byb3BlcnR5TGlzdC0xLjAuZHRkIj4KPHBsaXN0IHZlcnNpb249IjEuMCI+CjxkaWN0PgoJPGtleT5jb20uYXBwbGUuZGV2ZWxvcGVyLmljbG91ZC1jb250YWluZXItaWRlbnRpZmllcnM8L2tleT4KCTxhcnJheT4KCQk8c3RyaW5nPmlDbG91ZC5kZXYuY2hyMzNzLnN0YXR1czwvc3RyaW5nPgoJPC9hcnJheT4KCTxrZXk+Y29tLmFwcGxlLmRldmVsb3Blci5pY2xvdWQtc2VydmljZXM8L2tleT4KCTxhcnJheT4KCQk8c3RyaW5nPkNsb3VkS2l0PC9zdHJpbmc+Cgk8L2FycmF5Pgo8L2RpY3Q+CjwvcGxpc3Q+Cg==
    """)!

    @Test func signedEntitlementBlobAllowsTheQuotaContainer() {
        let parsed = CloudKitAccess.entitlements(from: signedBlob)
        #expect(parsed?.iCloudServices == ["CloudKit"])
        #expect(parsed?.iCloudContainers == ["iCloud.dev.chr33s.status"])
        #expect(parsed?.allowsContainer(QuotaSync.containerIdentifier) == true)
        #expect(parsed?.allowsContainer("iCloud.other") == false)
    }

    @Test func wrongMagicIsNotAnEntitlement() {
        var blob = Data(signedBlob)
        blob[0] = 0
        #expect(CloudKitAccess.entitlements(from: blob) == nil)
    }

    @Test func rawPlistWithoutTheBlobHeaderIsNotAnEntitlement() {
        let xml = Data("<?xml version=\"1.0\"?><plist><dict></dict></plist>".utf8)
        #expect(CloudKitAccess.entitlements(from: xml) == nil)
    }

    @Test func dictionaryEntitlementsAllowMatchingContainer() {
        let parsed = CloudKitAccess.entitlements(from: [
            "com.apple.developer.icloud-services": ["CloudKit"],
            "com.apple.developer.icloud-container-identifiers": [QuotaSync.containerIdentifier],
        ])
        #expect(parsed.allowsContainer(QuotaSync.containerIdentifier) == true)
        #expect(parsed.allowsContainer("iCloud.other") == false)
    }
}
