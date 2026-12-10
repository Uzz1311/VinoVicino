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

// MARK: - Contesto Legale Territoriale (Svizzera & Italia)
struct RegionalAlcoholPolicy {
    enum Country {
        case switzerland
        case italy
        case other
    }
    
    let country: Country
    let swissCantonCode: String? // Es. "TI", "GE", "VD", "FR", "NE", "ZH", "BE"...
    
    /// Verifica se la vendita per ASPORTO (bottiglia) è consentita in questo momento nel Cantone/Paese
    func isTakeawayAllowedNow(category: SpotCategory, isMotorway: Bool, at date: Date = Date()) -> (allowed: Bool, note: String?) {
        let cal = Calendar.current
        let hour = cal.component(.hour, from: date)
        
        switch country {
        case .switzerland:
            // Nelle aree di servizio autostradali svizzere la vendita di alcolici è vietata per legge federale
            if isMotorway {
                return (false, nil)
            }
            
            switch swissCantonCode {
            case "GE":
                // Ginevra: divieto asporto 21:00 - 07:00
                if hour >= 21 || hour < 7 {
                    return (false, nil)
                }
            case "VD":
                // Vaud: divieto asporto birra e superalcolici 21:00 - 06:00
                if hour >= 21 || hour < 6 {
                    return (false, nil)
                }
            case "FR":
                // Friburgo: divieto asporto dalle 22:00 alle 06:00
                if hour >= 22 || hour < 6 {
                    return (false, nil)
                }
            case "NE":
                // Neuchâtel: superalcolici vietati prima delle 09:00 e dopo le 19:00 (vino/birra consentiti)
                if hour >= 19 || hour < 9 {
                    return (true, "Solo vino/birra (no superalcolici dopo le 19:00)")
                }
            default:
                break
            }
            return (true, nil)
            
        case .italy:
            if category == .vendingMachine {
                // Distributori automatici: divieto assoluto 24:00 - 07:00
                if hour < 7 {
                    return (false, nil)
                }
            } else if category == .convenience || category == .kiosk {
                // Esercizi di vicinato / minimarket: divieto asporto 24:00 - 06:00
                if hour < 6 {
                    return (false, nil)
                }
            } else if category == .fuelStation && isMotorway {
                // Aree di servizio autostradali IT: no superalcolici 22:00 - 06:00
                if hour >= 22 || hour < 6 {
                    return (true, "Autostrada: solo birra/vino (no superalcolici 22–06)")
                }
            }
            return (true, nil)
            
        case .other:
            return (true, nil)
        }
    }
    
    /// Verifica se la somministrazione al BAR / PUB / CLUB è consentita in questo momento
    func isOnPremiseBarAllowedNow(at date: Date = Date()) -> Bool {
        let hour = Calendar.current.component(.hour, from: date)
        if country == .italy {
            // Italia: divieto assoluto somministrazione 03:00 - 06:00
            if hour >= 3 && hour < 6 {
                return false
            }
        }
        return true
    }
}

enum SpotCategory {
    case supermarket
    case stationShop
    case fuelStation
    case convenience
    case kiosk
    case vendingMachine
    case barPubClub
}

// MARK: - Parser Orari OpenStreetMap (Svizzera & Italia)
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
        if upper == "24/7" || upper.contains("24/7") {
            return EvaluationResult(isOpenNow: true, matchedInterval: "Aperto 24/7")
        }
        
        let cal = Calendar.current
        let weekday = cal.component(.weekday, from: date) // 1=Dom, 2=Lun ... 7=Sab
        let previousWeekday = weekday == 1 ? 7 : weekday - 1
        let hour = cal.component(.hour, from: date)
        let minute = cal.component(.minute, from: date)
        let currentMinutes = hour * 60 + minute
        
        let dayMap: [String: Int] = [
            "SU": 1, "SUN": 1, "DOM": 1, "SO": 1, "SON": 1, "DIM": 1,
            "MO": 2, "MON": 2, "LUN": 2, "LU": 2, "DI": 2, "LUNDI": 2,
            "TU": 3, "TUE": 3, "MAR": 3, "MA": 3, "MI": 3, "MARDI": 3,
            "WE": 4, "WED": 4, "MER": 4, "ME": 4, "DO": 4, "MERCREDI": 4,
            "TH": 5, "THU": 5, "GIO": 5, "GI": 5, "FR": 5, "JEUDI": 5,
            "FR": 6, "FRI": 6, "VEN": 6, "VE": 6, "SA": 6, "VENDREDI": 6,
            "SA": 7, "SAT": 7, "SAB": 7, "SA": 7, "SAMEDI": 7
        ]
        
        let rules = upper.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        var finalState: Bool? = nil
        var activeInterval: String? = nil
        
        let timePattern = #"(\d{1,2})[:.](\d{2})\s*[-–]\s*(\d{1,2})[:.](\d{2})"#
        guard let regex = try? NSRegularExpression(pattern: timePattern) else {
            return EvaluationResult(isOpenNow: false, matchedInterval: nil)
        }
        
        for rule in rules {
            if rule.hasPrefix("PH") { continue }
            
            let isClosedRule = rule.contains("OFF") || rule.contains("CLOSED") || rule.contains("CHIUSO") || rule.contains("GESCHLOSSEN")
            let nsRule = rule as NSString
            let matches = regex.matches(in: rule, range: NSRange(location: 0, length: nsRule.length))
            
            let prefixEnd = matches.first?.range.location ?? nsRule.length
            let prefix = nsRule.substring(with: NSRange(location: 0, length: prefixEnd))
            
            let appliesToday = dayRangeMatches(prefix: prefix, weekday: weekday, dayMap: dayMap)
            let appliesYesterday = dayRangeMatches(prefix: prefix, weekday: previousWeekday, dayMap: dayMap)
            
            if isClosedRule {
                if appliesToday {
                    finalState = false
                    activeInterval = nil
                }
                continue
            }
            
            if matches.isEmpty { continue }
            
            if appliesToday {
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
                        if currentMinutes >= startMin {
                            openInThisRule = true
                            activeInterval = "Aperto (\(slotText))"
                        }
                    }
                }
                finalState = openInThisRule
            } else if appliesYesterday {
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
        let cleaned = prefix
            .replacingOccurrences(of: "PH", with: "")
            .trimmingCharacters(in: CharacterSet.letters.inverted)
        
        if cleaned.isEmpty { return true }
        
        let tokens = cleaned.split(whereSeparator: { !$0.isLetter && $0 != "-" })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        
        if tokens.isEmpty { return true }
        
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

// MARK: - Manager Posizione, Bussola & Ricerca CH / IT
@MainActor
final class LocationCompassManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var userLocation: CLLocation?
    @Published var headingDegrees: Double = 0
    @Published var nearestSpot: AlcoholSpot?
    @Published var isSearching: Bool = false
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published var statusMessage: String = "Ricerca punto vendita aperto..."
    
    private let manager = CLLocationManager()
    private let geocoder = CLGeocoder()
    private var lastSearchLocation: CLLocation?
    private var cachedPolicy = RegionalAlcoholPolicy(country: .switzerland, swissCantonCode: nil)
    private let hapticGenerator = UIImpactFeedbackGenerator(style: .light)
    private var wasAligned = false
    
    private static let formEncodedAllowed: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._* ")
        return allowed
    }()
    
    private static let overpassEndpoints = [
        "https://overpass-api.de/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter"
    ]
    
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
    
    private func resolveRegionalPolicy(for location: CLLocation) async -> RegionalAlcoholPolicy {
        do {
            let placemarks = try await geocoder.reverseGeocodeLocation(location)
            if let pm = placemarks.first {
                let iso = pm.isoCountryCode?.uppercased()
                if iso == "CH" {
                    let canton = pm.administrativeArea?.uppercased()
                    return RegionalAlcoholPolicy(country: .switzerland, swissCantonCode: canton)
                } else if iso == "IT" {
                    return RegionalAlcoholPolicy(country: .italy, swissCantonCode: nil)
                }
            }
        } catch {
            // Fallback su coordinate approssimative se geocoding offline
        }
        return cachedPolicy
    }
    
    func findNearestAlcoholSpot() async {
        guard let currentLoc = userLocation else { return }
        isSearching = true
        lastSearchLocation = currentLoc
        cachedPolicy = await resolveRegionalPolicy(for: currentLoc)
        
        let radii = [3000, 10000]
        var foundSpots: [AlcoholSpot] = []
        var hadNetworkError = false
        
        for radius in radii {
            let result = await queryOverpass(around: currentLoc, radiusMeters: radius, policy: cachedPolicy)
            if let spots = result.spots {
                if !spots.isEmpty {
                    foundSpots = spots
                    hadNetworkError = false
                    break
                }
            } else {
                hadNetworkError = true
            }
        }
        
        self.nearestSpot = foundSpots.first
        if let first = foundSpots.first {
            self.statusMessage = first.todayHoursSummary
        } else if hadNetworkError {
            self.statusMessage = "Errore connessione dati orari"
        } else {
            self.statusMessage = "Nessun punto vendita aperto entro 10 km"
        }
        self.isSearching = false
    }
    
    private func queryOverpass(around currentLoc: CLLocation, radiusMeters: Int, policy: RegionalAlcoholPolicy) async -> (spots: [AlcoholSpot]?, error: Bool) {
        let lat = currentLoc.coordinate.latitude
        let lon = currentLoc.coordinate.longitude
        
        // Cerca supermercati, minimarket, chioschi, benzinai, distributori e bar/pub/club con opening_hours
        let overpassQuery = """
        [out:json][timeout:15];
        (
          node["amenity"~"^(bar|pub|biergarten|nightclub|fuel)$"]["opening_hours"](around:\(radiusMeters),\(lat),\(lon));
          way["amenity"~"^(bar|pub|biergarten|nightclub|fuel)$"]["opening_hours"](around:\(radiusMeters),\(lat),\(lon));
          node["shop"~"^(supermarket|convenience|kiosk|beverages)$"]["opening_hours"](around:\(radiusMeters),\(lat),\(lon));
          way["shop"~"^(supermarket|convenience|kiosk|beverages)$"]["opening_hours"](around:\(radiusMeters),\(lat),\(lon));
          node["vending"~"^(drinks|alcohol)$"](around:\(radiusMeters),\(lat),\(lon));
        );
        out center tags;
        """
        
        let encodedQuery = (overpassQuery.addingPercentEncoding(withAllowedCharacters: Self.formEncodedAllowed) ?? "")
            .replacingOccurrences(of: " ", with: "+")
        let bodyString = "data=\(encodedQuery)"
        
        for endpoint in Self.overpassEndpoints {
            guard let url = URL(string: endpoint) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = bodyString.data(using: .utf8)
            request.timeoutInterval = 15
            
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    continue
                }
                let parsed = try parseOverpassResponse(data: data, from: currentLoc, policy: policy)
                return (parsed, false)
            } catch {
                continue
            }
        }
        
        return (nil, true)
    }
    
    private func parseOverpassResponse(data: Data, from userLoc: CLLocation, policy: RegionalAlcoholPolicy) throws -> [AlcoholSpot] {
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
            
            // 1. Escludi esplicitamente ristoranti, pizzerie, café, enoteche e tabaccherie
            if let amenity = tags["amenity"], ["restaurant", "fast_food", "cafe", "ice_cream"].contains(amenity) {
                continue
            }
            if let shop = tags["shop"], ["alcohol", "wine", "tobacco", "e-cigarette"].contains(shop) {
                continue
            }
            if tags["craft"] == "winery" || tags["alcohol"] == "no" {
                continue
            }
            
            // 2. Escludi Migros standard (in Svizzera non vende alcolici), ma tieni Migrolino e VOI
            let rawName = (tags["name"] ?? tags["brand"] ?? "").lowercased()
            if rawName.contains("migros") && !rawName.contains("migrolino") {
                continue
            }
            
            // 3. Se stazione di servizio, escludi pompe automatiche senza shop
            if tags["amenity"] == "fuel" && tags["shop"] == nil && tags["self_service"] == "only" {
                continue
            }
            
            // Classifica la categoria
            guard let category = Self.classifyCategory(tags: tags) else { continue }
            
            // 4. Verifica orario di apertura reale
            let hoursSummary: String
            if category == .vendingMachine {
                // In Svizzera i distributori automatici di alcolici sono vietati
                if policy.country == .switzerland { continue }
                // In Italia i distributori H24 sono attivi solo 07:00 - 24:00
                if let oh = tags["opening_hours"] {
                    let eval = OpeningHoursEvaluator.evaluate(openingHours: oh)
                    guard eval.isOpenNow else { continue }
                    hoursSummary = eval.matchedInterval ?? "Aperto (07:00 - 24:00)"
                } else {
                    hoursSummary = "Distributore (07:00 - 24:00)"
                }
            } else {
                let eval = OpeningHoursEvaluator.evaluate(openingHours: tags["opening_hours"])
                guard eval.isOpenNow else { continue }
                hoursSummary = eval.matchedInterval ?? "Aperto ora"
            }
            
            // 5. Applica divieti cantonali (CH) o nazionali (IT)
            let isMotorway = Self.isMotorwayArea(tags: tags)
            var legalNote: String? = nil
            
            if category == .barPubClub {
                guard policy.isOnPremiseBarAllowedNow() else { continue }
            } else {
                let check = policy.isTakeawayAllowedNow(category: category, isMotorway: isMotorway)
                guard check.allowed else { continue }
                legalNote = check.note
            }
            
            let name = tags["name"] ?? tags["brand"] ?? tags["operator"] ?? Self.defaultName(category: category)
            let coord = CLLocationCoordinate2D(latitude: cLat, longitude: cLon)
            let spotLoc = CLLocation(latitude: cLat, longitude: cLon)
            let dist = userLoc.distance(from: spotLoc)
            
            let street = tags["addr:street"]
            let houseNumber = tags["addr:housenumber"]
            let city = tags["addr:city"]
            let addressParts = [street, houseNumber, city].compactMap { $0 }
            let address = addressParts.isEmpty ? nil : addressParts.joined(separator: " ")
            
            let finalStatus = legalNote != nil ? "\(hoursSummary) · \(legalNote!)" : hoursSummary
            
            results.append(AlcoholSpot(
                id: "\(el.id)",
                name: name,
                categoryLabel: Self.describeCategory(category: category),
                address: address,
                coordinate: coord,
                distanceMeters: dist,
                todayHoursSummary: finalStatus
            ))
        }
        
        results.sort { $0.distanceMeters < $1.distanceMeters }
        return results
    }
    
    func openInAppleMaps() {
        guard let target = nearestSpot else { return }
        let placemark = MKPlacemark(coordinate: target.coordinate)
        let mapItem = MKMapItem(placemark: placemark)
        mapItem.name = target.name
        mapItem.openInMaps(launchOptions: [
            MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeDriving
        ])
    }
    
    private static func isMotorwayArea(tags: [String: String]) -> Bool {
        if tags["highway"] == "services" || tags["highway"] == "rest_area" || tags["motorway"] == "yes" {
            return true
        }
        let combined = "\(tags["name"] ?? "") \(tags["brand"] ?? "") \(tags["addr:street"] ?? "")".lowercased()
        return combined.contains("autostrad") || combined.contains("autogrill") || combined.contains("autobahn") || combined.contains("autoroute") || combined.contains("area di servizio")
    }
    
    private static func classifyCategory(tags: [String: String]) -> SpotCategory? {
        if tags["vending"] != nil {
            return .vendingMachine
        }
        if tags["amenity"] == "fuel" {
            return .fuelStation
        }
        if let shop = tags["shop"] {
            switch shop {
            case "supermarket":
                return .supermarket
            case "convenience", "beverages":
                let railway = tags["railway"] != nil || tags["public_transport"] != nil || tags["aeroway"] != nil
                return railway ? .stationShop : .convenience
            case "kiosk":
                return .kiosk
            default:
                return nil
            }
        }
        if let amenity = tags["amenity"] {
            switch amenity {
            case "bar", "pub", "biergarten", "nightclub":
                return .barPubClub
            default:
                return nil
            }
        }
        return nil
    }
    
    private static func defaultName(category: SpotCategory) -> String {
        switch category {
        case .supermarket: return "Supermercato"
        case .stationShop: return "Shop stazione"
        case .fuelStation: return "Stazione di servizio"
        case .convenience: return "Minimarket"
        case .kiosk: return "Chiosco"
        case .vendingMachine: return "Distributore automatico"
        case .barPubClub: return "Bar / Locale"
        }
    }
    
    private static func describeCategory(category: SpotCategory) -> String {
        switch category {
        case .supermarket: return "Supermercato"
        case .stationShop: return "Shop stazione"
        case .fuelStation: return "Stazione di servizio"
        case .convenience: return "Minimarket"
        case .kiosk: return "Chiosco"
        case .vendingMachine: return "Distributore automatico"
        case .barPubClub: return "Bar / Pub / Locale"
        }
    }
}
