import SwiftUI
import CoreLocation
import MapKit
import Combine

// MARK: - Modello del Punto Vendita
struct AlcoholSpot: Identifiable, Equatable {
    let id = UUID()
    let mapItem: MKMapItem
    let name: String
    let categoryLabel: String
    let coordinate: CLLocationCoordinate2D
    let distanceMeters: CLLocationDistance
    
    static func == (lhs: AlcoholSpot, rhs: AlcoholSpot) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Manager Posizione, Bussola & Ricerca EU/CH
@MainActor
final class LocationCompassManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var userLocation: CLLocation?
    @Published var headingDegrees: Double = 0
    @Published var nearestSpot: AlcoholSpot?
    @Published var allSpots: [AlcoholSpot] = []
    @Published var isSearching: Bool = false
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published var statusMessage: String = "Ricerca locale aperto più vicino..."
    
    private let manager = CLLocationManager()
    private var lastSearchLocation: CLLocation?
    private let hapticGenerator = UIImpactFeedbackGenerator(style: .light)
    private var wasAligned = false
    
    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.headingFilter = 1
    }
    
    func requestAccess() {
        manager.requestWhenInUseAuthorization()
        manager.startUpdatingLocation()
        if CLLocationManager.headingAvailable() {
            manager.startUpdatingHeading()
        }
    }
    
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            self.authorizationStatus = status
            if status == .authorizedWhenInUse || status == .authorizedAlways {
                manager.startUpdatingLocation()
                manager.startUpdatingHeading()
            }
        }
    }
    
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        Task { @MainActor in
            self.userLocation = latest
            
            // Aggiorna la ricerca solo se ci si sposta di oltre 100 metri o al primo avvio
            if let last = self.lastSearchLocation {
                if latest.distance(from: last) > 100 {
                    await self.findNearestAlcoholSpot()
                } else {
                    self.recalculateDistances()
                }
            } else {
                await self.findNearestAlcoholSpot()
            }
        }
    }
    
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let heading = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        Task { @MainActor in
            self.headingDegrees = heading
            self.checkAlignmentHaptic()
        }
    }
    
    // Calcolo angolo (bearing) in linea d'aria verso il target
    var bearingToTarget: Double {
        guard let userLoc = userLocation, let target = nearestSpot?.coordinate else { return 0 }
        let lat1 = userLoc.coordinate.latitude * .pi / 180
        let lon1 = userLoc.coordinate.longitude * .pi / 180
        let lat2 = target.latitude * .pi / 180
        let lon2 = target.longitude * .pi / 180
        
        let dLon = lon2 - lon1
        let y = sin(dLon) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLon)
        let radiansBearing = atan2(y, x)
        
        return (radiansBearing * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }
    
    // Angolo relativo della freccia rispetto all'orientamento dell'iPhone
    var relativeArrowAngle: Double {
        return (bearingToTarget - headingDegrees + 360).truncatingRemainder(dividingBy: 360)
    }
    
    private func checkAlignmentHaptic() {
        let diff = min(relativeArrowAngle, 360 - relativeArrowAngle)
        let isAligned = diff < 6.0 && nearestSpot != nil
        if isAligned && !wasAligned {
            hapticGenerator.impactOccurred()
        }
        wasAligned = isAligned
    }
    
    // Ricerca ottimizzata per EU e Svizzera in base all'orario corrente
    func findNearestAlcoholSpot() async {
        guard let currentLoc = userLocation else { return }
        isSearching = true
        lastSearchLocation = currentLoc
        
        let calendar = Calendar.current
        let hour = calendar.component(.hour, from: Date())
        let weekday = calendar.component(.weekday, from: Date()) // 1 = Domenica
        
        // Categorie MapKit (indipendenti dalla lingua del paese EU/CH!)
        var categories: [MKPointOfInterestCategory] = [.winery, .brewery, .nightlife]
        
        // Orari tipici negozi/supermercati in EU e Svizzera (Lun-Sab 07:30 - 20:00)
        let isSupermarketLikelyOpen = (weekday != 1) && (hour >= 7 && hour < 20)
        if isSupermarketLikelyOpen {
            categories.append(.foodMarket)
            categories.append(.store)
        }
        
        // Query multilingua universali per coprire bar, enoteche e negozi di alcolici in EU/CH
        var queries = ["bar", "pub", "wine"]
        if isSupermarketLikelyOpen {
            queries.append(contentsOf: ["supermarket", "enoteca", "wein", "vin"])
        } else {
            // La sera/notte o domenica in CH/EU puntiamo a bar, pub, ristoranti o shop di stazioni
            queries.append(contentsOf: ["cocktail", "birreria", "kiosk"])
        }
        
        var collectedItems: [MKMapItem] = []
        
        // 1. Ricerca per Categorie POI ufficiali Apple (funziona ovunque nel mondo senza problemi di lingua)
        let poiRequest = MKLocalPointsOfInterestRequest(center: currentLoc.coordinate, radius: 3000)
        poiRequest.pointOfInterestFilter = MKPointOfInterestFilter(including: categories)
        if let poiResponse = try? await MKLocalSearch(request: poiRequest).start() {
            collectedItems.append(contentsOf: poiResponse.mapItems)
        }
        
        // 2. Ricerca testuale mirata per catturare enoteche/supermercati locali
        for query in queries.prefix(3) {
            let req = MKLocalSearch.Request()
            req.naturalLanguageQuery = query
            req.region = MKCoordinateRegion(
                center: currentLoc.coordinate,
                latitudinalMeters: 2500,
                longitudinalMeters: 2500
            )
            if let res = try? await MKLocalSearch(request: req).start() {
                collectedItems.append(contentsOf: res.mapItems)
            }
        }
        
        // Deduplica per coordinate e nome
        var uniqueSpots: [AlcoholSpot] = []
        for item in collectedItems {
            guard let name = item.name else { continue }
            let coord = item.placemark.coordinate
            let itemLoc = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
            let dist = currentLoc.distance(from: itemLoc)
            
            let alreadyExists = uniqueSpots.contains {
                $0.name == name && abs($0.distanceMeters - dist) < 15
            }
            if !alreadyExists {
                let label = Self.readableCategory(for: item.pointOfInterestCategory, isNight: !isSupermarketLikelyOpen)
                uniqueSpots.append(AlcoholSpot(
                    mapItem: item,
                    name: name,
                    categoryLabel: label,
                    coordinate: coord,
                    distanceMeters: dist
                ))
            }
        }
        
        uniqueSpots.sort { $0.distanceMeters < $1.distanceMeters }
        
        self.allSpots = uniqueSpots
        self.nearestSpot = uniqueSpots.first
        self.isSearching = false
        self.statusMessage = uniqueSpots.isEmpty
            ? "Nessun locale trovato entro 3 km."
            : (isSupermarketLikelyOpen ? "Supermercati, enoteche e bar aperti" : "Fascia serale/festiva: bar e locali aperti")
    }
    
    private func recalculateDistances() {
        guard let currentLoc = userLocation else { return }
        allSpots = allSpots.map { spot in
            let loc = CLLocation(latitude: spot.coordinate.latitude, longitude: spot.coordinate.longitude)
            return AlcoholSpot(
                mapItem: spot.mapItem,
                name: spot.name,
                categoryLabel: spot.categoryLabel,
                coordinate: spot.coordinate,
                distanceMeters: currentLoc.distance(from: loc)
            )
        }.sorted { $0.distanceMeters < $1.distanceMeters }
        nearestSpot = allSpots.first
    }
    
    // Apertura diretta di Apple Mappe con itinerario
    func openInAppleMaps() {
        guard let target = nearestSpot?.mapItem else { return }
        let launchOptions: [String: Any] = [
            MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeWalking
        ]
        target.openInMaps(launchOptions: launchOptions)
    }
    
    private static func readableCategory(for category: MKPointOfInterestCategory?, isNight: Bool) -> String {
        switch category {
        case .winery: return "Enoteca / Cantina"
        case .brewery: return "Birrificio / Pub"
        case .nightlife: return "Bar / Lounge"
        case .foodMarket: return "Supermercato"
        case .store: return "Negozio / Alimentari"
        default: return isNight ? "Bar / Punto vendita" : "Negozio / Bar"
        }
    }
}

// MARK: - Vista Principale (Design Pulito Stile Apple / iOS 27)
struct ContentView: View {
    @StateObject private var compass = LocationCompassManager()
    @State private var showAlternatives = false
    
    private let wineAccent = Color(red: 0.58, green: 0.11, blue: 0.24) // Borgogna elegante
    
    var body: some View {
        NavigationStack {
            ZStack {
                // Sfondo adattivo chiaro/scuro in stile Apple
                Color(.systemGroupedBackground)
                    .ignoresSafeArea()
                
                VStack(spacing: 24) {
                    // Intestazione stato EU/CH
                    HStack(spacing: 6) {
                        Image(systemName: "wineglass.fill")
                            .foregroundStyle(wineAccent)
                        Text(compass.statusMessage)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 8)
                    
                    Spacer()
                    
                    // Quadrante Bussola Apple-style
                    CompassDialView(
                        arrowAngle: compass.relativeArrowAngle,
                        distanceMeters: compass.nearestSpot?.distanceMeters,
                        accentColor: wineAccent,
                        isSearching: compass.isSearching
                    )
                    
                    Spacer()
                    
                    // Card Dettagli Locale + Pulsante Apple Mappe
                    if let spot = compass.nearestSpot {
                        VStack(spacing: 16) {
                            VStack(spacing: 6) {
                                Text(spot.categoryLabel.uppercased())
                                    .font(.caption2.weight(.bold))
                                    .tracking(1.1)
                                    .foregroundStyle(wineAccent)
                                
                                Text(spot.name)
                                    .font(.title2.weight(.bold))
                                    .multilineTextAlignment(.center)
                                    .lineLimit(2)
                                
                                if let address = spot.mapItem.placemark.title {
                                    Text(address)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            
                            // Pulsante principale Apple Mappe
                            Button {
                                compass.openInAppleMaps()
                            } label: {
                                Label("Itinerario su Mappe", systemImage: "map.fill")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 16)
                                    .foregroundStyle(.white)
                                    .background(wineAccent, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            
                            // Pulsante secondario per vedere altre opzioni vicine
                            if compass.allSpots.count > 1 {
                                Button {
                                    showAlternatives = true
                                } label: {
                                    Text("Altre \(compass.allSpots.count - 1) opzioni nelle vicinanze")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                        .shadow(color: .black.opacity(0.06), radius: 20, y: 10)
                        .padding(.horizontal, 20)
                    } else if compass.authorizationStatus == .denied {
                        ContentUnavailableView(
                            "Posizione necessaria",
                            systemImage: "location.slash.fill",
                            description: Text("Abilita la localizzazione nelle Impostazioni per puntare al punto vendita più vicino.")
                        )
                    }
                }
                .padding(.bottom, 16)
            }
            .navigationTitle("Vino vicino")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await compass.findNearestAlcoholSpot() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .fontWeight(.semibold)
                    }
                    .tint(wineAccent)
                }
            }
            .sheet(isPresented: $showAlternatives) {
                AlternativesSheet(spots: compass.allSpots, accentColor: wineAccent) { selected in
                    compass.nearestSpot = selected
                    showAlternatives = false
                }
                .presentationDetents([.medium, .large])
            }
            .onAppear {
                compass.requestAccess()
            }
        }
    }
}

// MARK: - Componente Grafico Bussola
struct CompassDialView: View {
    let arrowAngle: Double
    let distanceMeters: CLLocationDistance?
    let accentColor: Color
    let isSearching: Bool
    
    private var formattedDistance: String {
        guard let d = distanceMeters else { return "--" }
        if d < 1000 {
            return "\(Int(round(d))) m"
        } else {
            return String(format: "%.1f km", d / 1000)
        }
    }
    
    private var isAligned: Bool {
        let diff = min(arrowAngle, 360 - arrowAngle)
        return diff < 6.0 && distanceMeters != nil
    }
    
    var body: some View {
        ZStack {
            // Anello esterno vetro satinato
            Circle()
                .fill(.ultraThinMaterial)
                .frame(width: 280, height: 280)
                .shadow(color: .black.opacity(0.08), radius: 24, y: 12)
            
            // Tacche graduate della bussola
            ForEach(0..<36) { index in
                Rectangle()
                    .fill(index % 9 == 0 ? accentColor : Color.secondary.opacity(0.3))
                    .frame(width: index % 9 == 0 ? 2.5 : 1.5, height: index % 9 == 0 ? 12 : 7)
                    .offset(y: -124)
                    .rotationEffect(.degrees(Double(index) * 10))
            }
            
            // Anello di allineamento (si illumina quando punti dritto verso il locale)
            Circle()
                .stroke(isAligned ? accentColor : Color.clear, lineWidth: 3)
                .frame(width: 276, height: 276)
                .animation(.easeInOut(duration: 0.2), value: isAligned)
            
            // Freccia direzionale
            VStack(spacing: 0) {
                Image(systemName: "location.north.fill")
                    .font(.system(size: 56, weight: .bold))
                    .foregroundStyle(accentColor)
                    .shadow(color: accentColor.opacity(0.3), radius: 8, y: 4)
                Spacer()
            }
            .frame(height: 220)
            .rotationEffect(.degrees(arrowAngle))
            .animation(.interpolatingSpring(stiffness: 180, damping: 22), value: arrowAngle)
            
            // Centro con distanza in linea d'aria
            VStack(spacing: 4) {
                if isSearching {
                    ProgressView()
                        .tint(accentColor)
                } else {
                    Text(formattedDistance)
                        .font(.system(size: 38, weight: .bold, design: .rounded))
                        .contentTransition(.numericText())
                    Text("in linea d'aria")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 145, height: 145)
            .background(.regularMaterial, in: Circle())
        }
    }
}

// MARK: - Lista Alternative Vicine
struct AlternativesSheet: View {
    let spots: [AlcoholSpot]
    let accentColor: Color
    let onSelect: (AlcoholSpot) -> Void
    
    var body: some View {
        NavigationStack {
            List(spots) { spot in
                Button {
                    onSelect(spot)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(spot.name)
                                .font(.headline)
                                .foregroundStyle(.primary)
                            Text(spot.categoryLabel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(spot.distanceMeters < 1000
                             ? "\(Int(round(spot.distanceMeters))) m"
                             : String(format: "%.1f km", spot.distanceMeters / 1000))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(accentColor)
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("Locali nei dintorni")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

@main
struct VinoVicinoApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}