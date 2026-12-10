import SwiftUI
import CoreLocation
import MapKit
import Combine

// MARK: - Modello del Punto Vendita
struct AlcoholSpot: Identifiable, Equatable {
    let id: String
    let name: String
    let categoryLabel: String
    let address: String?
    let coordinate: CLLocationCoordinate2D
    var distanceMeters: CLLocationDistance
    let todayHoursSummary: String
    
    static func == (lhs: AlcoholSpot, rhs: AlcoholSpot) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - Parser Rigoroso Orari OpenStreetMap (EU & Svizzera)
struct OpeningHoursEvaluator {
    struct EvaluationResult {
        let isOpenNow: Bool
        let matchedInterval: String?
    }
    
    static func evaluate(openingHours: String?, at date: Date = Date()) -> EvaluationResult {
        guard let raw = openingHours?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return EvaluationResult(isOpenNow: false, matchedInterval: nil)
        }
        
        let upper = raw.uppercased()
        if upper == "24/7" {
            return EvaluationResult(isOpenNow: true, matchedInterval: "Aperto 24/7")
        }
        
        let cal = Calendar.current
        let weekday = cal.component(.weekday, from: date) // 1=Dom, 2=Lun ... 7=Sab
        let previousWeekday = weekday == 1 ? 7 : weekday - 1
        let hour = cal.component(.hour, from: date)
        let minute = cal.component(.minute, from: date)
        let currentMinutes = hour * 60 + minute
        
        let dayMap: [String: Int] = [
            "SU": 1, "MO": 2, "TU": 3, "WE": 4, "TH": 5, "FR": 6, "SA": 7
        ]
        
        // Le regole OSM separate da ';' si sovrascrivono da sinistra a destra
        let rules = upper.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        var finalState: Bool? = nil
        var activeInterval: String? = nil
        
        let timePattern = #"(\d{1,2}):(\d{2})\s*-\s*(\d{1,2}):(\d{2})"#
        guard let regex = try? NSRegularExpression(pattern: timePattern) else {
            return EvaluationResult(isOpenNow: false, matchedInterval: nil)
        }
        
        for rule in rules {
            // Ignora regole solo per festivi generici non valutabili senza calendario nazionale (es. "PH off")
            if rule.hasPrefix("PH") { continue }
            
            let prefix = String(rule.prefix(while: { !$0.isNumber })).trimmingCharacters(in: .whitespaces)
            let isClosedRule = rule.contains("OFF") || rule.contains("CLOSED")
            
            let appliesToday = dayRangeMatches(prefix: prefix, weekday: weekday, dayMap: dayMap)
            let appliesYesterday = dayRangeMatches(prefix: prefix, weekday: previousWeekday, dayMap: dayMap)
            
            if isClosedRule {
                if appliesToday {
                    finalState = false
                    activeInterval = nil
                }
                continue
            }
            
            let nsRule = rule as NSString
            let matches = regex.matches(in: rule, range: NSRange(location: 0, length: nsRule.length))
            if matches.isEmpty { continue }
            
            if appliesToday {
                // La regola riguarda oggi: parte da chiuso finché non trova uno slot orario valido
                var openInThisRule = false
                for match in matches {
                    let h1 = Int(nsRule.substring(with: match.range(at: 1))) ?? 0
                    let m1 = Int(nsRule.substring(with: match.range(at: 2))) ?? 0
                    let h2 = Int(nsRule.substring(with: match.range(at: 3))) ?? 24
                    let m2 = Int(nsRule.substring(with: match.range(at: 4))) ?? 0
                    
                    let startMin = h1 * 60 + m1
                    var endMin = h2 * 60 + m2
                    if endMin == 0 && h2 == 24 { endMin = 24 * 60 }
                    
                    let slotText = String(format: "%02d:%02d - %02d:%02d", h1, m1, h2, m2)
                    
                    if endMin > startMin {
                        if currentMinutes >= startMin && currentMinutes < endMin {
                            openInThisRule = true
                            activeInterval = "Aperto (\(slotText))"
                        }
                    } else if endMin < startMin {
                        // Orario che supera la mezzanotte (es. 18:00-02:00) -> parte serale di oggi
                        if currentMinutes >= startMin {
                            openInThisRule = true
                            activeInterval = "Aperto (\(slotText))"
                        }
                    }
                }
                finalState = openInThisRule
            } else if appliesYesterday {
                // Controlla se ieri aveva un turno notturno che sconfina nelle prime ore di oggi (es. 00:00-02:00)
                for match in matches {
                    let h1 = Int(nsRule.substring(with: match.range(at: 1))) ?? 0
                    let m1 = Int(nsRule.substring(with: match.range(at: 2))) ?? 0
                    let h2 = Int(nsRule.substring(with: match.range(at: 3))) ?? 0
                    let m2 = Int(nsRule.substring(with: match.range(at: 4))) ?? 0
                    
                    let startMin = h1 * 60 + m1
                    let endMin = h2 * 60 + m2
                    if endMin < startMin && currentMinutes < endMin {
                        finalState = true
                        activeInterval = String(format: "Aperto (fino alle %02d:%02d)", h2, m2)
                    }
                }
            }
        }
        
        return EvaluationResult(isOpenNow: finalState == true, matchedInterval: activeInterval)
    }
    
    private static func dayRangeMatches(prefix: String, weekday: Int, dayMap: [String: Int]) -> Bool {
        // Rimuove eventuali modificatori come "PH" o "," residui
        let cleaned = prefix
            .replacingOccurrences(of: "PH", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
        
        if cleaned.isEmpty { return true } // Vale per tutti i giorni
        
        let tokens = cleaned.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        for token in tokens {
            if token.contains("-") {
                let parts = token.split(separator: "-").map { String($0).trimmingCharacters(in: .whitespaces) }
                if parts.count == 2, let d1 = dayMap[parts[0]], let d2 = dayMap[parts[1]] {
                    if d1 <= d2 {
                        if weekday >= d1 && weekday <= d2 { return true }
                    } else {
                        if weekday >= d1 || weekday <= d2 { return true }
                    }
                }
            } else if let d = dayMap[token], d == weekday {
                return true
            }
        }
        return false
    }
}

// MARK: - Manager Posizione, Bussola & Ricerca EU/CH
@MainActor
final class LocationCompassManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var userLocation: CLLocation?
    @Published var headingDegrees: Double = 0
    @Published var nearestSpot: AlcoholSpot?
    @Published var isSearching: Bool = false
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published var statusMessage: String = "Ricerca locale aperto..."
    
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
            if let last = self.lastSearchLocation {
                if latest.distance(from: last) > 120 {
                    await self.findNearestAlcoholSpot()
                } else if var current = self.nearestSpot {
                    let targetLoc = CLLocation(latitude: current.coordinate.latitude, longitude: current.coordinate.longitude)
                    current.distanceMeters = latest.distance(from: targetLoc)
                    self.nearestSpot = current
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
    
    // Ricerca in tutta l'UE e Svizzera: bar, pub, enoteche, supermercati, stazioni di servizio (NO ristoranti)
    func findNearestAlcoholSpot() async {
        guard let currentLoc = userLocation else { return }
        isSearching = true
        lastSearchLocation = currentLoc
        
        // Prima cerca entro 3 km; se non trova nulla di aperto, amplia automaticamente a 8 km
        let radii = [3000, 8000]
        var foundSpots: [AlcoholSpot] = []
        
        for radius in radii {
            if let spots = await queryOverpass(around: currentLoc, radiusMeters: radius), !spots.isEmpty {
                foundSpots = spots
                break
            }
        }
        
        self.nearestSpot = foundSpots.first
        self.statusMessage = foundSpots.isEmpty
            ? "Nessun punto vendita aperto entro 8 km"
            : (foundSpots.first?.todayHoursSummary ?? "Aperto ora")
        self.isSearching = false
    }
    
    private func queryOverpass(around currentLoc: CLLocation, radiusMeters: Int) async -> [AlcoholSpot]? {
        let lat = currentLoc.coordinate.latitude
        let lon = currentLoc.coordinate.longitude
        
        // Richiede esplicitamente ["opening_hours"] su bar/pub/enoteche/supermercati/chioschi/stazioni di servizio
        let overpassQuery = """
        [out:json][timeout:15];
        (
          node["amenity"~"^(bar|pub|biergarten|nightclub|fuel)$"]["opening_hours"](around:\(radiusMeters),\(lat),\(lon));
          way["amenity"~"^(bar|pub|biergarten|nightclub|fuel)$"]["opening_hours"](around:\(radiusMeters),\(lat),\(lon));
          node["shop"~"^(alcohol|wine|beverages|supermarket|convenience|kiosk)$"]["opening_hours"](around:\(radiusMeters),\(lat),\(lon));
          way["shop"~"^(alcohol|wine|beverages|supermarket|convenience|kiosk)$"]["opening_hours"](around:\(radiusMeters),\(lat),\(lon));
        );
        out center tags;
        """
        
        guard let url = URL(string: "https://overpass-api.de/api/interpreter") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = "data=\(overpassQuery.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")".data(using: .utf8)
        request.timeoutInterval = 15
        
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            return try parseOverpassResponse(data: data, from: currentLoc)
        } catch {
            return nil
        }
    }
    
    private func parseOverpassResponse(data: Data, from userLoc: CLLocation) throws -> [AlcoholSpot] {
        struct OverpassResponse: Decodable {
            struct Element: Decodable {
                let id: Int64
                let lat: Double?
                let lon: Double?
                let center: Center?
                let tags: [String: String]?
                struct Center: Decodable {
                    let lat: Double
                    let lon: Double
                }
            }
            let elements: [Element]
        }
        
        let decoded = try JSONDecoder().decode(OverpassResponse.self, from: data)
        var results: [AlcoholSpot] = []
        
        for el in decoded.elements {
            let coordLat = el.lat ?? el.center?.lat
            let coordLon = el.lon ?? el.center?.lon
            guard let cLat = coordLat, let cLon = coordLon, let tags = el.tags else { continue }
            
            // 1. Escludi esplicitamente ristoranti, fast food e locali senza alcol
            if let amenity = tags["amenity"], ["restaurant", "fast_food", "cafe", "ice_cream"].contains(amenity) {
                continue
            }
            if tags["alcohol"] == "no" { continue }
            
            // 2. Se è una stazione di servizio (amenity=fuel), verifica che non sia solo una pompa automatica senza shop
            // (se ha shop=*, brand noti con shop come Coop Pronto, Migrolino, Eni, Shell, Agip, BP, Socar, Avia, Tamoil, ecc. o name presente)
            if tags["amenity"] == "fuel" && tags["shop"] == nil && tags["self_service"] == "only" {
                continue
            }
            
            // 3. Verifica rigorosa che sia effettivamente APERTO ORA
            let eval = OpeningHoursEvaluator.evaluate(openingHours: tags["opening_hours"])
            guard eval.isOpenNow else { continue }
            
            let name = tags["name"] ?? tags["brand"] ?? tags["operator"] ?? Self.defaultName(tags: tags)
            let coord = CLLocationCoordinate2D(latitude: cLat, longitude: cLon)
            let spotLoc = CLLocation(latitude: cLat, longitude: cLon)
            let dist = userLoc.distance(from: spotLoc)
            
            let street = tags["addr:street"]
            let houseNumber = tags["addr:housenumber"]
            let city = tags["addr:city"]
            let addressParts = [street, houseNumber, city].compactMap { $0 }
            let address = addressParts.isEmpty ? nil : addressParts.joined(separator: " ")
            
            results.append(AlcoholSpot(
                id: "\(el.id)",
                name: name,
                categoryLabel: Self.describeCategory(tags: tags),
                address: address,
                coordinate: coord,
                distanceMeters: dist,
                todayHoursSummary: eval.matchedInterval ?? "Aperto ora"
            ))
        }
        
        results.sort { $0.distanceMeters < $1.distanceMeters }
        return results
    }
    
    // Apre Apple Mappe con itinerario in AUTO
    func openInAppleMaps() {
        guard let target = nearestSpot else { return }
        let placemark = MKPlacemark(coordinate: target.coordinate)
        let mapItem = MKMapItem(placemark: placemark)
        mapItem.name = target.name
        mapItem.openInMaps(launchOptions: [
            MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeDriving
        ])
    }
    
    private static func defaultName(tags: [String: String]) -> String {
        if tags["amenity"] == "fuel" { return "Stazione di servizio" }
        if tags["shop"] == "supermarket" { return "Supermercato" }
        return "Punto vendita"
    }
    
    private static func describeCategory(tags: [String: String]) -> String {
        if tags["amenity"] == "fuel" {
            return "Stazione di servizio / Shop"
        }
        if let shop = tags["shop"] {
            switch shop {
            case "alcohol", "wine": return "Enoteca"
            case "beverages": return "Negozio bevande"
            case "supermarket": return "Supermercato"
            case "convenience", "kiosk": return "Minimarket / Chiosco"
            default: return "Negozio"
            }
        }
        if let amenity = tags["amenity"] {
            switch amenity {
            case "bar": return "Bar"
            case "pub": return "Pub"
            case "biergarten": return "Birreria"
            case "nightclub": return "Locale notturno"
            default: return "Locale"
            }
        }
        return "Punto vendita"
    }
}

// MARK: - Forma Vettoriale Bottiglia di Vino (Puntatore Bussola)
struct WineBottleShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let w = rect.width
        let h = rect.height
        
        // Tappo / Capsula superiore (punta verso l'alto = direzione target)
        let neckWidth = w * 0.28
        let bodyWidth = w * 0.72
        let neckLeft = (w - neckWidth) / 2
        let neckRight = neckLeft + neckWidth
        let bodyLeft = (w - bodyWidth) / 2
        let bodyRight = bodyLeft + bodyWidth
        
        let neckTop: CGFloat = 0
        let shoulderStart = h * 0.30
        let bodyStart = h * 0.45
        let bottom = h
        
        path.move(to: CGPoint(x: neckLeft, y: neckTop))
        path.addLine(to: CGPoint(x: neckRight, y: neckTop))
        path.addLine(to: CGPoint(x: neckRight, y: shoulderStart))
        // Spalla destra della bottiglia
        path.addCurve(
            to: CGPoint(x: bodyRight, y: bodyStart),
            control1: CGPoint(x: neckRight, y: h * 0.37),
            control2: CGPoint(x: bodyRight, y: h * 0.38)
        )
        // Corpo destro fino alla base arrotondata
        path.addLine(to: CGPoint(x: bodyRight, y: bottom - 4))
        path.addQuadCurve(
            to: CGPoint(x: bodyRight - 4, y: bottom),
            control: CGPoint(x: bodyRight, y: bottom)
        )
        path.addLine(to: CGPoint(x: bodyLeft + 4, y: bottom))
        path.addQuadCurve(
            to: CGPoint(x: bodyLeft, y: bottom - 4),
            control: CGPoint(x: bodyLeft, y: bottom)
        )
        // Corpo sinistro e spalla sinistra
        path.addLine(to: CGPoint(x: bodyLeft, y: bodyStart))
        path.addCurve(
            to: CGPoint(x: neckLeft, y: shoulderStart),
            control1: CGPoint(x: bodyLeft, y: h * 0.38),
            control2: CGPoint(x: neckLeft, y: h * 0.37)
        )
        path.closeSubpath()
        
        return path
    }
}

// MARK: - Interfaccia Principale Stile Apple
struct ContentView: View {
    @StateObject private var compass = LocationCompassManager()
    
    private let wineAccent = Color(red: 0.58, green: 0.11, blue: 0.24)
    
    var body: some View {
        NavigationStack {
            ZStack {
                Color(.systemGroupedBackground)
                    .ignoresSafeArea()
                
                VStack(spacing: 24) {
                    // Pillola stato orario di apertura del locale
                    HStack(spacing: 6) {
                        Image(systemName: "clock.fill")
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
                    
                    // Bussola con puntatore a bottiglia di vino
                    CompassDialView(
                        arrowAngle: compass.relativeArrowAngle,
                        distanceMeters: compass.nearestSpot?.distanceMeters,
                        accentColor: wineAccent,
                        isSearching: compass.isSearching
                    )
                    
                    Spacer()
                    
                    // Card singolo punto vendita più vicino + pulsante Apple Mappe (Auto)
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
                                
                                if let address = spot.address {
                                    Text(address)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            
                            Button {
                                compass.openInAppleMaps()
                            } label: {
                                Label("Itinerario in auto su Mappe", systemImage: "car.fill")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 16)
                                    .foregroundStyle(.white)
                                    .background(wineAccent, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            }
                            .buttonStyle(.plain)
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
                .padding(.bottom, 20)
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
            .onAppear {
                compass.requestAccess()
            }
        }
    }
}

// MARK: - Quadrante Bussola con Puntatore Bottiglia di Vino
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
            Circle()
                .fill(.ultraThinMaterial)
                .frame(width: 280, height: 280)
                .shadow(color: .black.opacity(0.08), radius: 24, y: 12)
            
            ForEach(0..<36) { index in
                Rectangle()
                    .fill(index % 9 == 0 ? accentColor : Color.secondary.opacity(0.3))
                    .frame(width: index % 9 == 0 ? 2.5 : 1.5, height: index % 9 == 0 ? 12 : 7)
                    .offset(y: -124)
                    .rotationEffect(.degrees(Double(index) * 10))
            }
            
            Circle()
                .stroke(isAligned ? accentColor : Color.clear, lineWidth: 3)
                .frame(width: 276, height: 276)
                .animation(.easeInOut(duration: 0.2), value: isAligned)
            
            // Puntatore a forma di bottiglia di vino
            VStack(spacing: 0) {
                WineBottleShape()
                    .fill(accentColor)
                    .frame(width: 26, height: 64)
                    .shadow(color: accentColor.opacity(0.35), radius: 8, y: 4)
                Spacer()
            }
            .frame(height: 235)
            .rotationEffect(.degrees(arrowAngle))
            .animation(.interpolatingSpring(stiffness: 180, damping: 22), value: arrowAngle)
            
            // Centro con sola distanza (senza testo "in linea d'aria")
            ZStack {
                if isSearching {
                    ProgressView()
                        .tint(accentColor)
                } else {
                    Text(formattedDistance)
                        .font(.system(size: 38, weight: .bold, design: .rounded))
                        .contentTransition(.numericText())
                }
            }
            .frame(width: 140, height: 140)
            .background(.regularMaterial, in: Circle())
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
