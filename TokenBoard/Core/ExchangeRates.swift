import Foundation

actor ExchangeRates {
    static let shared = ExchangeRates()
    private var isRefreshing = false

    struct Response: Decodable {
        let result: String
        let base_code: String
        let time_last_update_unix: Double
        let rates: [String: Double]
    }

    func refreshIfNeeded() async {
        let defaults = UserDefaults.standard
        let needsRefresh = defaults.double(forKey: "usdToCNY") <= 0 || defaults.double(forKey: "exchangeRateUpdatedAt") <= 0 ||
            defaults.double(forKey: "exchangeRateFetchedAt") < Date().timeIntervalSince1970 - 24 * 3600
        guard !isRefreshing, needsRefresh else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            var request = URLRequest(url: URL(string: "https://open.er-api.com/v6/latest/USD")!)
            request.timeoutInterval = 8
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return }
            let result = try JSONDecoder().decode(Response.self, from: data)
            guard result.result == "success", result.base_code == "USD", let rate = result.rates["CNY"],
                  rate.isFinite, rate > 0, result.time_last_update_unix > 0 else { return }
            defaults.set(rate, forKey: "usdToCNY")
            defaults.set(result.time_last_update_unix, forKey: "exchangeRateUpdatedAt")
            defaults.set(Date().timeIntervalSince1970, forKey: "exchangeRateFetchedAt")
        } catch {
            // Keep the last successfully fetched rate for offline use.
        }
    }
}
