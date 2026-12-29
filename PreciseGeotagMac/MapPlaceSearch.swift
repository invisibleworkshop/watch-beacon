import Combine
import Foundation
import MapKit

struct MapPlaceSuggestion: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let completion: MKLocalSearchCompletion

    init(_ completion: MKLocalSearchCompletion) {
        self.completion = completion
        title = completion.title
        subtitle = completion.subtitle
        id = "\(completion.title)|\(completion.subtitle)"
    }

    static func == (lhs: MapPlaceSuggestion, rhs: MapPlaceSuggestion) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

struct MapSearchFocus: Equatable {
    var token: Int
    var coordinate: CLLocationCoordinate2D
    var latitudeDelta: CLLocationDegrees
    var longitudeDelta: CLLocationDegrees

    static func == (lhs: MapSearchFocus, rhs: MapSearchFocus) -> Bool {
        lhs.token == rhs.token
            && lhs.coordinate.latitude == rhs.coordinate.latitude
            && lhs.coordinate.longitude == rhs.coordinate.longitude
    }
}

@MainActor
final class MapPlaceSearch: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var query = ""
    @Published private(set) var suggestions: [MapPlaceSuggestion] = []
    @Published private(set) var isSearching = false
    @Published var lastError: String?

    var region = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 23.7, longitude: 121.0),
        span: MKCoordinateSpan(latitudeDelta: 8, longitudeDelta: 8)
    )

    private let completer = MKLocalSearchCompleter()
    private var activeSearch: MKLocalSearch?

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func updateQuery(_ text: String) {
        query = text
        lastError = nil
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            suggestions = []
            completer.queryFragment = ""
            return
        }
        completer.region = region
        completer.queryFragment = trimmed
    }

    func submitQuery() async -> MapSearchFocus? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return await resolve(query: trimmed, completion: nil)
    }

    func choose(_ suggestion: MapPlaceSuggestion) async -> MapSearchFocus? {
        query = suggestion.subtitle.isEmpty ? suggestion.title : "\(suggestion.title) \(suggestion.subtitle)"
        return await resolve(query: query, completion: suggestion.completion)
    }

    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let next = completer.results.map(MapPlaceSuggestion.init)
        Task { @MainActor in
            self.suggestions = next
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor in
            self.suggestions = []
            self.lastError = error.localizedDescription
        }
    }

    private func resolve(query: String, completion: MKLocalSearchCompletion?) async -> MapSearchFocus? {
        isSearching = true
        lastError = nil
        defer { isSearching = false }

        activeSearch?.cancel()
        let request: MKLocalSearch.Request
        if let completion {
            request = MKLocalSearch.Request(completion: completion)
        } else {
            request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
        }
        request.region = region
        request.resultTypes = [.address, .pointOfInterest]

        let search = MKLocalSearch(request: request)
        activeSearch = search
        do {
            let response = try await search.start()
            guard let item = response.mapItems.first else {
                lastError = "找不到符合的地點"
                return nil
            }
            suggestions = []
            let coordinate = item.placemark.coordinate
            let span = regionSpan(for: item)
            return MapSearchFocus(
                token: 0,
                coordinate: coordinate,
                latitudeDelta: span.latitudeDelta,
                longitudeDelta: span.longitudeDelta
            )
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    private func regionSpan(for item: MKMapItem) -> MKCoordinateSpan {
        let region = item.placemark.region as? CLCircularRegion
        guard let region, region.radius > 0 else {
            return MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)
        }
        let delta = max(region.radius / 111_000 * 2.4, 0.01)
        return MKCoordinateSpan(latitudeDelta: delta, longitudeDelta: delta)
    }
}
