import Foundation
import Observation
import StoreKit
#if canImport(WidgetKit)
import WidgetKit
#endif

public enum PurchaseOutcome: Sendable, Equatable {
    case purchased
    case pending
    case cancelled
}

@MainActor
@Observable
final class PurchaseManager {
    static let shared = PurchaseManager()

    private(set) var productsByID: [ProProductID: Product] = [:]
    private(set) var entitlement: ProEntitlementStatus
    private(set) var isLoadingProducts = false
    private(set) var isPurchasing = false
    private(set) var isRestoring = false
    private(set) var lastProductLoadError: String?
    var errorMessage: String?

    private let store: CredentialStore
    private var didStart = false

    #if DEBUG
    private var debugEntitlementOverride: ProEntitlementStatus?
    #endif

    var isPro: Bool {
        entitlement.isPro
    }

    var hasStoreKitProducts: Bool {
        !productsByID.isEmpty
    }

    init(store: CredentialStore = .shared) {
        self.store = store
        self.entitlement = store.loadProEntitlement()
        #if DEBUG
        if self.entitlement.isDebugOverride {
            self.debugEntitlementOverride = self.entitlement
        }
        #endif
    }

    func start() {
        guard !didStart else { return }
        didStart = true

        Task { [weak self] in
            guard let self else { return }
            await self.loadProducts()
            await self.refreshEntitlements()
        }

        Task { [weak self] in
            for await result in Transaction.updates {
                guard let self else { break }
                if case .verified(let transaction) = result {
                    await transaction.finish()
                    await self.refreshEntitlements()
                }
            }
        }
    }

    func product(for id: ProProductID) -> Product? {
        productsByID[id]
    }

    func displayPrice(for id: ProProductID) -> String {
        productsByID[id]?.displayPrice ?? id.fallbackPrice
    }

    func loadProducts() async {
        isLoadingProducts = true
        lastProductLoadError = nil
        defer { isLoadingProducts = false }
        do {
            let ids = ProProductID.allCases.map(\.rawValue)
            let fetched = try await Product.products(for: ids)
            var map: [ProProductID: Product] = [:]
            for product in fetched {
                if let key = ProProductID(rawValue: product.id) {
                    map[key] = product
                }
            }
            productsByID = map
        } catch {
            // Keep graceful fallback prices if offline or StoreKit config is not yet active.
            lastProductLoadError = error.localizedDescription
        }
    }

    func purchase(_ productID: ProProductID) async -> PurchaseOutcome {
        guard !isPurchasing, !isRestoring else { return .cancelled }

        isPurchasing = true
        errorMessage = nil
        defer { isPurchasing = false }

        if productsByID[productID] == nil {
            await loadProducts()
        }

        guard let product = productsByID[productID] else {
            #if DEBUG
            if lastProductLoadError == nil {
                // Local debug fallback when launched outside Xcode (e.g. standalone Debug .app)
                // where StoreKit Testing isn't attached and App Store Connect products aren't live yet.
                try? await Task.sleep(for: .milliseconds(450))
                let now = Date()
                let expiration: Date?
                switch productID {
                case .lifetime:
                    expiration = nil
                case .annual:
                    expiration = Calendar.current.date(byAdding: .year, value: 1, to: now)
                }
                let status = ProEntitlementStatus(
                    isPro: true,
                    productID: productID.rawValue,
                    planName: "\(productID.displayName) (Local Debug)",
                    expirationDate: expiration,
                    updatedAt: now,
                    isDebugOverride: true
                )
                debugEntitlementOverride = status
                applyEntitlement(status)
                return .purchased
            }
            #endif
            errorMessage = lastProductLoadError
                ?? "In-App Purchases are not available right now. Check your internet connection or App Store account and try again."
            return .cancelled
        }

        do {
            let result = try await product.purchase()
            switch result {
            case .success(let verification):
                let transaction = try Self.checkVerified(verification)
                await transaction.finish()
                #if DEBUG
                debugEntitlementOverride = nil
                #endif
                await refreshEntitlements()
                return .purchased
            case .pending:
                errorMessage = "Purchase is pending approval. Girafana Pro will unlock automatically once approved."
                return .pending
            case .userCancelled:
                return .cancelled
            @unknown default:
                return .cancelled
            }
        } catch {
            errorMessage = error.localizedDescription
            return .cancelled
        }
    }

    func restorePurchases() async -> Bool {
        guard !isPurchasing, !isRestoring else { return false }

        errorMessage = nil
        isRestoring = true
        defer { isRestoring = false }

        do {
            try await AppStore.sync()
            #if DEBUG
            if !productsByID.isEmpty {
                debugEntitlementOverride = nil
            }
            #endif
            await refreshEntitlements()
            if !isPro {
                errorMessage = "No active Girafana Pro purchases were found for this Apple Account."
            }
            return isPro
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func refreshEntitlements() async {
        #if DEBUG
        if let debugEntitlementOverride {
            applyEntitlement(debugEntitlementOverride)
            return
        }
        #endif

        var verifiedEntries: [VerifiedEntitlementRecord] = []
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result {
                verifiedEntries.append(
                    VerifiedEntitlementRecord(
                        productID: transaction.productID,
                        revocationDate: transaction.revocationDate,
                        expirationDate: transaction.expirationDate
                    )
                )
            }
        }

        let resolved = Self.resolveEntitlement(from: verifiedEntries)
        applyEntitlement(resolved)
    }

    #if DEBUG
    func setDebugProOverride(_ enabled: Bool?) {
        if let enabled {
            let status = ProEntitlementStatus(
                isPro: enabled,
                productID: enabled ? ProProductID.lifetime.rawValue : nil,
                planName: enabled ? "Lifetime (Debug)" : nil,
                expirationDate: nil,
                updatedAt: Date(),
                isDebugOverride: true
            )
            debugEntitlementOverride = status
            applyEntitlement(status)
        } else {
            debugEntitlementOverride = nil
            Task { await refreshEntitlements() }
        }
    }

    var debugOverrideState: Bool? { debugEntitlementOverride?.isPro }
    #endif

    private func applyEntitlement(_ newStatus: ProEntitlementStatus) {
        let changed = (entitlement.isPro != newStatus.isPro) || (entitlement.productID != newStatus.productID)
        entitlement = newStatus
        store.saveProEntitlement(newStatus)
        if changed {
            #if canImport(WidgetKit)
            WidgetCenter.shared.reloadAllTimelines()
            #endif
        }
    }

    // MARK: - Pure Verification & Resolution Helpers

    public struct VerifiedEntitlementRecord: Sendable {
        public let productID: String
        public let revocationDate: Date?
        public let expirationDate: Date?

        public init(productID: String, revocationDate: Date? = nil, expirationDate: Date? = nil) {
            self.productID = productID
            self.revocationDate = revocationDate
            self.expirationDate = expirationDate
        }
    }

    public nonisolated static func resolveEntitlement(
        from records: [VerifiedEntitlementRecord],
        now: Date = Date()
    ) -> ProEntitlementStatus {
        var bestProduct: ProProductID?
        var bestExpiration: Date?

        for record in records {
            guard record.revocationDate == nil else { continue }
            if let exp = record.expirationDate, exp <= now { continue }
            guard let known = ProProductID(rawValue: record.productID) else { continue }
            if bestProduct == nil || known.priority > bestProduct!.priority {
                bestProduct = known
                bestExpiration = known == .lifetime ? nil : record.expirationDate
            }
        }

        guard let bestProduct else {
            return ProEntitlementStatus(isPro: false, updatedAt: now)
        }

        return ProEntitlementStatus(
            isPro: true,
            productID: bestProduct.rawValue,
            planName: bestProduct.displayName,
            expirationDate: bestExpiration,
            updatedAt: now,
            isDebugOverride: false
        )
    }

    private nonisolated static func checkVerified<T>(_ result: VerificationResult<T>) throws -> T {
        switch result {
        case .unverified(_, let error):
            throw error
        case .verified(let safe):
            return safe
        }
    }
}
