//
//  WeatherWidget.swift
//  boringNotch
//
//  Weather widget powered by Open-Meteo (no API key). Default city: Волжский.
//

import AppKit
import Defaults
import Foundation
import SwiftUI

// MARK: - Models

struct WeatherCity: Codable, Equatable, Hashable, Defaults.Serializable, Sendable {
    var name: String
    var admin1: String?
    var country: String?
    var latitude: Double
    var longitude: Double
    var timezone: String?

    static let volzhsky = WeatherCity(
        name: "Волжский",
        admin1: "Волгоградская область",
        country: "Россия",
        latitude: 48.78583,
        longitude: 44.77973,
        timezone: "Europe/Volgograd"
    )

    var subtitle: String {
        [admin1, country]
            .compactMap { value -> String? in
                guard let value, !value.isEmpty, value != name else { return nil }
                return value
            }
            .joined(separator: ", ")
    }
}

struct CurrentWeather: Codable, Equatable, Sendable {
    let time: String
    let temperature: Double
    let apparentTemperature: Double
    let humidity: Int
    let isDay: Bool
    let precipitation: Double
    let weatherCode: Int
    let windSpeed: Double
    let windDirection: Double
    let pressure: Double?
}

struct DailyWeather: Codable, Equatable, Sendable, Identifiable {
    let date: String
    let weatherCode: Int
    let maxTemp: Double
    let minTemp: Double
    let precipitationProbability: Int?

    var id: String { date }
}

struct WeatherSnapshot: Codable, Equatable, Sendable {
    let city: WeatherCity
    let fetchedAt: Date
    let current: CurrentWeather
    let daily: [DailyWeather]
}

// MARK: - Open-Meteo DTOs

private struct GeocodingResponse: Decodable {
    let results: [GeocodingResult]?
}

private struct GeocodingResult: Decodable {
    let name: String
    let latitude: Double
    let longitude: Double
    let country: String?
    let admin1: String?
    let timezone: String?
}

private struct ForecastAPIResponse: Decodable {
    struct Current: Decodable {
        let time: String
        let temperature_2m: Double
        let relative_humidity_2m: Int
        let apparent_temperature: Double
        let is_day: Int
        let precipitation: Double
        let weather_code: Int
        let wind_speed_10m: Double
        let wind_direction_10m: Double
        let pressure_msl: Double?
    }

    struct Daily: Decodable {
        let time: [String]
        let weather_code: [Int]
        let temperature_2m_max: [Double]
        let temperature_2m_min: [Double]
        let precipitation_probability_max: [Int?]?
    }

    let current: Current
    let daily: Daily
}

// MARK: - WMO helpers

enum WeatherSymbols {
    static func description(for code: Int) -> String {
        switch code {
        case 0: return "Ясно"
        case 1: return "Малооблачно"
        case 2: return "Переменная облачность"
        case 3: return "Пасмурно"
        case 45, 48: return "Туман"
        case 51, 53, 55: return "Морось"
        case 56, 57: return "Ледяная морось"
        case 61: return "Небольшой дождь"
        case 63: return "Дождь"
        case 65: return "Сильный дождь"
        case 66, 67: return "Ледяной дождь"
        case 71: return "Небольшой снег"
        case 73: return "Снег"
        case 75: return "Сильный снег"
        case 77: return "Снежная крупа"
        case 80: return "Небольшой ливень"
        case 81: return "Ливень"
        case 82: return "Сильный ливень"
        case 85, 86: return "Снегопад"
        case 95: return "Гроза"
        case 96, 99: return "Гроза с градом"
        default: return "Погода"
        }
    }

    static func symbol(for code: Int, isDay: Bool) -> String {
        let day = isDay
        switch code {
        case 0: return day ? "sun.max.fill" : "moon.stars.fill"
        case 1: return day ? "cloud.sun.fill" : "cloud.moon.fill"
        case 2: return day ? "cloud.sun.fill" : "cloud.moon.fill"
        case 3: return "cloud.fill"
        case 45, 48: return "cloud.fog.fill"
        case 51, 53, 55, 56, 57: return "cloud.drizzle.fill"
        case 61, 63, 65, 66, 67: return "cloud.rain.fill"
        case 71, 73, 75, 77, 85, 86: return "cloud.snow.fill"
        case 80, 81, 82: return "cloud.heavyrain.fill"
        case 95, 96, 99: return "cloud.bolt.rain.fill"
        default: return "cloud.fill"
        }
    }

    static func compass(for degrees: Double) -> String {
        let directions = ["С", "СВ", "В", "ЮВ", "Ю", "ЮЗ", "З", "СЗ"]
        let normalized = ((degrees.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
        let index = Int(((normalized + 22.5) / 45).rounded()) % 8
        return directions[index]
    }
}

private func formatTemp(_ value: Double) -> String {
    let rounded = Int(value.rounded())
    return "\(rounded < 0 ? "−" : "")\(abs(rounded))°"
}

// MARK: - Service

@MainActor
final class WeatherService: ObservableObject {
    static let shared = WeatherService()

    @Published private(set) var city: WeatherCity
    @Published private(set) var snapshot: WeatherSnapshot?
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?

    private var refreshTimer: Timer?
    private var started = false

    private init() {
        city = Defaults[.weatherCity]
        loadCache()
    }

    func start() {
        guard !started else { return }
        started = true
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                await self.refresh(force: false)
            }
        }
        Task { @MainActor in
            await self.refresh(force: false)
        }
    }

    func selectCity(_ newCity: WeatherCity) {
        guard newCity != city else { return }
        Defaults[.weatherCity] = newCity
        city = newCity
        snapshot = nil
        errorMessage = nil
        Task { @MainActor in
            await self.refresh(force: true)
        }
    }

    func refresh(force: Bool = false) async {
        if isLoading { return }
        if !force,
           let snapshot,
           snapshot.city == city,
           Date().timeIntervalSince(snapshot.fetchedAt) < 600,
           errorMessage == nil {
            return
        }
        isLoading = true
        defer { isLoading = false }

        do {
            let newSnapshot = try await fetchForecast(for: city)
            guard city == newSnapshot.city else { return }
            snapshot = newSnapshot
            errorMessage = nil
            saveCache()
        } catch {
            if let snapshot, snapshot.city == city {
                errorMessage = "Не удалось обновить погоду"
            } else {
                snapshot = nil
                errorMessage = "Не удалось загрузить погоду"
            }
        }
    }

    func searchCities(query: String) async throws -> [WeatherCity] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var components = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")
        components?.queryItems = [
            URLQueryItem(name: "name", value: trimmed),
            URLQueryItem(name: "count", value: "8"),
            URLQueryItem(name: "language", value: "ru"),
            URLQueryItem(name: "format", value: "json")
        ]
        guard let url = components?.url else { return [] }
        let data = try await fetchData(from: url, timeout: 8)
        let response = try JSONDecoder().decode(GeocodingResponse.self, from: data)
        return (response.results ?? []).map { result in
            WeatherCity(
                name: result.name,
                admin1: result.admin1,
                country: result.country,
                latitude: result.latitude,
                longitude: result.longitude,
                timezone: result.timezone
            )
        }
    }

    private func fetchForecast(for city: WeatherCity) async throws -> WeatherSnapshot {
        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")
        components?.queryItems = [
            URLQueryItem(name: "latitude", value: String(format: "%.5f", city.latitude)),
            URLQueryItem(name: "longitude", value: String(format: "%.5f", city.longitude)),
            URLQueryItem(
                name: "current",
                value: "temperature_2m,relative_humidity_2m,apparent_temperature,is_day,precipitation,weather_code,wind_speed_10m,wind_direction_10m,pressure_msl"
            ),
            URLQueryItem(
                name: "daily",
                value: "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max"
            ),
            URLQueryItem(name: "timezone", value: city.timezone ?? "auto"),
            URLQueryItem(name: "forecast_days", value: "4"),
            URLQueryItem(name: "wind_speed_unit", value: "ms")
        ]
        guard let url = components?.url else { throw URLError(.badURL) }
        let data = try await fetchData(from: url, timeout: 12)
        let response = try JSONDecoder().decode(ForecastAPIResponse.self, from: data)

        let current = CurrentWeather(
            time: response.current.time,
            temperature: response.current.temperature_2m,
            apparentTemperature: response.current.apparent_temperature,
            humidity: response.current.relative_humidity_2m,
            isDay: response.current.is_day == 1,
            precipitation: response.current.precipitation,
            weatherCode: response.current.weather_code,
            windSpeed: response.current.wind_speed_10m,
            windDirection: response.current.wind_direction_10m,
            pressure: response.current.pressure_msl
        )

        let precipitation = response.daily.precipitation_probability_max
        var daily: [DailyWeather] = []
        let count = min(
            response.daily.time.count,
            response.daily.weather_code.count,
            response.daily.temperature_2m_max.count,
            response.daily.temperature_2m_min.count
        )
        for index in 0..<max(0, count) {
            let probability: Int?
            if let precipitation, index < precipitation.count {
                probability = precipitation[index]
            } else {
                probability = nil
            }
            daily.append(
                DailyWeather(
                    date: response.daily.time[index],
                    weatherCode: response.daily.weather_code[index],
                    maxTemp: response.daily.temperature_2m_max[index],
                    minTemp: response.daily.temperature_2m_min[index],
                    precipitationProbability: probability
                )
            )
        }

        return WeatherSnapshot(city: city, fetchedAt: Date(), current: current, daily: daily)
    }

    private func fetchData(from url: URL, timeout: TimeInterval) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("boringnotch-weather/1.0", forHTTPHeaderField: "User-Agent")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 2
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private func loadCache() {
        guard let data = try? Data(contentsOf: BridgePaths.weatherCacheFile) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let cached = try? decoder.decode(WeatherSnapshot.self, from: data) else { return }
        if cached.city == city {
            snapshot = cached
        }
    }

    private func saveCache() {
        guard let snapshot else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else { return }
        try? data.write(to: BridgePaths.weatherCacheFile, options: .atomic)
    }
}

// MARK: - City picker panel

@MainActor
final class WeatherCityPicker: ObservableObject {
    static let shared = WeatherCityPicker()

    @Published var query = ""
    @Published var results: [WeatherCity] = []
    @Published var isSearching = false
    @Published var errorMessage: String?

    private var panel: NSPanel?
    private var searchTask: Task<Void, Never>?

    private init() {}

    func present() {
        if let panel {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        query = ""
        results = []
        isSearching = false
        errorMessage = nil

        let panel = WeatherCityPickerPanel(
            contentRect: NSRect(x: 0, y: 0, width: 380, height: 360),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .mainMenu + 12
        panel.collectionBehavior = [.fullScreenAuxiliary, .canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = NSHostingView(rootView: WeatherCitySearchView(picker: self))

        let screen = NSScreen.screen(withUUID: BoringViewCoordinator.shared.selectedScreenUUID) ?? NSScreen.main ?? NSScreen.screens.first
        if let screen {
            let frame = screen.frame
            let topInset = max(0, frame.maxY - screen.visibleFrame.maxY)
            let x = frame.midX - panel.frame.width / 2
            let y = frame.maxY - topInset - panel.frame.height - 8
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }

        self.panel = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        searchTask?.cancel()
        panel?.orderOut(nil)
        panel = nil
    }

    func select(_ city: WeatherCity) {
        WeatherService.shared.selectCity(city)
        close()
    }

    func scheduleSearch(_ text: String) {
        searchTask?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            results = []
            errorMessage = nil
            isSearching = false
            return
        }
        searchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self else { return }
            self.isSearching = true
            self.errorMessage = nil
            do {
                let cities = try await WeatherService.shared.searchCities(query: trimmed)
                guard !Task.isCancelled else { return }
                if self.query.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed {
                    self.results = cities
                    if cities.isEmpty {
                        self.errorMessage = "Ничего не найдено"
                    }
                }
            } catch {
                if !Task.isCancelled {
                    self.results = []
                    self.errorMessage = "Ошибка поиска. Проверьте сеть."
                }
            }
            self.isSearching = false
        }
    }
}

private final class WeatherCityPickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private struct WeatherCitySearchView: View {
    @ObservedObject var picker: WeatherCityPicker
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Выбор города")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    picker.close()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.6))
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("Закрыть")
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.gray)
                TextField("Поиск города…", text: $picker.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .rounded))
                    .foregroundStyle(.white)
                    .focused($searchFocused)
                    .onChange(of: picker.query) { _, newValue in
                        picker.scheduleSearch(newValue)
                    }
                    .onSubmit {
                        picker.scheduleSearch(picker.query)
                    }
                if picker.isSearching {
                    ProgressView()
                        .controlSize(.mini)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.08)))

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if picker.query.trimmingCharacters(in: .whitespacesAndNewlines).count < 2 {
                        Text("Введите название города (минимум 2 символа)")
                            .font(.system(size: 11, design: .rounded))
                            .foregroundStyle(.gray)
                            .padding(.top, 8)
                    } else if let error = picker.errorMessage, !picker.isSearching {
                        Text(error)
                            .font(.system(size: 11, design: .rounded))
                            .foregroundStyle(.gray)
                            .padding(.top, 8)
                    } else {
                        ForEach(picker.results, id: \.self) { city in
                            Button {
                                picker.select(city)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "mappin.circle.fill")
                                        .font(.system(size: 13))
                                        .foregroundStyle(.orange.opacity(0.9))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(city.name)
                                            .font(.system(size: 12, weight: .medium, design: .rounded))
                                            .foregroundStyle(.white.opacity(0.92))
                                        if !city.subtitle.isEmpty {
                                            Text(city.subtitle)
                                                .font(.system(size: 10, design: .rounded))
                                                .foregroundStyle(.gray)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white.opacity(0.06)))
                                .contentShape(RoundedRectangle(cornerRadius: 9))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
        .padding(14)
        .frame(width: 380, height: 360)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(red: 0.075, green: 0.08, blue: 0.095))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
        .onExitCommand {
            picker.close()
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                searchFocused = true
            }
        }
    }
}

// MARK: - Provider & views

@MainActor
final class WeatherWidgetProvider: NotchWidgetProvider {
    let descriptor = NotchWidgetDescriptor(
        id: "weather",
        title: "Weather",
        icon: "cloud.sun.fill",
        slots: [.expanded],
        defaultEnabled: true
    )

    func makeCompactView() -> AnyView {
        AnyView(EmptyView())
    }

    func makeExpandedView() -> AnyView {
        AnyView(WeatherExpandedView())
    }
}

struct WeatherCompactLiveActivity: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var service = WeatherService.shared
    @Default(.weatherCompactValue) private var compactValue

    var body: some View {
        let wingHeight = max(0, vm.effectiveClosedNotchHeight - 12)
        let wingWidth: CGFloat = 36
        let snapshot = service.snapshot
        let current = snapshot?.current
        let symbol: String = {
            guard let current else { return "cloud.sun.fill" }
            return WeatherSymbols.symbol(for: current.weatherCode, isDay: current.isDay)
        }()
        let valueText: String = {
            guard let current else { return "…" }
            switch compactValue {
            case .temperature:
                return formatTemp(current.temperature)
            case .feelsLike:
                return formatTemp(current.apparentTemperature)
            case .wind:
                return "\(Int(current.windSpeed.rounded())) м/с"
            }
        }()

        HStack(spacing: 0) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.white.opacity(0.94))
                .frame(width: wingWidth, height: wingHeight, alignment: .center)

            Rectangle()
                .fill(.black)
                .frame(width: max(0, vm.closedNotchSize.width - 6))

            Text(valueText)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.92))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .frame(width: wingWidth, height: wingHeight, alignment: .center)
        }
        .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
    }
}

struct WeatherExpandedView: View {
    @ObservedObject private var service = WeatherService.shared

    private static let isoDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    private static let weekdayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "EEE"
        return formatter
    }()

    var body: some View {
        Group {
            if let snapshot = service.snapshot {
                content(snapshot)
            } else if service.isLoading {
                loadingView
            } else {
                errorView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 2)
        .task {
            WeatherService.shared.start()
            await service.refresh(force: false)
        }
    }

    private func content(_ snapshot: WeatherSnapshot) -> some View {
        let current = snapshot.current
        return VStack(alignment: .leading, spacing: 6) {
            header(snapshot)
            HStack(alignment: .center, spacing: 16) {
                currentBlock(current)
                metricsBlock(current)
                Spacer(minLength: 6)
                dailyBlock(snapshot.daily)
            }
        }
    }

    private func header(_ snapshot: WeatherSnapshot) -> some View {
        HStack(spacing: 6) {
            Button {
                WeatherCityPicker.shared.present()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "location.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.gray)
                    Text(snapshot.city.name)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(.gray)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Выбрать город")

            if !snapshot.city.subtitle.isEmpty {
                Text(snapshot.city.subtitle)
                    .font(.system(size: 9, design: .rounded))
                    .foregroundStyle(.gray)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if service.isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.7)
            }
            if service.errorMessage != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.orange)
                    .help(service.errorMessage ?? "")
            }
            Text("обновлено \(updatedTime(snapshot.current.time))")
                .font(.system(size: 9, design: .rounded))
                .foregroundStyle(.gray)
                .monospacedDigit()
            Button {
                Task { await service.refresh(force: true) }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.gray)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Обновить")
        }
    }

    private func currentBlock(_ current: CurrentWeather) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: WeatherSymbols.symbol(for: current.weatherCode, isDay: current.isDay))
                .font(.system(size: 36, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.white.opacity(0.92))
                .frame(width: 46)
            VStack(alignment: .leading, spacing: 0) {
                Text(formatTemp(current.temperature))
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .monospacedDigit()
                Text(WeatherSymbols.description(for: current.weatherCode))
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                Text("Ощущается \(formatTemp(current.apparentTemperature))")
                    .font(.system(size: 9, design: .rounded))
                    .foregroundStyle(.gray)
                    .lineLimit(1)
            }
        }
    }

    private func metricsBlock(_ current: CurrentWeather) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            metricRow(
                symbol: "wind",
                title: "Ветер",
                value: "\(Int(current.windSpeed.rounded())) м/с \(WeatherSymbols.compass(for: current.windDirection))"
            )
            metricRow(symbol: "humidity.fill", title: "Влажность", value: "\(current.humidity)%")
            metricRow(
                symbol: "drop.fill",
                title: "Осадки",
                value: String(format: "%.1f мм", current.precipitation)
            )
            if let pressure = current.pressure {
                metricRow(
                    symbol: "gauge.with.dots.needle.50percent",
                    title: "Давление",
                    value: "\(Int(pressure.rounded())) гПа"
                )
            }
        }
    }

    private func metricRow(symbol: String, title: String, value: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.gray)
                .frame(width: 11)
            Text(title)
                .font(.system(size: 9, design: .rounded))
                .foregroundStyle(.gray)
            Text(value)
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.88))
                .lineLimit(1)
        }
    }

    private func dailyBlock(_ daily: [DailyWeather]) -> some View {
        HStack(spacing: 8) {
            ForEach(Array(daily.prefix(4).enumerated()), id: \.element.id) { index, day in
                VStack(spacing: 2) {
                    Text(dayLabel(day.date, index: index))
                        .font(.system(size: 9, weight: .medium, design: .rounded))
                        .foregroundStyle(.gray)
                    Image(systemName: WeatherSymbols.symbol(for: day.weatherCode, isDay: true))
                        .font(.system(size: 15, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.white.opacity(0.88))
                        .frame(height: 18)
                    Text(formatTemp(day.maxTemp))
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.92))
                    Text(formatTemp(day.minTemp))
                        .font(.system(size: 9, design: .rounded))
                        .foregroundStyle(.gray)
                    if let probability = day.precipitationProbability, probability > 0 {
                        Text("\(probability)%")
                            .font(.system(size: 8, weight: .medium, design: .rounded))
                            .foregroundStyle(Color.cyan.opacity(0.85))
                    } else {
                        Text(" ")
                            .font(.system(size: 8))
                    }
                }
                .frame(width: 40)
                .monospacedDigit()
            }
        }
    }

    private var loadingView: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("Загрузка погоды…")
                .font(.system(size: 11, design: .rounded))
                .foregroundStyle(.white.opacity(0.75))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var errorView: some View {
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "cloud.slash.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.orange)
                Text(service.errorMessage ?? "Не удалось загрузить погоду")
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.85))
            }
            HStack(spacing: 8) {
                Button("Выбрать город") {
                    WeatherCityPicker.shared.present()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(Color.accentColor)
                Button("Повторить") {
                    Task { await service.refresh(force: true) }
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(Color.accentColor)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func updatedTime(_ iso: String) -> String {
        guard let separator = iso.firstIndex(of: "T") else { return iso }
        let time = iso[iso.index(after: separator)...]
        return String(time.prefix(5))
    }

    private func dayLabel(_ dateString: String, index: Int) -> String {
        if index == 0 { return "Сегодня" }
        guard let date = Self.isoDayFormatter.date(from: dateString) else { return dateString }
        let raw = Self.weekdayFormatter.string(from: date)
        guard let first = raw.first else { return raw }
        return first.uppercased() + raw.dropFirst()
    }
}
