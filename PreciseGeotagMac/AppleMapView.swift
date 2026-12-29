import AppKit
import MapKit
import SwiftUI

struct MapTrackOverlay: Identifiable {
    let id: String
    let name: String
    let coordinates: [CLLocationCoordinate2D]
    let color: NSColor
}

struct MapPhotoAnnotation: Identifiable {
    let id: String
    let title: String
    let coordinate: CLLocationCoordinate2D
}

enum MapDisplayStyle: String, CaseIterable, Identifiable {
    case standard
    case imagery
    case hybrid

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "標準"
        case .imagery: return "空照"
        case .hybrid: return "混合"
        }
    }
}

struct MapHighlightPoint: Equatable {
    let id: String
    let title: String
    let coordinate: CLLocationCoordinate2D

    static func == (lhs: MapHighlightPoint, rhs: MapHighlightPoint) -> Bool {
        lhs.id == rhs.id
            && lhs.coordinate.latitude == rhs.coordinate.latitude
            && lhs.coordinate.longitude == rhs.coordinate.longitude
    }
}

/// Apple MapKit map: tracks as polylines, photos as pins.
struct AppleMapView: NSViewRepresentable {
    var tracks: [MapTrackOverlay]
    var photos: [MapPhotoAnnotation]
    var highlight: MapHighlightPoint?
    var fitToken: Int
    var style: MapDisplayStyle
    var onSelectTrackPoint: ((String) -> Void)?
    var onSelectPhoto: ((String) -> Void)?
    var pickLocationOnClick = false
    var onPickLocation: ((CLLocationCoordinate2D) -> Void)?
    var searchFocus: MapSearchFocus?
    var onRegionChange: ((MKCoordinateRegion) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MKMapView {
        let map = MKMapView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        map.delegate = context.coordinator
        map.showsZoomControls = true
        map.showsCompass = true
        map.isRotateEnabled = false
        context.coordinator.applyStyle(style, on: map)
        context.coordinator.installClickHandler(on: map)
        return map
    }

    func updateNSView(_ map: MKMapView, context: Context) {
        context.coordinator.onSelectTrackPoint = onSelectTrackPoint
        context.coordinator.onSelectPhoto = onSelectPhoto
        context.coordinator.pickLocationOnClick = pickLocationOnClick
        context.coordinator.onPickLocation = onPickLocation
        context.coordinator.onRegionChange = onRegionChange
        context.coordinator.applyStyle(style, on: map)
        context.coordinator.apply(
            tracks: tracks,
            photos: photos,
            highlight: highlight,
            fitToken: fitToken,
            on: map
        )
        context.coordinator.applySearchFocus(searchFocus, on: map)
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var onSelectTrackPoint: ((String) -> Void)?
        var onSelectPhoto: ((String) -> Void)?
        var pickLocationOnClick = false
        var onPickLocation: ((CLLocationCoordinate2D) -> Void)?
        var onRegionChange: ((MKCoordinateRegion) -> Void)?
        private var tracks: [MapTrackOverlay] = []
        private var trackLines: [ColoredPolyline] = []
        private var photoPins: [PhotoPinAnnotation] = []
        private var highlightPin: GPSHighlightAnnotation?
        private var lastFitToken: Int = -1
        private var lastTrackKey: String = ""
        private var lastPhotoKey: String = ""
        private var lastHighlight: MapHighlightPoint?
        private var lastSearchToken: Int = -1
        private var lastStyle: MapDisplayStyle?
        private weak var mapView: MKMapView?

        func applyStyle(_ style: MapDisplayStyle, on map: MKMapView) {
            guard lastStyle != style else { return }
            lastStyle = style
            switch style {
            case .standard:
                map.preferredConfiguration = MKStandardMapConfiguration()
            case .imagery:
                map.preferredConfiguration = MKImageryMapConfiguration()
            case .hybrid:
                map.preferredConfiguration = MKHybridMapConfiguration()
            }
        }

        func installClickHandler(on map: MKMapView) {
            mapView = map
            let click = NSClickGestureRecognizer(target: self, action: #selector(handleMapClick(_:)))
            click.numberOfClicksRequired = 1
            click.delegate = self
            map.addGestureRecognizer(click)
        }

        @objc private func handleMapClick(_ gesture: NSClickGestureRecognizer) {
            guard gesture.state == .ended, let map = mapView else { return }
            let point = gesture.location(in: map)
            if Self.isMapChrome(atWindowPoint: gesture.location(in: nil), in: map) { return }
            if pickLocationOnClick {
                if let rowID = nearestTrackPointID(to: point, on: map, maxScreenDistance: 16) {
                    onSelectTrackPoint?(rowID)
                    return
                }
                let coordinate = map.convert(point, toCoordinateFrom: map)
                onPickLocation?(coordinate)
                return
            }
            guard let rowID = nearestTrackPointID(to: point, on: map, maxScreenDistance: 16) else { return }
            onSelectTrackPoint?(rowID)
        }

        /// Zoom / compass / annotation chrome must keep receiving clicks.
        /// `hitTest` expects a point in the superview’s coordinate system.
        private static func isMapChrome(atWindowPoint windowPoint: CGPoint, in map: MKMapView) -> Bool {
            let point: CGPoint
            if let superview = map.superview {
                point = superview.convert(windowPoint, from: nil)
            } else {
                point = map.convert(windowPoint, from: nil)
            }
            guard let hit = map.hitTest(point) else { return false }
            var view: NSView? = hit
            while let current = view {
                if current === map { return false }
                if current is NSControl || current is MKAnnotationView { return true }
                view = current.superview
            }
            return hit !== map
        }

        private func nearestTrackPointID(
            to point: CGPoint,
            on map: MKMapView,
            maxScreenDistance: CGFloat
        ) -> String? {
            var bestID: String?
            var bestDist = maxScreenDistance
            let clickCoord = map.convert(point, toCoordinateFrom: map)
            for track in tracks {
                for (index, coord) in track.coordinates.enumerated() {
                    let dLat = coord.latitude - clickCoord.latitude
                    let dLon = coord.longitude - clickCoord.longitude
                    if abs(dLat) > 0.05 || abs(dLon) > 0.05 { continue }
                    let screen = map.convert(coord, toPointTo: map)
                    let dx = screen.x - point.x
                    let dy = screen.y - point.y
                    let dist = hypot(dx, dy)
                    if dist < bestDist {
                        bestDist = dist
                        bestID = "\(track.id)#\(index)"
                    }
                }
            }
            return bestID
        }

        func apply(
            tracks: [MapTrackOverlay],
            photos: [MapPhotoAnnotation],
            highlight: MapHighlightPoint?,
            fitToken: Int,
            on map: MKMapView
        ) {
            let trackKey = tracks.map { "\($0.id):\($0.coordinates.count)" }.joined(separator: ",")
            let photoKey = photos.map { "\($0.id):\($0.coordinate.latitude),\($0.coordinate.longitude)" }.joined(separator: ",")
            let tracksChanged = trackKey != lastTrackKey
            let photosChanged = photoKey != lastPhotoKey
            lastTrackKey = trackKey
            lastPhotoKey = photoKey
            self.tracks = tracks

            if tracksChanged {
                map.removeOverlays(trackLines)
                trackLines = []
                for track in tracks {
                    guard track.coordinates.count >= 1 else { continue }
                    var coords = track.coordinates
                    let line = ColoredPolyline(coordinates: &coords, count: coords.count)
                    line.title = track.name
                    line.color = track.color
                    trackLines.append(line)
                }
                map.addOverlays(trackLines, level: .aboveLabels)
            }

            if photosChanged {
                map.removeAnnotations(photoPins)
                photoPins = []
                for photo in photos {
                    let pin = PhotoPinAnnotation()
                    pin.photoID = photo.id
                    pin.coordinate = photo.coordinate
                    pin.title = photo.title
                    photoPins.append(pin)
                }
                map.addAnnotations(photoPins)
            }

            let shouldFit = fitToken != lastFitToken || (tracksChanged && (!tracks.isEmpty || !photos.isEmpty))
            if shouldFit {
                lastFitToken = fitToken
                fit(map: map, tracks: tracks, photos: photos)
            }

            applyHighlight(highlight, on: map)
        }

        func applySearchFocus(_ focus: MapSearchFocus?, on map: MKMapView) {
            guard let focus, focus.token != lastSearchToken else { return }
            lastSearchToken = focus.token
            let region = MKCoordinateRegion(
                center: focus.coordinate,
                span: MKCoordinateSpan(
                    latitudeDelta: focus.latitudeDelta,
                    longitudeDelta: focus.longitudeDelta
                )
            )
            map.setRegion(region, animated: true)
        }

        func mapViewDidChangeVisibleRegion(_ mapView: MKMapView) {
            onRegionChange?(mapView.region)
        }

        private func applyHighlight(_ highlight: MapHighlightPoint?, on map: MKMapView) {
            guard highlight != lastHighlight else { return }
            if let highlightPin {
                map.removeAnnotation(highlightPin)
                self.highlightPin = nil
            }
            lastHighlight = highlight
            guard let highlight else { return }
            let pin = GPSHighlightAnnotation()
            pin.coordinate = highlight.coordinate
            pin.title = highlight.title
            highlightPin = pin
            map.addAnnotation(pin)
            map.selectAnnotation(pin, animated: true)
            map.setCenter(highlight.coordinate, animated: true)
        }

        private func fit(map: MKMapView, tracks: [MapTrackOverlay], photos: [MapPhotoAnnotation]) {
            var rect = MKMapRect.null
            for track in tracks {
                for coord in track.coordinates {
                    let point = MKMapPoint(coord)
                    rect = rect.union(MKMapRect(x: point.x, y: point.y, width: 1, height: 1))
                }
            }
            for photo in photos {
                let point = MKMapPoint(photo.coordinate)
                rect = rect.union(MKMapRect(x: point.x, y: point.y, width: 1, height: 1))
            }
            guard !rect.isNull, rect.size.width > 0 || rect.size.height > 0 else { return }
            guard map.bounds.width > 1, map.bounds.height > 1 else { return }
            let padded = map.mapRectThatFits(
                rect,
                edgePadding: NSEdgeInsets(top: 40, left: 40, bottom: 40, right: 40)
            )
            map.setVisibleMapRect(padded, animated: true)
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let line = overlay as? ColoredPolyline {
                let renderer = MKPolylineRenderer(polyline: line)
                renderer.strokeColor = line.color
                renderer.lineWidth = 3
                renderer.lineJoin = .round
                renderer.lineCap = .round
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, viewFor annotation: MKAnnotation) -> MKAnnotationView? {
            if annotation is GPSHighlightAnnotation {
                let id = "gps-highlight"
                let view = mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView
                    ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
                view.annotation = annotation
                view.canShowCallout = true
                view.markerTintColor = .systemBlue
                view.glyphImage = NSImage(systemSymbolName: "mappin", accessibilityDescription: "GPS 點")
                return view
            }
            guard annotation is PhotoPinAnnotation else { return nil }
            let id = "photo-pin"
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: id) as? MKMarkerAnnotationView
                ?? MKMarkerAnnotationView(annotation: annotation, reuseIdentifier: id)
            view.annotation = annotation
            view.canShowCallout = true
            view.markerTintColor = .systemOrange
            view.glyphImage = NSImage(systemSymbolName: "camera.fill", accessibilityDescription: "照片")
            return view
        }

        func mapView(_ mapView: MKMapView, didSelect view: MKAnnotationView) {
            guard let pin = view.annotation as? PhotoPinAnnotation, !pin.photoID.isEmpty else { return }
            onSelectPhoto?(pin.photoID)
        }
    }
}

extension AppleMapView.Coordinator: NSGestureRecognizerDelegate {
    func gestureRecognizer(
        _ gestureRecognizer: NSGestureRecognizer,
        shouldAttemptToRecognizeWith event: NSEvent
    ) -> Bool {
        guard let map = mapView else { return true }
        // Let zoom buttons, compass, and pins handle their own clicks.
        return !Self.isMapChrome(atWindowPoint: event.locationInWindow, in: map)
    }
}

final class ColoredPolyline: MKPolyline {
    var color: NSColor = .systemBlue
}

final class PhotoPinAnnotation: MKPointAnnotation {
    var photoID: String = ""
}

final class GPSHighlightAnnotation: MKPointAnnotation {}
