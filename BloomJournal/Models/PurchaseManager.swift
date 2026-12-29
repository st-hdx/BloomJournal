import Foundation
import Combine
import RevenueCat

class PurchaseManager: ObservableObject {
    @Published private(set) var isPro: Bool = false
    @Published private(set) var priceString: String?
    /// 価格の取得中。
    @Published private(set) var isLoadingPrice: Bool = false

    /// 走っている取得。二重取得を防ぐためだけに持つ。
    private var priceLoad: Task<Void, Never>?

    /// 価格取得の試行回数と待ち時間。
    ///
    /// 1回で諦めると、通信が立ち上がりきる前の一瞬の失敗がそのまま
    /// 「価格の出ないペイウォール」になる(2026-12-19の1件がこれ)。
    /// 一方でこれはユーザーが見ている画面なので、待たせる上限を決める。
    /// 0.4s + 1.2s の2回だけ待ち足して、最悪でも +1.6s に収める。
    /// IAPが本当に未承認なら何回やっても空なので、増やす意味はない。
    private static let priceFetchAttempts = 3
    private static let priceRetryDelays: [UInt64] = [400_000_000, 1_200_000_000]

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
    ///
    /// 空で返ったら `priceFetchAttempts` 回まで取り直す。**送るのは出し切ってから。**
    /// 1回目で送ると「一瞬落ちただけ」と「本当に売れない」が同じ1件に見える。
    @MainActor
    func loadPrice(reportIfMissing: Bool = true) async {
        // 起動時の取得が走っている最中にペイウォールが開くことがある
        // (再試行を入れて、その窓が最大1.6秒に伸びた)。二重に叩くと、
        // 片方が成功する直前にもう片方が「空」を送ってしまう。
        // 走っているものがあれば、それを待ってから結果だけ見る。
        if let running = priceLoad {
            await running.value
        } else {
            let task = Task { @MainActor [weak self] in
                guard let self = self else { return }
                await self.fetchPrice()
            }
            priceLoad = task
            await task.value
            priceLoad = nil
        }

        // 取り切れなかった。
        if priceString == nil && reportIfMissing {
            // 商品が返らない＝ASC側でIAPが未承認か、製品IDの不一致、または通信断。
            // 価格が出ず購入ボタンも機能しないので、計測しないと「押されていない」と誤読する。
            // attempts を添えて、再試行で救えていないことを後から確かめられるようにする。
            Analytics.shared.track(AnalyticsEvent.paywallProductMissing,
                                   ["reason": "empty",
                                    "attempts": String(Self.priceFetchAttempts)])
        }
    }

    /// 実際に取りにいく部分。空なら間を空けて取り直す。
    @MainActor
    private func fetchPrice() async {
        isLoadingPrice = true
        defer { isLoadingPrice = false }

        for attempt in 1...Self.priceFetchAttempts {
            // RevenueCatの products(_:) は投げない。通信失敗もIAP未承認も
            // 同じ空配列で返るので、**ここでは reason を分けられない**
            // (分けるなら getOfferings に移す必要がある)。
            let products = await Purchases.shared.products([Self.productID])
            if let price = products.first?.localizedPriceString {
                // 取得済みの価格を nil で上書きしない。
                // 一度出ていた値段が消えるほうが、古い値段より悪い。
                priceString = price
                return
            }
            if attempt < Self.priceFetchAttempts {
                try? await Task.sleep(nanoseconds: Self.priceRetryDelays[attempt - 1])
            }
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
