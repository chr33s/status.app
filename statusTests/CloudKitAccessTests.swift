import Foundation
import Testing
@testable import status

struct CloudKitAccessTests {
    @Test func dictionaryEntitlementsAllowMatchingContainer() {
        let parsed = CloudKitAccess.entitlements(from: [
            "com.apple.developer.icloud-services": ["CloudKit"],
            "com.apple.developer.icloud-container-identifiers": [QuotaSync.containerIdentifier],
        ])
        #expect(parsed.allowsContainer(QuotaSync.containerIdentifier) == true)
        #expect(parsed.allowsContainer("iCloud.other") == false)
    }

    @Test func missingServicesOrContainerIsRejected() {
        let noService = CloudKitAccess.entitlements(from: [
            "com.apple.developer.icloud-container-identifiers": [QuotaSync.containerIdentifier],
        ])
        #expect(noService.allowsContainer(QuotaSync.containerIdentifier) == false)

        let empty = CloudKitAccess.entitlements(from: [:])
        #expect(empty.allowsContainer(QuotaSync.containerIdentifier) == false)
    }
}
