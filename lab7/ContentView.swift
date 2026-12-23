import SwiftUI
import Combine
import UserNotifications

// MARK: - Models

struct PokemonListResponse: Decodable {
    let count: Int
    let next: String?
    let results: [PokemonSummary]
}

struct PokemonSummary: Decodable, Identifiable, Hashable {
    let name: String
    let url: String

    var id: Int {
        Int(url.split(separator: "/").last ?? "") ?? 0
    }

    var spriteURL: URL? {
        URL(string: "https://raw.githubusercontent.com/PokeAPI/sprites/master/sprites/pokemon/other/official-artwork/\(id).png")
    }
}

struct PokemonDetail: Decodable, Identifiable {
    let id: Int
    let name: String
    let height: Int
    let weight: Int
    let sprites: PokemonSprites
    let types: [PokemonTypeSlot]
    let stats: [PokemonStatSlot]
    let abilities: [PokemonAbilitySlot]
}

struct PokemonSprites: Decodable {
    let frontDefault: String?
    let other: OtherSprites?

    enum CodingKeys: String, CodingKey {
        case frontDefault = "front_default"
        case other
    }
}

struct OtherSprites: Decodable {
    let officialArtwork: OfficialArtwork?

    enum CodingKeys: String, CodingKey {
        case officialArtwork = "official-artwork"
    }
}

struct OfficialArtwork: Decodable {
    let frontDefault: String?

    enum CodingKeys: String, CodingKey {
        case frontDefault = "front_default"
    }
}

struct PokemonTypeSlot: Decodable, Identifiable {
    var id: Int { slot }
    let slot: Int
    let type: NamedAPIResource
}

struct PokemonStatSlot: Decodable, Identifiable {
    var id: String { stat.name }
    let baseStat: Int
    let stat: NamedAPIResource

    enum CodingKeys: String, CodingKey {
        case baseStat = "base_stat"
        case stat
    }
}

struct PokemonAbilitySlot: Decodable, Identifiable {
    var id: String { ability.name }
    let ability: NamedAPIResource
    let isHidden: Bool

    enum CodingKeys: String, CodingKey {
        case ability
        case isHidden = "is_hidden"
    }
}

struct NamedAPIResource: Decodable {
    let name: String
    let url: String
}

// MARK: - Notifications Manager (Lab 7)

@MainActor
final class NotificationManager: ObservableObject {
    static let shared = NotificationManager()

    private let center = UNUserNotificationCenter.current()
    private let requestId = "lab7.pokedex.periodic.reminder"

    private enum Keys {
        static let enabled = "lab7.notifications.enabled"
        static let intervalMinutes = "lab7.notifications.intervalMinutes"
    }

    @Published var authorizationStatus: UNAuthorizationStatus = .notDetermined
    @Published var isTimerEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isTimerEnabled, forKey: Keys.enabled)
            Task {
                if isTimerEnabled {
                    await schedulePeriodicNotification()
                } else {
                    cancelNotifications()
                }
            }
        }
    }

    @Published var intervalMinutes: Int {
        didSet {
            UserDefaults.standard.set(intervalMinutes, forKey: Keys.intervalMinutes)
            if isTimerEnabled {
                Task { await schedulePeriodicNotification() }
            }
        }
    }

    @Published var statusMessage: String = ""

    private init() {
        let savedInterval = UserDefaults.standard.integer(forKey: Keys.intervalMinutes)
        self.intervalMinutes = savedInterval > 0 ? savedInterval : 1
        self.isTimerEnabled = UserDefaults.standard.bool(forKey: Keys.enabled)
    }

    func refreshStatus() async {
        let settings = await center.notificationSettings()
        authorizationStatus = settings.authorizationStatus

        switch authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            statusMessage = "Дозвіл надано."
        case .denied:
            statusMessage = "Дозвіл заборонено в налаштуваннях iOS."
            if isTimerEnabled {
                isTimerEnabled = false
            }
        case .notDetermined:
            statusMessage = "Дозвіл ще не запитувався."
        @unknown default:
            statusMessage = "Невідомий статус дозволу."
        }
    }

    func requestPermission() async {
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            await refreshStatus()
            if granted && isTimerEnabled {
                await schedulePeriodicNotification()
            }
        } catch {
            statusMessage = "Помилка запиту дозволу: \(error.localizedDescription)"
        }
    }

    func schedulePeriodicNotification() async {
        await refreshStatus()

        guard authorizationStatus == .authorized || authorizationStatus == .provisional || authorizationStatus == .ephemeral else {
            isTimerEnabled = false
            statusMessage = "Неможливо запланувати сповіщення без дозволу."
            return
        }

        let minutes = max(1, intervalMinutes)
        let seconds = TimeInterval(minutes * 60)

        center.removePendingNotificationRequests(withIdentifiers: [requestId])

        let content = UNMutableNotificationContent()
        content.title = "Pokédex нагадування"
        content.body = "Час перевірити нових покемонів (інтервал: \(minutes) хв)."
        content.sound = .default

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: true)
        let request = UNNotificationRequest(identifier: requestId, content: content, trigger: trigger)

        do {
            try await center.add(request)
            statusMessage = "Заплановано кожні \(minutes) хв."
        } catch {
            statusMessage = "Помилка планування: \(error.localizedDescription)"
        }
    }

    func cancelNotifications() {
        center.removePendingNotificationRequests(withIdentifiers: [requestId])
        if authorizationStatus == .authorized {
            statusMessage = "Таймер сповіщень вимкнено."
        }
    }

    func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

// MARK: - Network Service (Data Layer)

enum APIError: LocalizedError {
    case invalidURL
    case invalidResponse
    case decodingError

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Некоректна адреса запиту."
        case .invalidResponse:
            return "Помилка відповіді сервера PokéAPI."
        case .decodingError:
            return "Не вдалося обробити дані покемона."
        }
    }
}

final class PokemonAPIService {
    static let shared = PokemonAPIService()
    private init() {}

    func fetchPokemons(limit: Int = 20, offset: Int = 0) async throws -> PokemonListResponse {
        guard let url = URL(string: "https://pokeapi.co/api/v2/pokemon?limit=\(limit)&offset=\(offset)") else {
            throw APIError.invalidURL
        }

        let (data, response) = try await URLSession.shared.data(from: url)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw APIError.invalidResponse
        }

        do {
            return try JSONDecoder().decode(PokemonListResponse.self, from: data)
        } catch {
            throw APIError.decodingError
        }
    }

    func fetchPokemonDetail(idOrName: String) async throws -> PokemonDetail {
        let query = idOrName.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "https://pokeapi.co/api/v2/pokemon/\(query)") else {
            throw APIError.invalidURL
        }

        let (data, response) = try await URLSession.shared.data(from: url)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            throw APIError.invalidResponse
        }

        do {
            return try JSONDecoder().decode(PokemonDetail.self, from: data)
        } catch {
            throw APIError.decodingError
        }
    }
}

// MARK: - ViewModels (MVVM)

@MainActor
final class PokemonListViewModel: ObservableObject {
    @Published var pokemons: [PokemonSummary] = []
    @Published var searchText: String = ""
    @Published var isLoading: Bool = false
    @Published var errorMessage: String?

    private var offset = 0
    private let limit = 20
    private var canLoadMore = true

    var filteredPokemons: [PokemonSummary] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return pokemons }
        return pokemons.filter {
            $0.name.lowercased().contains(query) || "\($0.id)" == query
        }
    }

    func loadInitial() async {
        guard pokemons.isEmpty else { return }
        await loadMore()
    }

    func refresh() async {
        offset = 0
        canLoadMore = true
        pokemons.removeAll()
        await loadMore()
    }

    func loadMore() async {
        guard !isLoading, canLoadMore else { return }
        isLoading = true
        errorMessage = nil

        do {
            let response = try await PokemonAPIService.shared.fetchPokemons(limit: limit, offset: offset)
            pokemons.append(contentsOf: response.results)
            offset += response.results.count
            canLoadMore = response.next != nil
        } catch {
            errorMessage = error.localizedDescription
        }

        isLoading = false
    }
}

@MainActor
final class PokemonDetailViewModel: ObservableObject {
    @Published var detail: PokemonDetail?
    @Published var isLoading: Bool = false
    @Published var errorMessage: String?

    func load(name: String) async {
        isLoading = true
        errorMessage = nil

        do {
            detail = try await PokemonAPIService.shared.fetchPokemonDetail(idOrName: name)
        } catch {
            errorMessage = error.localizedDescription
        }

        isLoading = false
    }
}

// MARK: - Views

struct ContentView: View {
    @StateObject private var viewModel = PokemonListViewModel()
    @StateObject private var notifications = NotificationManager.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            Group {
                if viewModel.isLoading && viewModel.pokemons.isEmpty {
                    ProgressView("Завантаження покемонів...")
                } else if let error = viewModel.errorMessage, viewModel.pokemons.isEmpty {
                    VStack(spacing: 12) {
                        Text(error)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Спробувати ще раз") {
                            Task { await viewModel.refresh() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding()
                } else {
                    List {
                        if notifications.authorizationStatus == .denied {
                            VStack(alignment: .leading, spacing: 8) {
                                Label("Сповіщення вимкнено", systemImage: "bell.slash.fill")
                                    .font(.headline)
                                    .foregroundStyle(.orange)
                                Text("Доступ до локальних сповіщень заборонено. Увімкніть його в налаштуваннях iOS, щоб таймер працював.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Button("Відкрити налаштування") {
                                    notifications.openSystemSettings()
                                }
                                .buttonStyle(.bordered)
                            }
                            .padding(.vertical, 6)
                        }

                        ForEach(viewModel.filteredPokemons) { pokemon in
                            NavigationLink(value: pokemon) {
                                PokemonRowView(pokemon: pokemon)
                            }
                            .onAppear {
                                if pokemon == viewModel.pokemons.last && viewModel.searchText.isEmpty {
                                    Task { await viewModel.loadMore() }
                                }
                            }
                        }

                        if viewModel.isLoading && !viewModel.pokemons.isEmpty {
                            HStack {
                                Spacer()
                                ProgressView()
                                Spacer()
                            }
                        }
                    }
                    .listStyle(.plain)
                    .refreshable {
                        await viewModel.refresh()
                    }
                }
            }
            .navigationTitle("Pokédex")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        NotificationSettingsView(notifications: notifications)
                    } label: {
                        Image(systemName: notifications.authorizationStatus == .denied ? "bell.slash" : "bell.badge")
                    }
                }
            }
            .searchable(text: $viewModel.searchText, prompt: "Пошук за назвою або №")
            .navigationDestination(for: PokemonSummary.self) { pokemon in
                PokemonDetailView(pokemon: pokemon)
            }
            .task {
                await viewModel.loadInitial()
                await notifications.refreshStatus()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    Task { await notifications.refreshStatus() }
                }
            }
        }
    }
}

struct PokemonRowView: View {
    let pokemon: PokemonSummary

    var body: some View {
        HStack(spacing: 14) {
            AsyncImage(url: pokemon.spriteURL) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFit()
                case .failure:
                    Image(systemName: "questionmark.circle")
                        .foregroundStyle(.secondary)
                default:
                    ProgressView()
                }
            }
            .frame(width: 56, height: 56)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 4) {
                Text("#\(String(format: "%03d", pokemon.id))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(pokemon.name.capitalized)
                    .font(.headline)
            }
        }
        .padding(.vertical, 4)
    }
}

struct PokemonDetailView: View {
    let pokemon: PokemonSummary
    @StateObject private var viewModel = PokemonDetailViewModel()

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                AsyncImage(url: pokemon.spriteURL) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFit()
                    default:
                        ProgressView()
                    }
                }
                .frame(width: 200, height: 200)
                .padding()
                .background(Color(.secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 24))

                if viewModel.isLoading {
                    ProgressView("Завантаження характеристик...")
                } else if let error = viewModel.errorMessage {
                    Text(error)
                        .foregroundStyle(.red)
                } else if let detail = viewModel.detail {
                    HStack(spacing: 8) {
                        ForEach(detail.types) { slot in
                            Text(slot.type.name.capitalized)
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(Color.accentColor.opacity(0.15))
                                .clipShape(Capsule())
                        }
                    }

                    HStack(spacing: 32) {
                        VStack {
                            Text(String(format: "%.1f м", Double(detail.height) / 10.0))
                                .font(.title3.bold())
                            Text("Зріст")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        VStack {
                            Text(String(format: "%.1f кг", Double(detail.weight) / 10.0))
                                .font(.title3.bold())
                            Text("Вага")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    VStack(alignment: .leading, spacing: 12) {
                        Text("Базові характеристики")
                            .font(.headline)

                        ForEach(detail.stats) { statSlot in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(statSlot.stat.name.uppercased())
                                        .font(.caption.weight(.medium))
                                    Spacer()
                                    Text("\(statSlot.baseStat)")
                                        .font(.caption.bold())
                                }
                                ProgressView(value: min(Double(statSlot.baseStat), 200), total: 200)
                            }
                        }
                    }
                    .padding()
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                }
            }
            .padding()
        }
        .navigationTitle(pokemon.name.capitalized)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await viewModel.load(name: pokemon.name)
        }
    }
}

struct NotificationSettingsView: View {
    @ObservedObject var notifications: NotificationManager
    private let presets = [1, 5, 15, 30, 60]

    var body: some View {
        Form {
            Section("Дозвіл на сповіщення") {
                HStack {
                    Text("Статус")
                    Spacer()
                    Text(statusText)
                        .foregroundStyle(.secondary)
                }

                if notifications.authorizationStatus == .notDetermined {
                    Button("Запитати дозвіл") {
                        Task { await notifications.requestPermission() }
                    }
                } else if notifications.authorizationStatus == .denied {
                    Text("Дозвіл заборонено. Планування сповіщень заблоковано.")
                        .font(.footnote)
                        .foregroundStyle(.red)
                    Button("Відкрити налаштування iOS") {
                        notifications.openSystemSettings()
                    }
                }
            }

            Section("Таймер (кожні N хвилин)") {
                Toggle("Увімкнути періодичні сповіщення", isOn: $notifications.isTimerEnabled)
                    .disabled(notifications.authorizationStatus == .denied)

                Picker("Інтервал (хвилин)", selection: $notifications.intervalMinutes) {
                    ForEach(presets, id: \.self) { minutes in
                        Text("\(minutes) хв").tag(minutes)
                    }
                }
                .disabled(notifications.authorizationStatus == .denied)

                Button("Перепланувати зараз") {
                    Task { await notifications.schedulePeriodicNotification() }
                }
                .disabled(notifications.authorizationStatus == .denied)

                Button("Скасувати сповіщення", role: .destructive) {
                    notifications.cancelNotifications()
                }
            }

            if !notifications.statusMessage.isEmpty {
                Section("Журнал") {
                    Text(notifications.statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Сповіщення")
        .task {
            await notifications.refreshStatus()
        }
    }

    private var statusText: String {
        switch notifications.authorizationStatus {
        case .authorized: return "Дозволено"
        case .provisional: return "Тимчасово"
        case .ephemeral: return "Ефемерно"
        case .denied: return "Заборонено"
        case .notDetermined: return "Не визначено"
        @unknown default: return "Невідомо"
        }
    }
}

#Preview {
    ContentView()
}
