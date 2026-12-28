import SwiftUI

// How an entity reads on the TV: whether it's on, its color, its state in words, its symbol. No view code here, so all of
// it is unit-tested (HavenTests) and seen on every kind of entity by the simulated test (HavenUITests).

extension Double {
    /// A whole number, whatever Home Assistant sent: Int(_:) stops the app on "nan", "inf" or a huge value
    var whole: Int { isFinite ? Int(Swift.max(-9e15, Swift.min(9e15, rounded()))) : 0 }
}

extension Color {
    /// OKLCH, where equal lightness really looks equally light, whatever the hue
    static func oklch(_ l: Double, _ c: Double, _ h: Double) -> Color {
        let a = c * cos(h * .pi / 180), b = c * sin(h * .pi / 180)
        let l1 = pow(l + 0.3963377774 * a + 0.2158037573 * b, 3)
        let m1 = pow(l - 0.1055613458 * a - 0.0638541728 * b, 3)
        let s1 = pow(l - 0.0894841775 * a - 1.2914855480 * b, 3)
        let r = 4.0767416621 * l1 - 3.3077115913 * m1 + 0.2309699292 * s1
        let g = -1.2684380046 * l1 + 2.6097574011 * m1 - 0.3413193965 * s1
        let u = -0.0041960863 * l1 - 0.7034186147 * m1 + 1.7076147010 * s1
        func gamma(_ x: Double) -> Double { x <= 0.0031308 ? max(0, 12.92 * x) : min(1, 1.055 * pow(x, 1 / 2.4) - 0.055) }
        return Color(.sRGB, red: gamma(r), green: gamma(g), blue: gamma(u), opacity: 1)
    }
}

enum Look {
    /// nothing can be done with it right now
    static func gone(_ e: EntityState?) -> Bool { e == nil || e?.state == "unavailable" }

    static func isOn(domain: String, state: String) -> Bool {
        if ["", "unavailable", "unknown"].contains(state) { return false }
        switch domain {
        case "climate", "water_heater": return state != "off"
        case "cover", "valve": return state != "closed"
        case "lock": return state != "locked"
        case "alarm_control_panel": return state != "disarmed"
        case "person", "device_tracker": return state != "not_home"
        case "media_player": return ["on", "playing", "buffering"].contains(state)
        case "vacuum": return ["cleaning", "returning"].contains(state)
        case "lawn_mower": return ["mowing", "returning"].contains(state)
        case "timer": return state == "active"
        case "scene", "button", "input_button", "sensor": return false
        default: return state == "on"
        }
    }

    /// Home Assistant's color names -> hue (OKLCH); one lightness and strength for all, so no tile shouts
    private static let hues: [String: Double] = [
        "red": 25, "deep-orange": 42, "orange": 60, "amber": 80, "yellow": 95, "lime": 122, "light-green": 136, "green": 152,
        "teal": 182, "cyan": 208, "light-blue": 232, "blue": 256, "indigo": 274, "primary": 285, "accent": 285, "deep-purple": 292,
        "purple": 306, "pink": 352, "brown": 55, "blue-grey": 240,
    ]
    static func color(_ name: String?, domain: String) -> Color {
        if let n = name, let h = hues[n] { return .oklch(0.78, n == "brown" || n == "blue-grey" ? 0.05 : 0.13, h) }
        if let n = name, ["grey", "light-grey", "dark-grey", "disabled", "white", "black"].contains(n) { return .oklch(0.82, 0, 0) }
        if let n = name, let c = hex(n) { return c }
        switch domain {
        case "light": return .oklch(0.82, 0.13, 78)
        case "climate", "fan", "humidifier", "water_heater": return .oklch(0.78, 0.13, 232)
        case "media_player": return .oklch(0.76, 0.12, 275)
        default: return Theme.accent
        }
    }
    /// a light that has a color is drawn in it (as Home Assistant's own tiles do), lifted so a deep blue still reads
    static func color(_ name: String?, domain: String, _ e: EntityState?) -> Color {
        if name == nil || name == "state", domain == "light", let rgb = e?.attributes["rgb_color"] as? [Any], rgb.count == 3 {
            let v = rgb.map { min(255, max(0, ($0 as? NSNumber)?.doubleValue ?? 0)) }
            if let top = v.max(), top > 0 {
                let x = v.map { ($0 / top) * 0.8 + 0.2 }
                return Color(.sRGB, red: x[0], green: x[1], blue: x[2], opacity: 1)
            }
        }
        return color(name, domain: domain)
    }
    private static func hex(_ s: String) -> Color? {
        guard s.hasPrefix("#"), s.count == 7, let v = UInt32(s.dropFirst(), radix: 16) else { return nil }
        return Color(.sRGB, red: Double(v >> 16 & 0xff) / 255, green: Double(v >> 8 & 0xff) / 255, blue: Double(v & 0xff) / 255, opacity: 1)
    }

    // MARK: words

    /// "low_mid" -> "Low mid"; anything with capitals of its own ("LTE", "iPhone") stays as it is
    static func words(_ s: String) -> String {
        let t = s.replacingOccurrences(of: "_", with: " ")
        return t == t.lowercased() ? t.prefix(1).uppercased() + t.dropFirst() : t
    }

    /// 24 -> "24", 24.43 -> "24.4", 0.046 -> "0.05", 12345 kWh -> "12,345 kWh"
    static func number(_ n: Double, unit: String = "") -> String {
        guard n.isFinite else { return "—" }
        let digits = abs(n) >= 100 ? 0 : (abs(n) >= 1 ? 1 : 2)
        let p = pow(10.0, Double(digits))
        let r = (n * p).rounded() / p, v = r == 0 ? 0 : r          // never "-0"
        let f = FloatingPointFormatStyle<Double>().precision(.fractionLength(0...digits))
        let t = unit.isEmpty ? v.formatted(f.grouping(.never)) : v.formatted(f)
        return unit.isEmpty ? t : (unit == "%" || unit.hasPrefix("°") ? "\(t)\(unit)" : "\(t) \(unit)")
    }

    private static let iso: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
    private static let isoPlain = ISO8601DateFormatter()
    static func date(_ s: String?) -> Date? { s.flatMap { iso.date(from: $0) ?? isoPlain.date(from: $0) } }

    /// "3 hours ago", "in 20 minutes", "tomorrow"
    static func when(_ d: Date, now: Date = Date()) -> String {
        if abs(d.timeIntervalSince(now)) < 60 { return "Now" }
        let f = RelativeDateTimeFormatter(); f.unitsStyle = .short; f.dateTimeStyle = .named
        return words(f.localizedString(for: d, relativeTo: now))
    }

    /// binary sensors by what they watch: (on, off)
    private static let binary: [String: (String, String)] = [
        "battery": ("Low", "Normal"), "battery_charging": ("Charging", "Not charging"), "cold": ("Cold", "Normal"), "heat": ("Hot", "Normal"),
        "connectivity": ("Connected", "Disconnected"), "door": ("Open", "Closed"), "garage_door": ("Open", "Closed"), "opening": ("Open", "Closed"),
        "window": ("Open", "Closed"), "light": ("Light", "No light"), "lock": ("Unlocked", "Locked"), "moisture": ("Wet", "Dry"),
        "moving": ("Moving", "Not moving"), "plug": ("Plugged in", "Unplugged"), "power": ("Power", "No power"), "presence": ("Home", "Away"),
        "problem": ("Problem", "OK"), "running": ("Running", "Not running"), "safety": ("Unsafe", "Safe"), "update": ("Update available", "Up to date"),
        "carbon_monoxide": ("Detected", "Clear"), "gas": ("Detected", "Clear"), "motion": ("Detected", "Clear"), "occupancy": ("Detected", "Clear"),
        "smoke": ("Detected", "Clear"), "sound": ("Detected", "Clear"), "tamper": ("Detected", "Clear"), "vibration": ("Detected", "Clear"),
    ]

    static func stateText(_ e: EntityState?, domain: String) -> String {
        guard let e else { return "Not found" }
        let s = e.state
        let num = { (k: String) -> Double? in (e.attributes[k] as? NSNumber)?.doubleValue }
        if s == "unavailable" { return "Unavailable" }
        // what these do, not their state (it's when they were last used - "unknown" for one that never was)
        switch domain {
        case "script": return s == "on" ? "Running" : "Run"
        case "scene": return "Activate"
        case "button", "input_button": return "Press"
        default: break
        }
        if s == "unknown" || s.isEmpty { return "—" }
        let unit: String = e.attr("unit_of_measurement") ?? ""
        switch domain {
        case "sensor", "number", "input_number", "counter":
            let dc: String = e.attr("device_class") ?? ""
            if dc == "timestamp", let d = date(s) { return when(d) }
            if dc == "date", let d = date(s + "T12:00:00Z") { return d.formatted(.dateTime.month(.abbreviated).day()) }
            if let n = Double(s) { return number(n, unit: unit) }
            return words(s)
        case "event": return date(s).map { when($0) } ?? words(s)
        case "binary_sensor":
            let w = binary[e.attr("device_class") ?? ""] ?? ("On", "Off")
            return s == "on" ? w.0 : w.1
        case "light":
            if s == "on", let b = num("brightness") { return "\(max(1, (b / 255 * 100).whole))%" }
            return words(s)
        case "humidifier":
            let m: String = e.attr("mode") ?? ""
            return s == "on" ? (m.isEmpty ? "On" : words(m)) : words(s)
        case "fan":
            let p: String = e.attr("preset_mode") ?? ""
            if s == "on", p.isEmpty, let v = num("percentage") { return "\(v.whole)%" }
            return s == "on" ? (p.isEmpty ? "On" : words(p)) : words(s)
        case "climate", "water_heater":
            return [words(s), num("current_temperature").map { number($0) + "°" }].compactMap { $0 }.joined(separator: " · ")
        case "cover", "valve":
            if s == "open", let p = num("current_position"), p > 0, p < 100 { return "Open · \(p.whole)%" }
            return words(s)
        case "person", "device_tracker": return s == "not_home" ? "Away" : words(s)
        case "update": return s == "on" ? "Update available" : "Up to date"
        case "weather": return condition(s)
        case "input_datetime":
            let p = s.split(separator: " ")
            guard let t = p.last?.split(separator: ":"), t.count >= 2, let h = Int(t[0]), let m = Int(t[1]),
                  let d = Calendar.current.date(bySettingHour: h, minute: m, second: 0, of: Date()) else { return s }
            let time = d.formatted(date: .omitted, time: .shortened)
            guard p.count == 2, let day = date(String(p[0]) + "T12:00:00Z") else { return time }
            return day.formatted(.dateTime.month(.abbreviated).day()) + ", " + time
        case "input_text", "text": return s
        default: return words(s)
        }
    }

    /// a weather condition in words
    static func condition(_ s: String) -> String {
        if ["", "unavailable", "unknown"].contains(s) { return "Unavailable" }
        let t = ["partlycloudy": "partly cloudy", "clear-night": "clear", "lightning-rainy": "thunderstorms", "snowy-rainy": "sleet",
                 "windy-variant": "windy and cloudy", "exceptional": "severe weather"][s] ?? s
        return t.prefix(1).uppercased() + t.dropFirst()
    }
}

/// what a media player can do (Home Assistant's supported_features): asking for anything else is refused
enum Player {
    static let pause = 1, volumeSet = 4, previous = 16, next = 32, turnOn = 128, turnOff = 256, volumeStep = 1024, source = 2048, play = 16384
    static func can(_ e: EntityState?, _ any: Int) -> Bool {
        guard let f = (e?.attributes["supported_features"] as? NSNumber)?.intValue else { return true }       // it doesn't say
        return f & any != 0
    }
}

// MARK: - icons (Home Assistant's mdi: names -> SF Symbols; a test checks that every one of them exists)

enum Icons {
    static let mdi: [String: String] = [
        "home": "house.fill", "television": "tv", "lightbulb": "lightbulb.fill", "lightbulb-group": "lightbulb.2.fill",
        "spotify": "music.note", "apple": "appletv.fill", "speaker": "hifispeaker.fill", "air-conditioner": "air.conditioner.horizontal.fill",
        "fan": "fan.fill", "thermometer": "thermometer.medium", "water-percent": "humidity.fill", "sleep": "moon.zzz.fill",
        "power": "power", "microphone-off": "mic.slash.fill", "microphone": "mic.fill", "palette": "paintpalette.fill",
        "monitor-off": "display", "weather-partly-cloudy": "cloud.sun.fill", "television-ambient-light": "sparkles.tv",
        "message-text-outline": "text.bubble", "television-guide": "rectangle.on.rectangle", "bell-ring-outline": "bell.badge",
        "cellphone-message": "iphone.radiowaves.left.and.right", "air-filter": "aqi.medium", "air-purifier": "air.purifier.fill",
        "heart-pulse": "heart.text.square", "lightbulb-group-off": "lightbulb.slash.fill", "lightbulb-off": "lightbulb.slash.fill", "radiator": "heater.vertical.fill",
        "ceiling-light-multiple": "lamp.ceiling.fill", "ceiling-light-multiple-outline": "lamp.ceiling", "cellphone-check": "iphone.gen3",
        "creation": "sparkles", "sofa": "sofa.fill", "desk": "desktopcomputer", "led-strip-variant": "light.strip.2.fill",
        "ceiling-light": "lamp.ceiling.fill", "floor-lamp": "lamp.floor.fill", "desk-lamp": "lamp.desk.fill", "lamp": "lamp.table.fill",
        "brightness-5": "sun.max.fill", "motion-sensor": "figure.walk.motion", "flash": "bolt.fill", "lightning-bolt": "bolt.fill",
        "door": "door.left.hand.closed", "door-open": "door.left.hand.open", "garage": "door.garage.closed", "lock": "lock.fill", "bed": "bed.double.fill",
        "robot-vacuum": "circle.dashed", "washing-machine": "washer.fill", "fridge": "refrigerator.fill", "coffee": "cup.and.saucer.fill",
        "gamepad-variant": "gamecontroller.fill", "controller-classic": "gamecontroller.fill", "music": "music.note", "play": "play.fill", "pause": "pause.fill",
        "wifi": "wifi", "server": "server.rack", "laptop": "laptopcomputer", "monitor": "display", "bell": "bell.fill", "cog": "gearshape.fill",
        "clock": "clock.fill", "calendar": "calendar", "car": "car.fill", "camera": "camera.fill", "cctv": "video.fill", "fire": "flame.fill",
        "snowflake": "snowflake", "snowflake-off": "snowflake.slash", "water": "drop.fill", "leaf": "leaf.fill", "phone": "phone.fill", "cellphone": "iphone.gen3", "battery": "battery.100percent",
        "projector": "videoprojector.fill", "blinds": "blinds.horizontal.closed", "curtains": "curtains.closed", "heart": "heart.fill", "star": "star.fill",
    ]
    /// kinds of entity with one symbol, whatever their state
    static let domains: [String: String] = [
        "light": "lightbulb.fill", "script": "play.circle.fill", "scene": "theatermask.and.paintbrush.fill",     // (the sparkle is the AI summaries' mark)
        "button": "button.programmable", "input_button": "button.programmable", "switch": "switch.2", "input_boolean": "switch.2",
        "fan": "fan.fill", "humidifier": "humidifier.and.droplets.fill", "climate": "thermometer.medium", "water_heater": "heater.vertical.fill",
        "media_player": "play.rectangle.fill", "vacuum": "circle.dashed", "lawn_mower": "leaf.fill", "person": "person.fill", "device_tracker": "location.fill",
        "timer": "timer", "counter": "number", "select": "list.bullet", "input_select": "list.bullet", "number": "slider.horizontal.3",
        "input_number": "slider.horizontal.3", "input_text": "character.cursor.ibeam", "text": "character.cursor.ibeam", "input_datetime": "calendar.badge.clock",
        "todo": "checklist", "calendar": "calendar", "update": "arrow.down.circle.fill", "siren": "light.beacon.max.fill", "camera": "video.fill",
        "weather": "cloud.sun.fill", "sun": "sun.horizon.fill", "automation": "gearshape.2.fill", "remote": "av.remote.fill", "event": "bell.badge",
        "group": "square.stack.3d.up.fill", "zone": "mappin.circle.fill", "valve": "spigot.fill", "alarm_control_panel": "shield.fill", "image": "photo.fill",
    ]
    static let sensors: [String: String] = [
        "temperature": "thermometer.medium", "humidity": "humidity.fill", "moisture": "drop.fill", "illuminance": "sun.max.fill",
        "pm25": "aqi.medium", "pm10": "aqi.medium", "pm1": "aqi.medium", "aqi": "aqi.medium", "carbon_dioxide": "carbon.dioxide.cloud.fill",
        "carbon_monoxide": "carbon.monoxide.cloud.fill", "volatile_organic_compounds": "aqi.medium", "energy": "bolt.fill", "power": "bolt.fill",
        "current": "bolt.fill", "voltage": "bolt.fill", "battery": "battery.75percent", "timestamp": "clock.fill", "duration": "hourglass", "date": "calendar",
        "signal_strength": "antenna.radiowaves.left.and.right", "pressure": "gauge.with.dots.needle.50percent", "atmospheric_pressure": "gauge.with.dots.needle.50percent",
        "wind_speed": "wind", "distance": "ruler.fill", "speed": "speedometer", "water": "drop.fill", "gas": "flame.fill", "monetary": "banknote.fill",
        "data_size": "internaldrive.fill", "data_rate": "arrow.up.arrow.down", "weight": "scalemass.fill", "sound_pressure": "waveform",
    ]
    /// (on, off)
    static let binary: [String: (String, String)] = [
        "occupancy": ("figure.stand", "figure.stand.line.dotted.figure.stand"), "motion": ("figure.walk.motion", "figure.stand"),
        "presence": ("house.fill", "house"), "door": ("door.left.hand.open", "door.left.hand.closed"), "opening": ("door.left.hand.open", "door.left.hand.closed"),
        "window": ("window.vertical.open", "window.vertical.closed"), "garage_door": ("door.garage.open", "door.garage.closed"),
        "battery": ("battery.25percent", "battery.100percent"), "battery_charging": ("battery.100percent.bolt", "battery.100percent"),
        "connectivity": ("wifi", "wifi.slash"), "lock": ("lock.open.fill", "lock.fill"), "moisture": ("drop.fill", "drop"),
        "smoke": ("smoke.fill", "smoke"), "gas": ("flame.fill", "flame"), "carbon_monoxide": ("carbon.monoxide.cloud.fill", "carbon.monoxide.cloud"),
        "problem": ("exclamationmark.triangle.fill", "checkmark.circle"), "safety": ("exclamationmark.triangle.fill", "checkmark.shield"),
        "plug": ("powerplug.fill", "powerplug"), "power": ("powerplug.fill", "powerplug"), "running": ("play.circle.fill", "stop.circle"),
        "heat": ("thermometer.sun.fill", "thermometer.medium"), "cold": ("thermometer.snowflake", "thermometer.medium"), "light": ("sun.max.fill", "sun.max"),
        "sound": ("waveform", "waveform.slash"), "vibration": ("iphone.radiowaves.left.and.right", "iphone.gen3"), "update": ("arrow.down.circle.fill", "checkmark.circle"),
        "tamper": ("exclamationmark.triangle.fill", "checkmark.shield"), "moving": ("figure.walk.motion", "figure.stand"),
    ]
    static let others = ["lock.fill", "lock.open.fill", "circle.dotted", "gauge.with.dots.needle.33percent", "circle.grid.2x2.fill",
                         "door.garage.open", "door.garage.closed", "blinds.horizontal.open", "blinds.horizontal.closed"]

    static func sf(_ icon: String, domain: String, deviceClass: String? = nil, state: String = "") -> String {
        if icon.hasPrefix("mdi:"), let s = mdi[String(icon.dropFirst(4))] { return s }
        switch domain {
        case "lock": return state == "locked" ? "lock.fill" : "lock.open.fill"
        case "cover":
            let open = state != "closed"
            if ["garage", "gate", "door"].contains(deviceClass ?? "") { return open ? "door.garage.open" : "door.garage.closed" }
            return open ? "blinds.horizontal.open" : "blinds.horizontal.closed"
        case "binary_sensor":
            guard let p = binary[deviceClass ?? ""] else { return "circle.dotted" }
            return state == "on" ? p.0 : p.1
        case "sensor": return sensors[deviceClass ?? ""] ?? "gauge.with.dots.needle.33percent"
        default: return domains[domain] ?? "circle.grid.2x2.fill"
        }
    }
}
