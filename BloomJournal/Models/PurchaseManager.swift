import Foundation
import Combine
import RevenueCat

class PurchaseManager: ObservableObject {
    @Published private(set) var isPro: Bool = false
    @Published private(set) var priceString: String?

    static let freeVisionLimit = 2
    static let entitlementID = "Bloom Journal Pro"
    static let productID = "com.pandagiken.bloomjournal.app.pro"

    init() {
        Purchases.shared.getCustomerInfo { [weak self] customerInfo, _ in
            Task { @MainActor [weak self] in
                self?.updateProStatus(from: customerInfo)
            }
        }
        Task { @MainActor [weak self] in
            // 起動直後は通信が立ち上がっていないことがある。ここで取れなくても
            // ペイウォールを開くときに取り直すので、**この経路では計測に出さない。**
            await self?.loadPrice(reportIfMissing: false)
        }
    }

    /// 価格を読む。取れなければ `priceString` は nil のままになる。
    ///
    /// `reportIfMissing` は `paywall_product_missing` を送るかどうか。
    /// **起動時の失敗では送らない。** このイベントは「ASC側でIAPが未承認＝
    /// そもそも売れない」を見つけるために入れたもので、起動直後の通信失敗で
    /// 鳴るとその判定ができなくなる(2026-12-19に1件、app_openedの1秒後に鳴った)。
    /// ペイウォールを開いた時点で取れないことだけが、意味のある信号。
    @MainActor
    func loadPrice(reportIfMissing: Bool = true) async {
        let products = await Purchases.shared.products([Self.productID])
        priceString = products.first?.localizedPriceString
        if products.isEmpty && reportIfMissing {
            // 商品が返らない＝ASC側でIAPが未承認か、製品IDの不一致。
            // 価格が出ず購入ボタンも機能しないので、計測しないと「押されていない」と誤読する。
            Analytics.shared.track(AnalyticsEvent.paywallProductMissing, ["reason": "empty"])
        }
    }

    @MainActor
    func purchase() async throws {
        let products = await Purchases.shared.products([Self.productID])
        guard let product = products.first else {
            throw PurchaseError.productNotFound
        }
        // RevenueCatのpurchase(product:)は「やめた」では例外を投げず、
        // userCancelled: trueで正常に返ってくる(SDKのドキュメント参照)。
        // これを見ずに「エンタイトルメントが付いていない」とだけ判定すると、
        // 単なるキャンセルまで「購入に失敗しました」というエラー表示になってしまう。
        let result = try await Purchases.shared.purchase(product: product)
        updateProStatus(from: result.customerInfo)
        if result.userCancelled {
            throw PurchaseError.cancelled
        }
        if !isPro {
            throw PurchaseError.notEntitled
        }
    }

    @MainActor
    func restore() async throws {
        let customerInfo = try await Purchases.shared.restorePurchases()
        updateProStatus(from: customerInfo)
        if !isPro {
            throw PurchaseError.notEntitled
        }
    }

    @MainActor
    private func updateProStatus(from customerInfo: CustomerInfo?) {
        isPro = customerInfo?.entitlements[Self.entitlementID]?.isActive == true
    }

    #if DEBUG
    func toggleProForDebug() {
        isPro.toggle()
    }
    #endif
}

enum PurchaseError: LocalizedError {
    case productNotFound
    case notEntitled
    case cancelled

    var errorDescription: String? {
        switch self {
        case .productNotFound: return NSLocalizedString("error_product_not_found", comment: "Purchase error: product not found")
        case .notEntitled: return NSLocalizedString("error_not_entitled", comment: "Purchase error: entitlement not confirmed")
        case .cancelled: return nil
        }
    }
}
