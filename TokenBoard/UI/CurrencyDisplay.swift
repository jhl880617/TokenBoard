import SwiftUI

struct CurrencyCostText: View {
    let amount: Double?
    let hideAmounts: Bool
    @AppStorage(BoardPreference.currency, store: SharedStorage.preferences) private var currency = "USD"
    @AppStorage(BoardPreference.usdToCNY, store: SharedStorage.preferences) private var rate = 0.0

    var body: some View {
        Text(hideAmounts ? "••••" : amount.map { UsageFormat.currency($0, code: currency, usdToCNY: rate) } ?? "价格待填写")
    }
}

struct CurrencyRateAttribution: View {
    @AppStorage(BoardPreference.currency, store: SharedStorage.preferences) private var currency = "USD"
    var body: some View {
        if currency == "CNY" {
            Link("汇率：ExchangeRate-API", destination: URL(string: "https://www.exchangerate-api.com")!)
                .font(BoardFont.sans(11)).foregroundStyle(.secondary)
        }
    }
}
