import Foundation

enum GoogleHealthClientError: Error, Equatable {
    case accountNotLinked
    case missingOAuthScope
    case authenticationRequired
    case invalidResponse
    case requestFailed
    case offline
    case retryable(retryAfter: TimeInterval?)

    static func isOffline(_ error: Error) -> Bool {
        if (error as? Self) == .offline { return true }
        guard let error = error as? URLError else { return false }
        return [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                .cannotConnectToHost, .dnsLookupFailed, .timedOut,
                .dataNotAllowed, .internationalRoamingOff].contains(error.code)
    }
}

struct GoogleHealthIdentity: Equatable, Sendable {
    let healthUserID: String
}

struct GoogleHealthClient: Sendable {
    static let googleSources = "users/me/dataSourceFamilies/google-sources"

    let baseURL: URL
    let session: URLSession

    init(baseURL: URL, session: URLSession = GoogleHealthHTTP.makeSession()) {
        self.baseURL = baseURL
        self.session = session
    }

    func identity(accessToken: String) async throws -> GoogleHealthIdentity {
        let response: IdentityResponse = try await get(
            path: "users/me/identity",
            accessToken: accessToken
        )
        guard (1...63).contains(response.healthUserId.count),
              response.healthUserId.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) else { throw GoogleHealthClientError.invalidResponse }
        return GoogleHealthIdentity(healthUserID: response.healthUserId)
    }

    func deviceSync(at date: Date, accessToken: String) async throws -> DeviceSyncDiagnostic {
        struct Device: Decodable { let deviceType: String?; let lastSyncTime: String? }
        struct Page: Decodable { let pairedDevices: [Device]?; let nextPageToken: String? }
        var pageToken: String?
        var seen = Set<String>()
        var latest: Date?
        var complete = true
        var count = 0
        let formatter = ISO8601DateFormatter()
        repeat {
            try Task.checkCancellation()
            var query = [URLQueryItem(name: "pageSize", value: "100")]
            if let pageToken { query.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            let page: Page = try await get(path: "users/me/pairedDevices", queryItems: query, accessToken: accessToken)
            for device in page.pairedDevices ?? [] {
                if device.deviceType == "SCALE" { continue }
                guard device.deviceType == "TRACKER" else { complete = false; continue }
                count += 1
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let fractional = device.lastSyncTime.flatMap { formatter.date(from: $0) }
                formatter.formatOptions = [.withInternetDateTime]
                guard let time = fractional ?? device.lastSyncTime.flatMap({ formatter.date(from: $0) }),
                      time <= date else { complete = false; continue }
                latest = max(latest ?? time, time)
            }
            pageToken = page.nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
            if let pageToken {
                guard seen.insert(pageToken).inserted, seen.count < 100 else { throw GoogleHealthClientError.invalidResponse }
            }
        } while pageToken != nil
        return DeviceSyncDiagnostic(lastSyncTime: latest, checkedAt: date, isComplete: complete && count > 0)
    }

    func steps(
        for day: LocalDay,
        calendar: Calendar,
        accessToken: String
    ) async throws -> MetricState<DailyMetricValue> {
        guard let start = day.date(in: calendar),
              let end = calendar.date(byAdding: .day, value: 1, to: start) else {
            throw GoogleHealthClientError.invalidResponse
        }

        let body = DailyRollupRequest(
            range: CivilRange(
                start: CivilDateTime(date: day, time: CivilTime()),
                end: CivilDateTime(date: LocalDay(date: end, calendar: calendar), time: CivilTime())
            ),
            windowSizeDays: 1,
            dataSourceFamily: Self.googleSources
        )
        let response: DailyRollupResponse = try await post(
            path: "users/me/dataTypes/steps/dataPoints:dailyRollUp",
            body: body,
            accessToken: accessToken
        )
        return try GoogleHealthMapper.steps(from: response, expectedDay: day)
    }

    func sleep(
        at evaluationDate: Date,
        calendar: Calendar,
        accessToken: String
    ) async throws -> MetricState<SleepSession> {
        let lowerDate = evaluationDate.addingTimeInterval(-36 * 60 * 60)
        let formatter = ISO8601DateFormatter()
        let filter = "sleep.interval.end_time >= \"\(formatter.string(from: lowerDate))\""
        let response = try await reconciled(
            path: "users/me/dataTypes/sleep/dataPoints:reconcile",
            queryItems: [
                URLQueryItem(name: "filter", value: filter),
                URLQueryItem(name: "dataSourceFamily", value: Self.googleSources),
                URLQueryItem(name: "pageSize", value: "25")
            ],
            accessToken: accessToken
        )
        guard response.dataPoints.allSatisfy({ $0.sleep != nil }) else {
            throw GoogleHealthClientError.invalidResponse
        }
        return try GoogleHealthMapper.sleep(
            from: response,
            at: evaluationDate,
            calendar: calendar
        )
    }

    func restingHeartRate(
        at evaluationDate: Date,
        calendar: Calendar,
        accessToken: String
    ) async throws -> MetricState<DailyMetricValue> {
        let response = try await recentDailyData(
            dataType: "daily-resting-heart-rate",
            filterName: "daily_resting_heart_rate",
            evaluationDate: evaluationDate,
            calendar: calendar,
            accessToken: accessToken
        )
        guard response.dataPoints.allSatisfy({ $0.dailyRestingHeartRate != nil }) else {
            throw GoogleHealthClientError.invalidResponse
        }
        return try GoogleHealthMapper.restingHeartRate(
            from: response,
            at: evaluationDate,
            calendar: calendar
        )
    }

    func hrv(
        at evaluationDate: Date,
        calendar: Calendar,
        accessToken: String
    ) async throws -> MetricState<DailyMetricValue> {
        let response = try await recentDailyData(
            dataType: "daily-heart-rate-variability",
            filterName: "daily_heart_rate_variability",
            evaluationDate: evaluationDate,
            calendar: calendar,
            accessToken: accessToken
        )
        guard response.dataPoints.allSatisfy({ $0.dailyHeartRateVariability != nil }) else {
            throw GoogleHealthClientError.invalidResponse
        }
        return try GoogleHealthMapper.hrv(
            from: response,
            at: evaluationDate,
            calendar: calendar
        )
    }

    func heartRateToday(at date: Date, calendar: Calendar, accessToken: String,
                        shouldContinue: @MainActor () -> Bool = { true }) async throws -> HeartRateDay {
        let start = calendar.startOfDay(for: date)
        let queryEnd = Date(timeIntervalSince1970: floor(date.timeIntervalSince1970))
        let maximumIntervals = Int(ceil(queryEnd.timeIntervalSince(start) / Double(HeartRateDay.windowSeconds)))
        let formatter = ISO8601DateFormatter()
        var intervals: [HeartRateInterval] = []
        var pageToken: String?
        var seen = Set<String>()
        // At exactly midnight the API's closed-open range would be empty.
        if start < queryEnd {
            repeat {
                try Task.checkCancellation()
                guard await shouldContinue() else { throw CancellationError() }
                let response: HeartRateRollupResponse = try await post(
                    path: "users/me/dataTypes/heart-rate/dataPoints:rollUp",
                    body: HeartRateRollupRequest(
                        range: .init(startTime: formatter.string(from: start), endTime: formatter.string(from: queryEnd)),
                        pageToken: pageToken), accessToken: accessToken)
                intervals += try GoogleHealthMapper.heartRateIntervals(response, start: start, end: queryEnd)
                pageToken = response.nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
                if let pageToken {
                    // Retain pagination protection even when a full day fits in one page.
                    guard seen.insert(pageToken).inserted, seen.count < 100 else {
                        throw GoogleHealthClientError.invalidResponse
                    }
                }
                guard intervals.count <= maximumIntervals else { throw GoogleHealthClientError.invalidResponse }
            } while pageToken != nil
        }
        intervals.sort { $0.start < $1.start }
        for pair in zip(intervals, intervals.dropFirst()) {
            guard pair.0.end <= pair.1.start else { throw GoogleHealthClientError.invalidResponse }
        }
        return HeartRateDay(day: LocalDay(date: date, calendar: calendar),
                            timeZoneIdentifier: calendar.timeZone.identifier, intervals: intervals)
    }

    // App history uses civil date labels and bounded ranges, never one request per day.
    func dailyHistory(metric: MetricKind, start: LocalDay, endExclusive: LocalDay,
                      accessToken: String) async throws -> [LocalDay: Double] {
        guard let lower = start.validatedDate(), let upper = endExclusive.validatedDate(),
              lower < upper, upper.timeIntervalSince(lower) <= 90 * 86400 else {
            throw GoogleHealthClientError.invalidResponse
        }
        var values: [LocalDay: Double] = [:]
        if metric == .steps {
            var seen = Set<LocalDay>()
            var pageToken: String?
            var seenTokens = Set<String>()
            repeat {
                try Task.checkCancellation()
                let response: DailyRollupResponse = try await post(path: "users/me/dataTypes/steps/dataPoints:dailyRollUp",
                    body: DailyRollupRequest(range: CivilRange(start: CivilDateTime(date: start, time: CivilTime()),
                        end: CivilDateTime(date: endExclusive, time: CivilTime())), windowSizeDays: 1,
                        dataSourceFamily: Self.googleSources, pageToken: pageToken), accessToken: accessToken)
                for point in response.rollupDataPoints {
                    let day = point.civilStartTime.date.localDay
                    guard let date = day.validatedDate(), date >= lower, date < upper,
                          seen.insert(day).inserted else { throw GoogleHealthClientError.invalidResponse }
                    if case let .value(reading) = try GoogleHealthMapper.steps(from: response, expectedDay: day) {
                        values[day] = Double(reading.value)
                    }
                }
                pageToken = response.nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
                if let pageToken, !seenTokens.insert(pageToken).inserted || seenTokens.count >= 100 {
                    throw GoogleHealthClientError.invalidResponse
                }
            } while pageToken != nil
            return values
        }
        guard metric == .restingHeartRate || metric == .hrv else { throw GoogleHealthClientError.invalidResponse }
        let name = metric == .hrv ? "daily-heart-rate-variability" : "daily-resting-heart-rate"
        let field = metric == .hrv ? "daily_heart_rate_variability" : "daily_resting_heart_rate"
        let response = try await reconciled(path: "users/me/dataTypes/\(name)/dataPoints:reconcile", queryItems: [
            URLQueryItem(name: "filter", value: "\(field).date >= \"\(start.apiDate)\" AND \(field).date < \"\(endExclusive.apiDate)\""),
            URLQueryItem(name: "dataSourceFamily", value: Self.googleSources)
        ], accessToken: accessToken)
        var seen = Set<LocalDay>()
        for point in response.dataPoints {
            let day: LocalDay
            let value: Double?
            if metric == .hrv {
                guard let item = point.dailyHeartRateVariability else { throw GoogleHealthClientError.invalidResponse }
                day = item.date.localDay; value = item.averageHeartRateVariabilityMilliseconds
            } else {
                guard let item = point.dailyRestingHeartRate else { throw GoogleHealthClientError.invalidResponse }
                day = item.date.localDay
                if let text = item.beatsPerMinute {
                    guard let number = Double(text) else { throw GoogleHealthClientError.invalidResponse }
                    value = number
                } else { value = nil }
            }
            guard let date = day.validatedDate(), date >= lower, date < upper,
                  seen.insert(day).inserted, value.map({ $0.isFinite && $0 >= 0 }) ?? true else {
                throw GoogleHealthClientError.invalidResponse
            }
            values[day] = value
        }
        return values
    }

    func sleepHistory(start: LocalDay, endExclusive: LocalDay,
                      accessToken: String) async throws -> [LocalDay: SleepSession] {
        guard let lower = start.validatedDate(), let upper = endExclusive.validatedDate(), lower < upper else {
            throw GoogleHealthClientError.invalidResponse
        }
        // A civil end-time range attributes sleep to the source's local wake day.
        let filter = "sleep.interval.civil_end_time >= \"\(start.apiDate)T00:00:00\" AND sleep.interval.civil_end_time < \"\(endExclusive.apiDate)T00:00:00\""
        let response = try await reconciled(path: "users/me/dataTypes/sleep/dataPoints:reconcile", queryItems: [
            URLQueryItem(name: "filter", value: filter),
            URLQueryItem(name: "dataSourceFamily", value: Self.googleSources),
            URLQueryItem(name: "pageSize", value: "25")
        ], accessToken: accessToken)
        var latest: [LocalDay: SleepDTO] = [:]
        for point in response.dataPoints {
            guard let sleep = point.sleep else { throw GoogleHealthClientError.invalidResponse }
            guard sleep.metadata?.mainSleep == true, sleep.metadata?.nap != true else { continue }
            let end = try GoogleHealthMapper.zonedInstant(civil: sleep.interval.civilEndTime,
                timestamp: sleep.interval.endTime, offset: sleep.interval.endUtcOffset)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: end.utcOffsetSeconds)!
            let day = LocalDay(date: end.instant, calendar: calendar)
            guard let date = day.validatedDate(), date >= lower, date < upper else { continue }
            if let previous = latest[day], try GoogleHealthMapper.timestamp(previous.interval.endTime) >= end.instant { continue }
            latest[day] = sleep
        }
        var results: [LocalDay: SleepSession] = [:]
        for (day, sleep) in latest {
            guard let text = sleep.summary?.minutesAsleep else { continue }
            guard let minutes = Int(text), minutes >= 0, minutes <= Int.max / 60 else { throw GoogleHealthClientError.invalidResponse }
            let start = try GoogleHealthMapper.zonedInstant(civil: sleep.interval.civilStartTime,
                timestamp: sleep.interval.startTime, offset: sleep.interval.startUtcOffset)
            let end = try GoogleHealthMapper.zonedInstant(civil: sleep.interval.civilEndTime,
                timestamp: sleep.interval.endTime, offset: sleep.interval.endUtcOffset)
            guard start.instant <= end.instant else { throw GoogleHealthClientError.invalidResponse }
            results[day] = SleepSession(minutesAsleep: minutes, start: start, end: end,
                                       stages: try GoogleHealthMapper.sleepStageState(sleep))
        }
        return results
    }

    private func recentDailyData(
        dataType: String,
        filterName: String,
        evaluationDate: Date,
        calendar: Calendar,
        accessToken: String
    ) async throws -> DataPointsResponse {
        guard let lowerDate = calendar.date(byAdding: .day, value: -3, to: evaluationDate),
              let upperDate = calendar.date(byAdding: .day, value: 1, to: evaluationDate) else {
            throw GoogleHealthClientError.invalidResponse
        }
        let lowerDay = LocalDay(date: lowerDate, calendar: calendar)
        let upperDay = LocalDay(date: upperDate, calendar: calendar)
        let filter = "\(filterName).date >= \"\(lowerDay.apiDate)\" AND \(filterName).date < \"\(upperDay.apiDate)\""

        return try await reconciled(
            path: "users/me/dataTypes/\(dataType)/dataPoints:reconcile",
            queryItems: [
                URLQueryItem(name: "filter", value: filter),
                URLQueryItem(name: "dataSourceFamily", value: Self.googleSources)
            ],
            accessToken: accessToken
        )
    }

    private func reconciled(path: String, queryItems: [URLQueryItem], accessToken: String) async throws -> DataPointsResponse {
        var points: [GoogleHealthDataPoint] = []
        var pageToken: String?
        var seen = Set<String>()
        repeat {
            try Task.checkCancellation()
            var query = queryItems
            if let pageToken { query.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            let page: DataPointsResponse = try await get(path: path, queryItems: query, accessToken: accessToken)
            points.append(contentsOf: page.dataPoints)
            pageToken = page.nextPageToken.flatMap { $0.isEmpty ? nil : $0 }
            if let pageToken {
                guard seen.insert(pageToken).inserted, seen.count < 100 else {
                    throw GoogleHealthClientError.invalidResponse
                }
            }
        } while pageToken != nil
        return DataPointsResponse(dataPoints: points)
    }

    private func get<Response: Decodable>(
        path: String,
        queryItems: [URLQueryItem] = [],
        accessToken: String
    ) async throws -> Response {
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        ) else {
            throw GoogleHealthClientError.invalidResponse
        }
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        guard let url = components.url else { throw GoogleHealthClientError.invalidResponse }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await perform(request)
    }

    private func post<Body: Encodable, Response: Decodable>(
        path: String,
        body: Body,
        accessToken: String
    ) async throws -> Response {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return try await perform(request)
    }

    private func perform<Response: Decodable>(_ request: URLRequest) async throws -> Response {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if GoogleHealthClientError.isOffline(error) {
                throw GoogleHealthClientError.offline
            }
            throw GoogleHealthClientError.requestFailed
        }
        try Task.checkCancellation()

        guard let httpResponse = response as? HTTPURLResponse else {
            throw GoogleHealthClientError.invalidResponse
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            if httpResponse.statusCode == 429 || (500...599).contains(httpResponse.statusCode) {
                throw GoogleHealthClientError.retryable(retryAfter: httpResponse.statusCode == 429 ? max(30, HTTPRetryDelay.parse(httpResponse.value(forHTTPHeaderField: "Retry-After")) ?? 30) : HTTPRetryDelay.parse(httpResponse.value(forHTTPHeaderField: "Retry-After")))
            }
            throw mapHTTPError(statusCode: httpResponse.statusCode, data: data)
        }
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw GoogleHealthClientError.invalidResponse
        }
    }

    private func mapHTTPError(statusCode: Int, data: Data) -> GoogleHealthClientError {
        let payload = try? JSONDecoder().decode(GoogleAPIErrorEnvelope.self, from: data)
        let reasons = Set(payload?.error.details?.filter {
            $0.type == "type.googleapis.com/google.rpc.ErrorInfo"
        }.compactMap(\.reason) ?? [])
        if reasons.contains("ACCOUNT_NOT_LINKED") { return .accountNotLinked }
        if reasons.contains("MISSING_OAUTH_SCOPE") { return .missingOAuthScope }
        if statusCode == 401 { return .authenticationRequired }
        return .requestFailed
    }
}

enum GoogleHealthMapper {
    static func heartRateIntervals(_ response: HeartRateRollupResponse, start: Date,
                                   end: Date) throws -> [HeartRateInterval] {
        let formatter = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return try response.rollupDataPoints.compactMap { point in
            guard let lower = fractional.date(from: point.startTime) ?? formatter.date(from: point.startTime),
                  let upper = fractional.date(from: point.endTime) ?? formatter.date(from: point.endTime),
                  lower >= start, upper <= end, lower < upper,
                  upper.timeIntervalSince(lower) <= Double(HeartRateDay.windowSeconds) + 0.001 else {
                throw GoogleHealthClientError.invalidResponse
            }
            // The API omits the value in buckets without measurements.
            guard let value = point.heartRate else { return nil }
            guard let average = value.beatsPerMinuteAvg, let minimum = value.beatsPerMinuteMin,
                  let maximum = value.beatsPerMinuteMax,
                  average.isFinite, minimum.isFinite, maximum.isFinite,
                  Int(exactly: maximum.rounded()) != nil,
                  minimum > 0, minimum <= average, average <= maximum else {
                throw GoogleHealthClientError.invalidResponse
            }
            return HeartRateInterval(start: lower, end: upper, average: average,
                                     minimum: minimum, maximum: maximum)
        }
    }

    static func steps(
        from response: DailyRollupResponse,
        expectedDay: LocalDay
    ) throws -> MetricState<DailyMetricValue> {
        let points = response.rollupDataPoints.filter { $0.civilStartTime.date.localDay == expectedDay }
        guard points.count <= 1 else { throw GoogleHealthClientError.invalidResponse }
        guard let point = points.first else { return .noData }
        guard point.civilStartTime.isMidnight,
              let start = expectedDay.validatedDate(),
              let end = point.civilEndTime.date.localDay.validatedDate() else {
            throw GoogleHealthClientError.invalidResponse
        }
        // Google's documented daily bucket ends at 23:59:59 on the same civil day.
        // Also accept the equivalent exclusive next-midnight boundary, never a partial day.
        let endTime = point.civilEndTime.time
        let sameDayEnd = end == start && endTime?.hours == 23 && endTime?.minutes == 59
            && endTime?.seconds == 59 && (endTime?.nanos ?? 0) == 0
        let nextMidnight = end.timeIntervalSince(start) == 86_400 && point.civilEndTime.isMidnight
        guard sameDayEnd || nextMidnight else { throw GoogleHealthClientError.invalidResponse }
        // An empty rollup bucket has no value; an explicitly supplied zero remains data.
        guard let text = point.steps?.countSum else { return .noData }
        guard let count = Int(text), count >= 0 else {
            throw GoogleHealthClientError.invalidResponse
        }
        return .value(DailyMetricValue(value: count, sourceDay: expectedDay))
    }

    static func sleep(
        from response: DataPointsResponse,
        at evaluationDate: Date,
        calendar: Calendar
    ) throws -> MetricState<SleepSession> {
        var candidates: [(end: Date, sleep: SleepDTO)] = []
        for point in response.dataPoints {
            guard let sleep = point.sleep, sleep.metadata?.mainSleep == true,
                  sleep.metadata?.nap != true else { continue }
            let end = try timestamp(sleep.interval.endTime)
            let age = evaluationDate.timeIntervalSince(end)
            if (0...(36 * 60 * 60)).contains(age) { candidates.append((end, sleep)) }
        }
        guard let latest = candidates.max(by: { $0.end < $1.end }) else { return .noData }
        let sleep = latest.sleep
        // A still-processing session may not yet have a headline. Never use an older session instead.
        guard let text = sleep.summary?.minutesAsleep else { return .noData }
        guard let minutes = Int(text), minutes >= 0, minutes <= Int.max / 60 else {
            throw GoogleHealthClientError.invalidResponse
        }
        let start = try zonedInstant(civil: sleep.interval.civilStartTime,
                                    timestamp: sleep.interval.startTime, offset: sleep.interval.startUtcOffset)
        let end = try zonedInstant(civil: sleep.interval.civilEndTime,
                                  timestamp: sleep.interval.endTime, offset: sleep.interval.endUtcOffset)
        guard try timestamp(sleep.interval.startTime) <= latest.end else {
            throw GoogleHealthClientError.invalidResponse
        }
        return .value(SleepSession(minutesAsleep: minutes, start: start, end: end,
                                   stages: try sleepStageState(sleep)))
    }

    static func restingHeartRate(
        from response: DataPointsResponse,
        at evaluationDate: Date,
        calendar: Calendar
    ) throws -> MetricState<DailyMetricValue> {
        let values = try response.dataPoints.compactMap { point -> DailyMetricValue? in
            guard let value = point.dailyRestingHeartRate, let text = value.beatsPerMinute else { return nil }
            guard let bpm = Int(text), bpm >= 0,
                  value.date.localDay.validatedDate() != nil else {
                throw GoogleHealthClientError.invalidResponse
            }
            return DailyMetricValue(value: bpm, sourceDay: value.date.localDay)
        }
        return recent(values, at: evaluationDate, calendar: calendar)
    }

    static func hrv(
        from response: DataPointsResponse,
        at evaluationDate: Date,
        calendar: Calendar
    ) throws -> MetricState<DailyMetricValue> {
        let values = try response.dataPoints.compactMap { point -> DailyMetricValue? in
            guard let value = point.dailyHeartRateVariability else { return nil }
            guard value.date.localDay.validatedDate() != nil else { throw GoogleHealthClientError.invalidResponse }
            guard let average = value.averageHeartRateVariabilityMilliseconds else { return nil }
            guard average.isFinite, average >= 0, let integer = Int(exactly: average.rounded()) else {
                throw GoogleHealthClientError.invalidResponse
            }
            return DailyMetricValue(
                value: integer,
                sourceDay: value.date.localDay
            )
        }
        return recent(values, at: evaluationDate, calendar: calendar)
    }

    private static func recent(
        _ values: [DailyMetricValue],
        at evaluationDate: Date,
        calendar: Calendar
    ) -> MetricState<DailyMetricValue> {
        let evaluationDay = LocalDay(date: evaluationDate, calendar: calendar)
        let valid = values.filter { value in
            guard let sourceDate = value.sourceDay.date(in: calendar),
                  let evaluationDayDate = evaluationDay.date(in: calendar),
                  let age = calendar.dateComponents(
                    [.day],
                    from: sourceDate,
                    to: evaluationDayDate
                  ).day else {
                return false
            }
            return (0...3).contains(age)
        }
        guard let latest = valid.max(by: { lhs, rhs in
            (lhs.sourceDay.date(in: calendar) ?? .distantPast)
                < (rhs.sourceDay.date(in: calendar) ?? .distantPast)
        }) else {
            return .noData
        }
        return .value(latest)
    }

    static func sleepStageState(_ sleep: SleepDTO) throws -> SleepStageState {
        if let status = sleep.metadata?.stagesStatus,
           status != "SUCCEEDED", status != "STAGES_STATE_UNSPECIFIED" { return .unavailable }
        if sleep.metadata?.processed == false { return .processing }
        guard sleep.type == "STAGES",
              sleep.metadata?.stagesStatus == "SUCCEEDED" else {
            return .unavailable
        }

        var durations: [String: Int] = [:]
        var seen = Set<String>()
        for stage in sleep.summary?.stagesSummary ?? [] {
            guard seen.insert(stage.type).inserted else { throw GoogleHealthClientError.invalidResponse }
            guard let text = stage.minutes else { continue }
            guard let minutes = Int(text), minutes >= 0, minutes <= Int.max / 4 else {
                throw GoogleHealthClientError.invalidResponse
            }
            durations[stage.type] = minutes
        }
        guard ["AWAKE", "LIGHT", "REM", "DEEP"].contains(where: { durations[$0] != nil }) else { return .unavailable }
        return .available(SleepStages(
            awakeMinutes: durations["AWAKE"],
            lightMinutes: durations["LIGHT"],
            remMinutes: durations["REM"],
            deepMinutes: durations["DEEP"]
        ))
    }

    static func zonedInstant(
        civil: CivilDateTime?,
        timestamp: String,
        offset: String
    ) throws -> ZonedInstant {
        guard let offsetSeconds = durationSeconds(offset), (-64_800...64_800).contains(offsetSeconds) else {
            throw GoogleHealthClientError.invalidResponse
        }

        let instant: Date
        if let civil {
            guard let timeZone = TimeZone(secondsFromGMT: offsetSeconds) else {
                throw GoogleHealthClientError.invalidResponse
            }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            var components = DateComponents()
            components.year = civil.date.year
            components.month = civil.date.month
            components.day = civil.date.day
            components.hour = civil.time?.hours ?? 0
            components.minute = civil.time?.minutes ?? 0
            components.second = civil.time?.seconds ?? 0
            guard civil.date.localDay.validatedDate() != nil,
                  (0...23).contains(components.hour ?? -1),
                  (0...59).contains(components.minute ?? -1),
                  (0...59).contains(components.second ?? -1),
                  let parsed = calendar.date(from: components) else {
                throw GoogleHealthClientError.invalidResponse
            }
            instant = parsed
        } else {
            instant = try self.timestamp(timestamp)
        }
        return ZonedInstant(instant: instant, utcOffsetSeconds: offsetSeconds)
    }

    static func timestamp(_ value: String) throws -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value) else {
            throw GoogleHealthClientError.invalidResponse
        }
        return date
    }

    private static func durationSeconds(_ value: String) -> Int? {
        guard value.hasSuffix("s"),
              let seconds = Double(value.dropLast()),
              seconds.isFinite else {
            return nil
        }
        return Int(exactly: seconds)
    }
}

struct IdentityResponse: Decodable {
    let healthUserId: String
}

struct GoogleAPIErrorEnvelope: Decodable {
    struct APIError: Decodable {
        let details: [Detail]?
    }

    struct Detail: Decodable {
        let reason: String?
        let type: String?
        let domain: String?
        enum CodingKeys: String, CodingKey { case reason, domain; case type = "@type" }
    }

    let error: APIError
}

struct DataPointsResponse: Decodable {
    let dataPoints: [GoogleHealthDataPoint]
    let nextPageToken: String?

    enum CodingKeys: String, CodingKey { case dataPoints, nextPageToken }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        dataPoints = try values.decodeIfPresent([GoogleHealthDataPoint].self, forKey: .dataPoints) ?? []
        nextPageToken = try values.decodeIfPresent(String.self, forKey: .nextPageToken)
    }

    init(dataPoints: [GoogleHealthDataPoint], nextPageToken: String? = nil) {
        self.dataPoints = dataPoints
        self.nextPageToken = nextPageToken
    }
}

struct GoogleHealthDataPoint: Decodable {
    let sleep: SleepDTO?
    let dailyRestingHeartRate: DailyRestingHeartRateDTO?
    let dailyHeartRateVariability: DailyHeartRateVariabilityDTO?
}

struct SleepDTO: Decodable {
    struct Interval: Decodable {
        let startTime: String
        let startUtcOffset: String
        let endTime: String
        let endUtcOffset: String
        let civilStartTime: CivilDateTime?
        let civilEndTime: CivilDateTime?
    }

    struct Metadata: Decodable {
        let stagesStatus: String?
        let processed: Bool?
        let nap: Bool?
        let mainSleep: Bool?
    }

    struct Summary: Decodable {
        let stagesSummary: [StageSummary]?
        let minutesAsleep: String?
    }

    struct StageSummary: Decodable {
        let type: String
        let minutes: String?
    }

    let interval: Interval
    let type: String?
    let metadata: Metadata?
    let summary: Summary?
}

struct DailyRestingHeartRateDTO: Decodable {
    let date: GoogleDate
    let beatsPerMinute: String?
}

struct DailyHeartRateVariabilityDTO: Decodable {
    let date: GoogleDate
    let averageHeartRateVariabilityMilliseconds: Double?
}

struct DailyRollupResponse: Decodable {
    struct Point: Decodable {
        struct Steps: Decodable {
            let countSum: String?
        }

        let civilStartTime: CivilDateTime
        let civilEndTime: CivilDateTime
        let steps: Steps?
    }

    let rollupDataPoints: [Point]
    let nextPageToken: String?

    enum CodingKeys: String, CodingKey { case rollupDataPoints, nextPageToken }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        rollupDataPoints = try values.decodeIfPresent([Point].self, forKey: .rollupDataPoints) ?? []
        nextPageToken = try values.decodeIfPresent(String.self, forKey: .nextPageToken)
    }
}

struct HeartRateRollupRequest: Encodable {
    struct Range: Encodable {
        let startTime: String
        let endTime: String
    }
    let range: Range
    let windowSize = "\(HeartRateDay.windowSeconds)s"
    let pageSize = 4000
    let pageToken: String?
    let dataSourceFamily = GoogleHealthClient.googleSources
}

struct HeartRateRollupResponse: Decodable {
    struct Point: Decodable {
        struct Value: Decodable {
            let beatsPerMinuteAvg: Double?
            let beatsPerMinuteMin: Double?
            let beatsPerMinuteMax: Double?
        }
        let startTime: String
        let endTime: String
        let heartRate: Value?
    }
    let rollupDataPoints: [Point]
    let nextPageToken: String?

    enum CodingKeys: String, CodingKey { case rollupDataPoints, nextPageToken }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        rollupDataPoints = try values.decodeIfPresent([Point].self, forKey: .rollupDataPoints) ?? []
        nextPageToken = try values.decodeIfPresent(String.self, forKey: .nextPageToken)
    }
}

struct DailyRollupRequest: Encodable {
    let range: CivilRange
    let windowSizeDays: Int
    let dataSourceFamily: String
    var pageToken: String? = nil
}

struct CivilRange: Codable {
    let start: CivilDateTime
    let end: CivilDateTime
}

struct CivilDateTime: Codable {
    let date: GoogleDate
    let time: CivilTime?

    var isMidnight: Bool {
        (time?.hours ?? 0) == 0 && (time?.minutes ?? 0) == 0 && (time?.seconds ?? 0) == 0 && (time?.nanos ?? 0) == 0
    }

    init(date: LocalDay, time: CivilTime?) {
        self.date = GoogleDate(year: date.year, month: date.month, day: date.day)
        self.time = time
    }
}

struct CivilTime: Codable {
    let hours: Int?
    let minutes: Int?
    let seconds: Int?
    let nanos: Int?

    init(hours: Int? = nil, minutes: Int? = nil, seconds: Int? = nil, nanos: Int? = nil) {
        self.hours = hours
        self.minutes = minutes
        self.seconds = seconds
        self.nanos = nanos
    }
}

struct GoogleDate: Codable {
    let year: Int
    let month: Int
    let day: Int

    var localDay: LocalDay { LocalDay(year: year, month: month, day: day) }
}

private extension LocalDay {
    var apiDate: String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }
}

private extension LocalDay {
    func validatedDate() -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day),
              let date = date(in: calendar), LocalDay(date: date, calendar: calendar) == self else { return nil }
        return date
    }
}
