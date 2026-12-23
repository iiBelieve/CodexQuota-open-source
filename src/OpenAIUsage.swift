import Foundation
import Security

struct OpenAICycleUsage {
    /// 当前 18 日账期内的官方 Costs API 金额；nil 表示请求失败，0 表示接口明确返回无费用。
    let officialCostsUSD: Double?
    /// Official Costs 日桶，key 是 UTC bucket start_time。
    let officialCostsByDayUSD: [Int: Double]?
    /// 从官方 Usage API 的模型令牌数按公开单价估算；未知/非文本模型会返回 nil。
    let usageEstimateUSD: Double?
    /// Official Usage 按 UTC 日桶（start_time）估算的已计价模型金额，用于补齐 Costs API 当日结算延迟。
    let usageEstimateByDayUSD: [Int: Double]?
    let unpricedModels: [String]
    /// 通过同系列最新单价兜底估算的新模型（当日可实时扣减，次日 Costs 结算后自动校准）。
    let fallbackPricedModels: [String]
    let fetchedAt: Date

    init(officialCostsUSD: Double?,
         officialCostsByDayUSD: [Int: Double]?,
         usageEstimateUSD: Double?,
         usageEstimateByDayUSD: [Int: Double]?,
         unpricedModels: [String],
         fallbackPricedModels: [String] = [],
         fetchedAt: Date) {
        self.officialCostsUSD = officialCostsUSD
        self.officialCostsByDayUSD = officialCostsByDayUSD
        self.usageEstimateUSD = usageEstimateUSD
        self.usageEstimateByDayUSD = usageEstimateByDayUSD
        self.unpricedModels = unpricedModels
        self.fallbackPricedModels = fallbackPricedModels
        self.fetchedAt = fetchedAt
    }

    var usesUsageEstimate: Bool {
        (officialCostsUSD ?? 0) <= 0 && usageEstimateUSD != nil
    }

    /// 按 UTC 日桶合并官方 Costs 与实时 Usage 估算：同一天取较大值，绝不重复叠加。
    /// 已结算日期无缝采用权威 Costs，当日尚未结算的桶自动由实时 Usage 估算补齐。
    var effectiveDailyCostsUSD: [Int: Double] {
        var merged = officialCostsByDayUSD ?? [:]
        if let dailyUsage = usageEstimateByDayUSD {
            for (day, estimate) in dailyUsage {
                merged[day] = max(merged[day] ?? 0, estimate)
            }
        }
        return merged
    }

    /// 当前账期合并后的有效总花费（已结算 Costs + 未结算日桶的实时 Usage 估算）。
    var effectiveTotalUSD: Double {
        let daily = effectiveDailyCostsUSD
        if !daily.isEmpty {
            return daily.values.reduce(0, +)
        }
        return max(officialCostsUSD ?? 0, usageEstimateUSD ?? 0)
    }

    /// 是否包含尚未被 Costs API 结算、当前由 Usage 实时估算补齐的日桶。
    var includesLiveUsageSupplement: Bool {
        guard let dailyUsage = usageEstimateByDayUSD else { return false }
        let costsByDay = officialCostsByDayUSD ?? [:]
        return dailyUsage.contains { day, estimate in
            estimate > (costsByDay[day] ?? 0) + 0.0001
        }
    }
}

struct OpenAICostsPage {
    let amountUSD: Double
    let dailyAmountsUSD: [Int: Double]
    let nextPage: String?
}

struct OpenAIUsagePage {
    let modelUsage: [String: OpenAIModelTokenUsage]
    let dailyModelUsage: [Int: [String: OpenAIModelTokenUsage]]
    let nextPage: String?
}

struct OpenAIModelTokenUsage {
    let model: String
    let serviceTier: String?
    let batch: Bool
    var inputTokens = 0.0
    var cachedInputTokens = 0.0
    var inputUncachedTokens = 0.0
    var hasInputUncachedTokens = true
    var cacheWriteTokens = 0.0
    var cacheWrite30mTokens = 0.0
    var cacheWrite12hTokens = 0.0
    var outputTokens = 0.0
    var nonTextTokens = 0.0

    mutating func add(_ result: [String: Any]) {
        inputTokens += OpenAIUsageClient.number(result["input_tokens"]) ?? 0
        cachedInputTokens += OpenAIUsageClient.number(result["input_cached_tokens"]) ?? 0
        cacheWriteTokens += OpenAIUsageClient.number(result["input_cache_write_tokens"]) ?? 0
        cacheWrite30mTokens += OpenAIUsageClient.number(result["input_cache_write_30m_tokens"]) ?? 0
        cacheWrite12hTokens += OpenAIUsageClient.number(result["input_cache_write_12h_tokens"]) ?? 0
        outputTokens += OpenAIUsageClient.number(result["output_tokens"]) ?? 0
        nonTextTokens += OpenAIUsageClient.number(result["input_audio_tokens"]) ?? 0
        nonTextTokens += OpenAIUsageClient.number(result["output_audio_tokens"]) ?? 0
        nonTextTokens += OpenAIUsageClient.number(result["input_image_tokens"]) ?? 0
        nonTextTokens += OpenAIUsageClient.number(result["output_image_tokens"]) ?? 0

        if let uncached = OpenAIUsageClient.number(result["input_uncached_tokens"]) {
            inputUncachedTokens += uncached
        } else {
            hasInputUncachedTokens = false
        }
    }
}

struct OpenAIUsageEstimate {
    let amountUSD: Double?
    let unpricedModels: [String]
    let fallbackPricedModels: [String]
}

enum OpenAIUsageError: LocalizedError {
    case invalidURL
    case invalidResponse
    case httpStatus(Int)
    case apiMessage(String)
    case unsupportedCurrency(String)
    case paginationLimit
    case unsupportedUsageGrouping

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "无法构造 OpenAI API 请求地址"
        case .invalidResponse:
            return "OpenAI API 返回了无法识别的数据"
        case .httpStatus(401), .httpStatus(403):
            return "Admin API Key 无效或没有组织用量权限"
        case .httpStatus(429):
            return "OpenAI API 请求过于频繁，请稍后再试"
        case .httpStatus(let status):
            return "OpenAI API 请求失败（HTTP \(status)）"
        case .apiMessage(let message):
            return message
        case .unsupportedCurrency(let currency):
            return "OpenAI Costs API 返回了非 USD 币种：\(currency)"
        case .paginationLimit:
            return "OpenAI Usage API 分页过多，已停止请求以保护账户"
        case .unsupportedUsageGrouping:
            return "OpenAI Usage API 不支持按模型/服务层级分组"
        }
    }
}

enum OpenAIAdminKeychain {
    private static let service = "local.codexquota.openai-admin"
    private static let account = "admin-api-key"

    static func read() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ key: String) -> Bool {
        guard let data = key.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let updates: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }

        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    static func delete() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

enum OpenAIUsageClient {
    private static let costsEndpoint = URL(string: "https://api.openai.com/v1/organization/costs")!
    private static let usageEndpoint = URL(string: "https://api.openai.com/v1/organization/usage/completions")!
    private static let maximumPages = 12

    private struct ModelPrice {
        let input: Double
        let output: Double
        let cachedInput: Double
        let cacheWrite30m: Double
        let cacheWrite12h: Double
    }

    /// Current public standard rates in USD per 1M tokens, sourced from OpenAI's pricing page.
    /// Sorted by prefix length descending at runtime so longer model IDs always win over shared prefixes.
    private static let prices: [(prefix: String, rate: ModelPrice)] = [
        // GPT-6 系列
        ("gpt-6.3-astra", ModelPrice(input: 8, output: 40, cachedInput: 0.40, cacheWrite30m: 10, cacheWrite12h: 20)),
        ("gpt-6.2-astra", ModelPrice(input: 8, output: 40, cachedInput: 0.40, cacheWrite30m: 10, cacheWrite12h: 20)),
        ("gpt-6.2-sol", ModelPrice(input: 2, output: 10, cachedInput: 0.10, cacheWrite30m: 2.5, cacheWrite12h: 5)),
        ("gpt-6.1-sol", ModelPrice(input: 2, output: 10, cachedInput: 0.10, cacheWrite30m: 2.5, cacheWrite12h: 5)),
        ("gpt-6.1-terra", ModelPrice(input: 1, output: 5, cachedInput: 0.05, cacheWrite30m: 1.25, cacheWrite12h: 2.5)),
        ("gpt-6-astra", ModelPrice(input: 10, output: 50, cachedInput: 1, cacheWrite30m: 12.5, cacheWrite12h: 25)),
        ("gpt-6-sol", ModelPrice(input: 2, output: 10, cachedInput: 0.20, cacheWrite30m: 2.5, cacheWrite12h: 5)),
        ("gpt-6-luna", ModelPrice(input: 0.10, output: 0.50, cachedInput: 0.01, cacheWrite30m: 0.125, cacheWrite12h: 0.25)),

        // GPT-5 系列（含 Pro / Mini / Nano / Codex / 5.6）
        ("gpt-5.6-cyber", ModelPrice(input: 12.5, output: 75, cachedInput: 1.25, cacheWrite30m: 15.625, cacheWrite12h: 31.25)),
        ("gpt-5.6-sol", ModelPrice(input: 4, output: 20, cachedInput: 0.40, cacheWrite30m: 5, cacheWrite12h: 10)),
        ("gpt-5.6-terra", ModelPrice(input: 2, output: 12, cachedInput: 0.20, cacheWrite30m: 2.5, cacheWrite12h: 5)),
        ("gpt-5.6-luna", ModelPrice(input: 0.20, output: 1.20, cachedInput: 0.02, cacheWrite30m: 0.25, cacheWrite12h: 0.50)),
        ("gpt-5.5-pro", ModelPrice(input: 30, output: 180, cachedInput: 0, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5.5", ModelPrice(input: 5, output: 30, cachedInput: 0.50, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5.4-pro", ModelPrice(input: 30, output: 180, cachedInput: 0, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5.4-mini", ModelPrice(input: 0.75, output: 4.50, cachedInput: 0.075, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5.4-nano", ModelPrice(input: 0.20, output: 1.25, cachedInput: 0.02, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5.4", ModelPrice(input: 2.50, output: 15, cachedInput: 0.25, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5.3-codex-spark", ModelPrice(input: 1.75, output: 14, cachedInput: 0.175, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5.3-codex", ModelPrice(input: 1.75, output: 14, cachedInput: 0.175, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5.2-pro", ModelPrice(input: 21, output: 168, cachedInput: 0, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5.2", ModelPrice(input: 1.75, output: 14, cachedInput: 0.175, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5.1-codex", ModelPrice(input: 1.25, output: 10, cachedInput: 0.125, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5.1", ModelPrice(input: 1.25, output: 10, cachedInput: 0.125, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5-pro", ModelPrice(input: 15, output: 120, cachedInput: 0, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5-codex", ModelPrice(input: 1.25, output: 10, cachedInput: 0.125, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5-chat-latest", ModelPrice(input: 1.25, output: 10, cachedInput: 0.125, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5-mini", ModelPrice(input: 0.25, output: 2, cachedInput: 0.025, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5-nano", ModelPrice(input: 0.05, output: 0.40, cachedInput: 0.005, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-5", ModelPrice(input: 1.25, output: 10, cachedInput: 0.125, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("codex-mini", ModelPrice(input: 1.50, output: 6, cachedInput: 0.375, cacheWrite30m: 0, cacheWrite12h: 0)),

        // o 系列推理模型
        ("o4-mini", ModelPrice(input: 1.10, output: 4.40, cachedInput: 0.275, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("o3-pro", ModelPrice(input: 20, output: 80, cachedInput: 0, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("o3-mini", ModelPrice(input: 1.10, output: 4.40, cachedInput: 0.55, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("o3", ModelPrice(input: 2, output: 8, cachedInput: 0.50, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("o1-pro", ModelPrice(input: 150, output: 600, cachedInput: 0, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("o1-mini", ModelPrice(input: 1.10, output: 4.40, cachedInput: 0.55, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("o1", ModelPrice(input: 15, output: 60, cachedInput: 7.50, cacheWrite30m: 0, cacheWrite12h: 0)),

        // GPT-4 / 4o / 4.1 / 3.5 系列
        ("gpt-4.1-mini", ModelPrice(input: 0.40, output: 1.60, cachedInput: 0.10, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-4.1-nano", ModelPrice(input: 0.10, output: 0.40, cachedInput: 0.025, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-4.1", ModelPrice(input: 2, output: 8, cachedInput: 0.50, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-4o-2024-05-13", ModelPrice(input: 5, output: 15, cachedInput: 0, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-4o-mini", ModelPrice(input: 0.15, output: 0.60, cachedInput: 0.075, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-4o", ModelPrice(input: 2.50, output: 10, cachedInput: 1.25, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-4-turbo", ModelPrice(input: 10, output: 30, cachedInput: 0, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-4", ModelPrice(input: 30, output: 60, cachedInput: 0, cacheWrite30m: 0, cacheWrite12h: 0)),
        ("gpt-3.5-turbo", ModelPrice(input: 0.50, output: 1.50, cachedInput: 0, cacheWrite30m: 0, cacheWrite12h: 0))
    ].sorted { $0.prefix.count > $1.prefix.count }

    /// 同系列未来小版本兜底单价（例如未来上线 gpt-6.3-sol / gpt-6.2-terra / gpt-6.2-luna 时，
    /// 先沿用该档位最新公开单价做当日实时估算，待次日 Costs API 结算后无缝校准）。
    private static let familyFallbackPrices: [String: ModelPrice] = [
        "astra": ModelPrice(input: 8, output: 40, cachedInput: 0.40, cacheWrite30m: 10, cacheWrite12h: 20),
        "sol": ModelPrice(input: 2, output: 10, cachedInput: 0.10, cacheWrite30m: 2.5, cacheWrite12h: 5),
        "terra": ModelPrice(input: 1, output: 5, cachedInput: 0.05, cacheWrite30m: 1.25, cacheWrite12h: 2.5),
        "luna": ModelPrice(input: 0.10, output: 0.50, cachedInput: 0.01, cacheWrite30m: 0.125, cacheWrite12h: 0.25),
        "cyber": ModelPrice(input: 12.5, output: 75, cachedInput: 1.25, cacheWrite30m: 15.625, cacheWrite12h: 31.25)
    ]

    /// 可选本地单价覆盖文件（无需重编译即可新增/调整模型单价）。
    private static func loadCustomPrices() -> [(prefix: String, rate: ModelPrice)] {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CodexQuota/model-prices.json")
        guard let data = try? Data(contentsOf: url),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else {
            return []
        }
        return raw.compactMap { key, dict in
            guard let input = number(dict["input"]),
                  let output = number(dict["output"]) else { return nil }
            let rate = ModelPrice(
                input: input,
                output: output,
                cachedInput: number(dict["cachedInput"]) ?? 0,
                cacheWrite30m: number(dict["cacheWrite30m"]) ?? 0,
                cacheWrite12h: number(dict["cacheWrite12h"]) ?? 0
            )
            return (prefix: key.lowercased(), rate: rate)
        }.sorted { $0.prefix.count > $1.prefix.count }
    }

    static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }

    static func billingCycleStart(for date: Date, startDay: Int = 18,
                                  timeZone: TimeZone = .current) -> Date {
        guard (1...28).contains(startDay) else { return date }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month], from: date)
        guard let year = parts.year, let month = parts.month,
              let thisMonthStart = calendar.date(from: DateComponents(year: year, month: month, day: startDay)) else {
            return date
        }
        return date >= thisMonthStart
            ? thisMonthStart
            : (calendar.date(byAdding: .month, value: -1, to: thisMonthStart) ?? thisMonthStart)
    }

    static func fetchBillingCycleToDate(apiKey: String,
                                        completion: @escaping (Result<OpenAICycleUsage, Error>) -> Void) {
        let now = Date()
        let startTime = Int(billingCycleStart(for: now).timeIntervalSince1970)
        let endTime = Int(now.timeIntervalSince1970)

        // Both official endpoints are paginated independently. Run them concurrently so
        // refresh latency is the slower stream, not the sum of Costs + Usage page chains.
        let group = DispatchGroup()
        let lock = NSLock()
        var costsResult: Result<OpenAICostsPage, Error>?
        var usageResult: Result<OpenAIUsagePage, Error>?

        group.enter()
        fetchAllCosts(apiKey: apiKey, startTime: startTime, endTime: endTime) { result in
            lock.lock()
            costsResult = result
            lock.unlock()
            group.leave()
        }
        group.enter()
        fetchAllUsage(apiKey: apiKey, startTime: startTime, endTime: endTime) { result in
            lock.lock()
            usageResult = result
            lock.unlock()
            group.leave()
        }

        group.notify(queue: .global(qos: .utility)) {
            lock.lock()
            let costs = costsResult
            let usage = usageResult
            lock.unlock()
            guard let costs, let usage else {
                completion(.failure(OpenAIUsageError.invalidResponse))
                return
            }

            let costPage: OpenAICostsPage?
            if case .success(let value) = costs { costPage = value } else { costPage = nil }
            let officialCost = costPage?.amountUSD
            let usagePage: OpenAIUsagePage?
            if case .success(let value) = usage { usagePage = value } else { usagePage = nil }
            let estimate = usagePage.map { estimateUSD(for: $0.modelUsage) }
            let dailyEstimate = usagePage.map { estimateDailyUSD(for: $0.dailyModelUsage) }
            let unpriced = estimate?.unpricedModels ?? []
            let fallbackPriced = estimate?.fallbackPricedModels ?? []

            if officialCost == nil, estimate?.amountUSD == nil, dailyEstimate == nil {
                let error: Error
                if case .failure(let usageError) = usage {
                    error = usageError
                } else if case .failure(let costsError) = costs {
                    error = costsError
                } else {
                    error = OpenAIUsageError.invalidResponse
                }
                completion(.failure(error))
                return
            }
            completion(.success(OpenAICycleUsage(
                officialCostsUSD: officialCost,
                officialCostsByDayUSD: costPage?.dailyAmountsUSD,
                usageEstimateUSD: estimate?.amountUSD,
                usageEstimateByDayUSD: dailyEstimate,
                unpricedModels: unpriced,
                fallbackPricedModels: fallbackPriced,
                fetchedAt: Date()
            )))
        }
    }

    private static func fetchAllCosts(apiKey: String, startTime: Int, endTime: Int,
                                      completion: @escaping (Result<OpenAICostsPage, Error>) -> Void) {
        fetchCostsPage(apiKey: apiKey, startTime: startTime, endTime: endTime,
                       cursor: nil, pageIndex: 0, total: 0, dailyAmounts: [:], completion: completion)
    }

    private static func fetchCostsPage(apiKey: String, startTime: Int, endTime: Int,
                                       cursor: String?, pageIndex: Int, total: Double,
                                       dailyAmounts: [Int: Double],
                                       completion: @escaping (Result<OpenAICostsPage, Error>) -> Void) {
        guard pageIndex < maximumPages else {
            completion(.failure(OpenAIUsageError.paginationLimit))
            return
        }
        var query = commonQuery(startTime: startTime, endTime: endTime)
        if let cursor, !cursor.isEmpty { query.append(URLQueryItem(name: "page", value: cursor)) }
        requestJSON(endpoint: costsEndpoint, apiKey: apiKey, query: query) { result in
            do {
                let data = try result.get()
                let page = try decodeCostsPage(data)
                let nextTotal = total + page.amountUSD
                var combinedDailyAmounts = dailyAmounts
                for (startTime, amount) in page.dailyAmountsUSD {
                    combinedDailyAmounts[startTime, default: 0] += amount
                }
                if let next = page.nextPage, !next.isEmpty {
                    fetchCostsPage(apiKey: apiKey, startTime: startTime, endTime: endTime,
                                   cursor: next, pageIndex: pageIndex + 1, total: nextTotal,
                                   dailyAmounts: combinedDailyAmounts, completion: completion)
                } else {
                    completion(.success(OpenAICostsPage(amountUSD: nextTotal,
                                                        dailyAmountsUSD: combinedDailyAmounts,
                                                        nextPage: nil)))
                }
            } catch {
                completion(.failure(error))
            }
        }
    }

    private static func fetchAllUsage(apiKey: String, startTime: Int, endTime: Int,
                                      completion: @escaping (Result<OpenAIUsagePage, Error>) -> Void) {
        fetchUsagePage(apiKey: apiKey, startTime: startTime, endTime: endTime,
                       cursor: nil, pageIndex: 0, totals: [:], dailyTotals: [:], completion: completion)
    }

    private static func fetchUsagePage(apiKey: String, startTime: Int, endTime: Int,
                                       cursor: String?, pageIndex: Int,
                                       totals: [String: OpenAIModelTokenUsage],
                                       dailyTotals: [Int: [String: OpenAIModelTokenUsage]],
                                       completion: @escaping (Result<OpenAIUsagePage, Error>) -> Void) {
        guard pageIndex < maximumPages else {
            completion(.failure(OpenAIUsageError.paginationLimit))
            return
        }
        var query = commonQuery(startTime: startTime, endTime: endTime)
        query.append(URLQueryItem(name: "group_by[]", value: "model"))
        query.append(URLQueryItem(name: "group_by[]", value: "service_tier"))
        query.append(URLQueryItem(name: "group_by[]", value: "batch"))
        if let cursor, !cursor.isEmpty { query.append(URLQueryItem(name: "page", value: cursor)) }
        requestJSON(endpoint: usageEndpoint, apiKey: apiKey, query: query) { result in
            do {
                let data = try result.get()
                let page = try decodeUsagePage(data)
                var combined = totals
                for (key, value) in page.modelUsage {
                    if var existing = combined[key] {
                        existing.merge(value)
                        combined[key] = existing
                    } else {
                        combined[key] = value
                    }
                }
                var combinedDaily = dailyTotals
                for (day, models) in page.dailyModelUsage {
                    var dayMap = combinedDaily[day] ?? [:]
                    for (key, value) in models {
                        if var existing = dayMap[key] {
                            existing.merge(value)
                            dayMap[key] = existing
                        } else {
                            dayMap[key] = value
                        }
                    }
                    combinedDaily[day] = dayMap
                }
                if let next = page.nextPage, !next.isEmpty {
                    fetchUsagePage(apiKey: apiKey, startTime: startTime, endTime: endTime,
                                   cursor: next, pageIndex: pageIndex + 1, totals: combined,
                                   dailyTotals: combinedDaily, completion: completion)
                } else {
                    completion(.success(OpenAIUsagePage(modelUsage: combined,
                                                        dailyModelUsage: combinedDaily,
                                                        nextPage: nil)))
                }
            } catch {
                completion(.failure(error))
            }
        }
    }

    private static func commonQuery(startTime: Int, endTime: Int) -> [URLQueryItem] {
        [
            URLQueryItem(name: "start_time", value: String(startTime)),
            URLQueryItem(name: "end_time", value: String(endTime)),
            URLQueryItem(name: "bucket_width", value: "1d")
        ]
    }

    static func utcDayStart(for timestamp: TimeInterval) -> Int {
        (Int(timestamp) / 86_400) * 86_400
    }

    static func costDeltaSinceSnapshot(snapshotAt: TimeInterval,
                                       snapshotDayAmountUSD: Double,
                                       dailyAmountsUSD: [Int: Double]) -> Double {
        let snapshotDay = utcDayStart(for: snapshotAt)
        return dailyAmountsUSD.reduce(0) { total, bucket in
            guard bucket.key >= snapshotDay else { return total }
            let delta = bucket.key == snapshotDay
                ? max(0, bucket.value - snapshotDayAmountUSD)
                : bucket.value
            return total + delta
        }
    }

    private static func requestJSON(endpoint: URL, apiKey: String, query: [URLQueryItem],
                                    completion: @escaping (Result<Data, Error>) -> Void) {
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = query
        guard let url = components?.url else {
            completion(.failure(OpenAIUsageError.invalidURL))
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                completion(.failure(error))
                return
            }
            guard let http = response as? HTTPURLResponse, let data else {
                completion(.failure(OpenAIUsageError.invalidResponse))
                return
            }
            guard (200..<300).contains(http.statusCode) else {
                if let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let apiError = body["error"] as? [String: Any],
                   let message = apiError["message"] as? String,
                   !message.isEmpty {
                    completion(.failure(OpenAIUsageError.apiMessage(message)))
                } else {
                    completion(.failure(OpenAIUsageError.httpStatus(http.statusCode)))
                }
                return
            }
            completion(.success(data))
        }.resume()
    }

    static func decodeCostsPage(_ data: Data) throws -> OpenAICostsPage {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let buckets = object["data"] as? [[String: Any]] else {
            throw OpenAIUsageError.invalidResponse
        }
        var amountUSD = 0.0
        var dailyAmountsUSD: [Int: Double] = [:]
        for bucket in buckets {
            let bucketStart = (bucket["start_time"] as? NSNumber)?.intValue
            guard let results = bucket["results"] as? [[String: Any]] else { continue }
            var bucketAmountUSD = 0.0
            for result in results {
                guard let amount = result["amount"] as? [String: Any] else { continue }
                if let currency = amount["currency"] as? String, currency.lowercased() != "usd" {
                    throw OpenAIUsageError.unsupportedCurrency(currency)
                }
                let value = number(amount["value"]) ?? 0
                amountUSD += value
                bucketAmountUSD += value
            }
            if let bucketStart { dailyAmountsUSD[bucketStart, default: 0] += bucketAmountUSD }
        }
        return OpenAICostsPage(amountUSD: amountUSD,
                               dailyAmountsUSD: dailyAmountsUSD,
                               nextPage: object["next_page"] as? String)
    }

    static func decodeUsagePage(_ data: Data) throws -> OpenAIUsagePage {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let buckets = object["data"] as? [[String: Any]] else {
            throw OpenAIUsageError.invalidResponse
        }
        var grouped: [String: OpenAIModelTokenUsage] = [:]
        var dailyGrouped: [Int: [String: OpenAIModelTokenUsage]] = [:]
        for bucket in buckets {
            let bucketStart = (bucket["start_time"] as? NSNumber)?.intValue
            guard let results = bucket["results"] as? [[String: Any]] else { continue }
            var dayMap = bucketStart.flatMap { dailyGrouped[$0] } ?? [:]
            for result in results {
                let model = result["model"] as? String ?? "(未标记模型)"
                let tier = result["service_tier"] as? String
                let batch = (result["batch"] as? Bool) ?? false
                let key = [model, tier ?? "default", batch ? "batch" : "standard"].joined(separator: "|")
                if var existing = grouped[key] {
                    existing.add(result)
                    grouped[key] = existing
                } else {
                    var usage = OpenAIModelTokenUsage(model: model, serviceTier: tier, batch: batch)
                    usage.add(result)
                    grouped[key] = usage
                }
                if bucketStart != nil {
                    if var existing = dayMap[key] {
                        existing.add(result)
                        dayMap[key] = existing
                    } else {
                        var usage = OpenAIModelTokenUsage(model: model, serviceTier: tier, batch: batch)
                        usage.add(result)
                        dayMap[key] = usage
                    }
                }
            }
            if let bucketStart { dailyGrouped[bucketStart] = dayMap }
        }
        return OpenAIUsagePage(modelUsage: grouped,
                               dailyModelUsage: dailyGrouped,
                               nextPage: object["next_page"] as? String)
    }

    private static func tierMultiplier(for usage: OpenAIModelTokenUsage) -> Double? {
        var multiplier = 1.0
        if usage.batch {
            multiplier *= 0.5
        }
        if let rawTier = usage.serviceTier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawTier.isEmpty {
            switch rawTier {
            case "standard", "default", "auto":
                break
            case "priority", "fast":
                multiplier *= 2.0
            case "flex", "batch":
                multiplier *= 0.5
            default:
                return nil
            }
        }
        return multiplier
    }

    private static func estimateModelCostUSD(
        _ usage: OpenAIModelTokenUsage,
        customPrices: [(prefix: String, rate: ModelPrice)]
    ) -> (amount: Double?, unpricedReason: String?, usedFallback: Bool) {
        guard let resolved = price(for: usage.model, customPrices: customPrices) else {
            return (nil, usage.model, false)
        }
        guard let multiplier = tierMultiplier(for: usage) else {
            return (nil, "\(usage.model)（\(usage.serviceTier ?? "未知服务层级")）", false)
        }
        if usage.nonTextTokens > 0 {
            return (nil, "\(usage.model)（音频/图像令牌）", false)
        }
        if usage.cacheWriteTokens > 0 && usage.cacheWrite30mTokens + usage.cacheWrite12hTokens == 0 {
            return (nil, "\(usage.model)（缓存写入时长未知）", false)
        }
        let price = resolved.rate
        let uncached = usage.hasInputUncachedTokens
            ? usage.inputUncachedTokens
            : max(0, usage.inputTokens - usage.cachedInputTokens - usage.cacheWrite30mTokens - usage.cacheWrite12hTokens)
        let cost = (uncached * price.input
                    + usage.cachedInputTokens * price.cachedInput
                    + usage.cacheWrite30mTokens * price.cacheWrite30m
                    + usage.cacheWrite12hTokens * price.cacheWrite12h
                    + usage.outputTokens * price.output) * multiplier / 1_000_000
        return (cost, nil, resolved.isFallback)
    }

    static func estimateUSD(for modelUsage: [String: OpenAIModelTokenUsage]) -> OpenAIUsageEstimate {
        let customPrices = loadCustomPrices()
        var amount = 0.0
        var unpriced = Set<String>()
        var fallbackPriced = Set<String>()
        for usage in modelUsage.values {
            let result = estimateModelCostUSD(usage, customPrices: customPrices)
            if let cost = result.amount {
                amount += cost
                if result.usedFallback {
                    fallbackPriced.insert(usage.model)
                }
            } else if let reason = result.unpricedReason {
                unpriced.insert(reason)
            }
        }
        return OpenAIUsageEstimate(amountUSD: unpriced.isEmpty ? amount : nil,
                                   unpricedModels: unpriced.sorted(),
                                   fallbackPricedModels: fallbackPriced.sorted())
    }

    /// 按 UTC 日桶汇总已计价模型的估算金额。单日内未计价模型会被跳过（作为安全下界），待 Costs 结算后自动补齐。
    static func estimateDailyUSD(for dailyModelUsage: [Int: [String: OpenAIModelTokenUsage]]) -> [Int: Double] {
        let customPrices = loadCustomPrices()
        var daily: [Int: Double] = [:]
        for (day, models) in dailyModelUsage {
            var dayAmount = 0.0
            for usage in models.values {
                if let cost = estimateModelCostUSD(usage, customPrices: customPrices).amount {
                    dayAmount += cost
                }
            }
            daily[day] = dayAmount
        }
        return daily
    }

    private static func price(
        for model: String,
        customPrices: [(prefix: String, rate: ModelPrice)]
    ) -> (rate: ModelPrice, isFallback: Bool)? {
        let normalized = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let custom = customPrices.first(where: { normalized == $0.prefix || normalized.hasPrefix($0.prefix + "-") }) {
            return (custom.rate, false)
        }
        if let builtIn = prices.first(where: { normalized == $0.prefix || normalized.hasPrefix($0.prefix + "-") }) {
            return (builtIn.rate, false)
        }
        // 未来同系列版本兜底：如 gpt-6.3-sol / gpt-6.2-terra / gpt-6.2-luna / gpt-6.3-astra
        let pattern = #"^gpt-[0-9]+(?:\.[0-9]+)?-(astra|sol|terra|luna|cyber)(?:-.+)?$"#
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)),
           let tierRange = Range(match.range(at: 1), in: normalized),
           let rate = familyFallbackPrices[String(normalized[tierRange])] {
            return (rate, true)
        }
        return nil
    }
}

extension OpenAIModelTokenUsage {
    init(model: String, serviceTier: String?, batch: Bool) {
        self.model = model
        self.serviceTier = serviceTier
        self.batch = batch
    }

    mutating func merge(_ other: OpenAIModelTokenUsage) {
        inputTokens += other.inputTokens
        cachedInputTokens += other.cachedInputTokens
        cacheWriteTokens += other.cacheWriteTokens
        cacheWrite30mTokens += other.cacheWrite30mTokens
        cacheWrite12hTokens += other.cacheWrite12hTokens
        outputTokens += other.outputTokens
        nonTextTokens += other.nonTextTokens
        if hasInputUncachedTokens && other.hasInputUncachedTokens {
            inputUncachedTokens += other.inputUncachedTokens
        } else {
            hasInputUncachedTokens = false
        }
    }
}
