import AppKit

// ── Layout (compile-time constants) ───────────────────────────────────────────
let ledSize     = 2
let ledGap      = 1
let ledRows     = 8
let paddingH    = 4
let paddingV    = 0
let colsPerChar = 6   // 5 Pixel + 1 Abstandsspalte

let colW = ledSize + ledGap
let rowH = ledSize + ledGap
let imgH = ledRows * rowH - ledGap + paddingV * 2

// ── Farben ─────────────────────────────────────────────────────────────────────

func nsColor(_ c: LEDColor) -> NSColor {
    switch c {
    case .amber:  return NSColor(red: 1.0,  green: 0.55, blue: 0.0,  alpha: 1)
    case .green:  return NSColor(red: 0.0,  green: 1.0,  blue: 0.25, alpha: 1)
    case .red:    return NSColor(red: 1.0,  green: 0.1,  blue: 0.0,  alpha: 1)
    case .white:  return NSColor(red: 1.0,  green: 1.0,  blue: 1.0,  alpha: 1)
    case .yellow: return NSColor(red: 1.0,  green: 0.9,  blue: 0.0,  alpha: 1)
    case .black:  return NSColor(red: 0.0,  green: 0.0,  blue: 0.0,  alpha: 1)
    case .blue:   return NSColor(red: 0.25, green: 0.4,  blue: 1.0,  alpha: 1)
    }
}

let colorOff = NSColor(red: 0.15, green: 0.11, blue: 0.0, alpha: 1.0)

// Transparenter Modus — gesetzt aus Config beim Start
var renderTransparent = false
private let paddingTop  = 3
private let imgHtransparent = ledRows * rowH - ledGap + paddingTop

// Backing-Scale des Bildschirms mit der Menüleiste — gesetzt aus AppDelegate,
// aktualisiert bei Bildschirmwechsel. Ganzzahlig, damit das Punktraster scharf bleibt.
var renderScale = 2

// Transparentmodus: false = Template-Bild, die Menüleiste färbt selbst ein
// (hell/dunkel, Hervorhebung beim Klick) und Farben im Datenstrom sind wirkungslos.
// true = die Punkte werden in ihrer eigenen Farbe gezeichnet, also in der
// eingestellten Grundfarbe, die \c[…] pro Nachricht überschreiben darf.
var renderColoredTransparent = false

// ── Farben als fertige RGBA-Pixel ─────────────────────────────────────────────
//
// Little-Endian-Layout des Bitmaps: R | G<<8 | B<<16 | A<<24

private func packed(_ c: NSColor) -> UInt32 {
    let rgb = c.usingColorSpace(.deviceRGB) ?? c
    let r = UInt32(rgb.redComponent   * 255.0 + 0.5)
    let g = UInt32(rgb.greenComponent * 255.0 + 0.5)
    let b = UInt32(rgb.blueComponent  * 255.0 + 0.5)
    return r | (g << 8) | (b << 16) | (0xFF << 24)
}

private let packedOn: [LEDColor: UInt32] = {
    var t = [LEDColor: UInt32]()
    for c in LEDColor.allCases { t[c] = packed(nsColor(c)) }
    return t
}()

private let packedOff        = packed(colorOff)
private let packedBlack      = packed(.black)
private let packedTemplate: UInt32 = 0xFF00_0000   // Schwarz, deckend — Template nutzt nur Alpha
private let packedClear:    UInt32 = 0

/// Blends two opaque pixels: level 0 gives `off`, 255 gives `on`.
private func mix(_ off: UInt32, _ on: UInt32, _ level: Int) -> UInt32 {
    if level >= 255 { return on }
    if level <= 0   { return off }
    var out: UInt32 = 0xFF00_0000
    for shift in [0, 8, 16] as [UInt32] {
        let a = Int((off >> shift) & 0xFF), b = Int((on >> shift) & 0xFF)
        out |= UInt32(a + (b - a) * level / 255) << shift
    }
    return out
}

/// Scales a pixel to `level` as premultiplied alpha (for transparent styles).
private func fade(_ v: UInt32, _ level: Int) -> UInt32 {
    if level >= 255 { return v }
    var out = UInt32(level) << 24
    for shift in [0, 8, 16] as [UInt32] {
        out |= UInt32(Int((v >> shift) & 0xFF) * level / 255) << shift
    }
    return out
}

// ── Hilfsfunktionen ────────────────────────────────────────────────────────────

func imgWidth(displayWidth: Int) -> Int {
    displayWidth * colsPerChar * colW + paddingH * 2
}

func visCols(displayWidth: Int) -> Int {
    displayWidth * colsPerChar
}

// ── Frame-Rendering ────────────────────────────────────────────────────────────
//
// Die Punkte werden direkt in einen RGBA-Puffer geschrieben statt als einzelne
// NSBezierPath-Rechtecke in einen lockFocus-Kontext. Bei Breite 20 sind das 960
// Rasterpunkte pro Frame, 20×/s — der Kontextaufbau und die Core-Graphics-Aufrufe
// dominierten die CPU-Last. Der Puffer ist klein (bei Breite 20 und 2× rund
// 34.000 Pixel), das Füllen ist ein reiner Speicher-Loop.
//
// Bit 0 eines Font-Bytes ist die oberste Zeile; im Bitmap läuft y von oben,
// darum y = yPad + bit * rowH (in der alten Zeichnung von unten gerechnet).

private func renderFrame(columns: [ColoredColumn], offset: Int, visibleCols: Int,
                         width: Int, height: Int, yPad: Int) -> NSImage {
    let s    = max(1, renderScale)
    let pw   = width  * s
    let ph   = height * s
    let size = NSSize(width: Double(width), height: Double(height))

    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                     pixelsWide: pw, pixelsHigh: ph,
                                     bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB,
                                     bytesPerRow: pw * 4, bitsPerPixel: 32),
          let base = rep.bitmapData
    else { return NSImage(size: size) }

    let px = UnsafeMutableRawPointer(base).bindMemory(to: UInt32.self, capacity: pw * ph)

    // Hintergrund
    let bg = renderTransparent ? packedClear : packedBlack
    if bg == 0 {
        memset(base, 0, pw * ph * 4)
    } else {
        for i in 0..<(pw * ph) { px[i] = bg }
    }

    // Punkte
    let dot = ledSize * s
    for ci in 0..<visibleCols {
        let si = offset + ci
        guard si >= 0, si < columns.count else { break }
        let col = columns[si]
        let x0  = (paddingH + ci * colW) * s
        for bit in 0..<ledRows {
            let lvl = col.level(bit)
            let v: UInt32
            if renderTransparent {
                guard lvl > 0 else { continue }     // unbeleuchtete Punkte bleiben transparent
                v = fade(renderColoredTransparent ? (packedOn[col.color] ?? packedTemplate)
                                                  : packedTemplate, lvl)
            } else {
                v = mix(packedOff, packedOn[col.color] ?? packedTemplate, lvl)
            }
            let y0 = (yPad + bit * rowH) * s
            for dy in 0..<dot {
                let row = (y0 + dy) * pw + x0
                for dx in 0..<dot { px[row + dx] = v }
            }
        }
    }

    rep.size = size
    let img = NSImage(size: size)
    img.addRepresentation(rep)
    // Nur ungefärbte Transparenz ist ein Template — sobald echte Farben im Bild
    // stehen, muss es so bleiben, wie es gezeichnet wurde.
    img.isTemplate = renderTransparent && !renderColoredTransparent
    return img
}

// ── Scroll-Frame ───────────────────────────────────────────────────────────────

func renderScrollFrame(columns: [ColoredColumn], offset: Int,
                       displayWidth: Int, blank: Bool = false) -> NSImage {
    renderFrame(columns:    columns,
                offset:     offset,
                visibleCols: blank ? 0 : visCols(displayWidth: displayWidth),
                width:      imgWidth(displayWidth: displayWidth),
                height:     renderTransparent ? imgHtransparent : imgH,
                yPad:       renderTransparent ? paddingTop : paddingV)
}

// ── Idle-Icon (< aus LED-Punkten) ─────────────────────────────────────────────
//
// With a badge, two more LED columns follow after a gap and light a 2×2 dot in
// the top rows: there are unseen recent messages.

func renderIdleIcon(color: LEDColor, badge: Bool = false, badgeColor: LEDColor = .red,
                    lead: [ColoredColumn]? = nil) -> NSImage {
    let glyph = FONT[Character("<")] ?? Array(repeating: 0, count: 5)
    var cols  = lead ?? glyph.prefix(5).map { ColoredColumn(value: $0, color: color) }
    if badge {
        cols.append(ColoredColumn(value: 0, color: color))
        cols += Array(repeating: ColoredColumn(value: 0x03, color: badgeColor), count: 2)
    }
    return renderFrame(columns:     cols,
                       offset:      0,
                       visibleCols: cols.count,
                       width:       paddingH * 2 + cols.count * colW - ledGap,
                       height:      renderTransparent ? imgHtransparent : imgH,
                       yPad:        renderTransparent ? paddingTop : paddingV)
}

// ── Standby-Frame (links-ausgerichtet, geclippt) ───────────────────────────────

func renderStandbyFrame(text: String, displayWidth: Int,
                        defaultColor: LEDColor,
                        customChars: [String: [UInt8]]) -> NSImage {
    let stream  = buildScrollStream(text: text, defaultColor: defaultColor,
                                    onClickCommand: nil, customChars: customChars)
    let clipped = Array(stream.columns.prefix(visCols(displayWidth: displayWidth)))
    return renderScrollFrame(columns: clipped, offset: 0, displayWidth: displayWidth)
}

// ── Pill style ─────────────────────────────────────────────────────────────────
//
// A black capsule that leaves the menu bar visible above and below it, like the
// system's Live Activity pill. The LEDs sit on a finer grid than the classic
// style (2 pt pitch instead of 3 pt) so all eight rows fit inside the capsule.
// Everything is computed in pixels so the grid stays sharp at any scale.

var renderPill = false

let pillHeight   = 22    // points, the status bar's own height
let pillPadX     = 7     // points between the cap and the first LED column

private struct PillGeometry {
    let s:      Int
    let pitch:  Int      // pixels from one LED to the next
    let dot:    Int      // LED edge in pixels
    let padX:   Int
    let padY:   Int
    let height: Int      // pixels

    init(scale: Int) {
        s      = max(1, scale)
        pitch  = 2 * s
        dot    = s >= 2 ? pitch - 1 : 1
        height = pillHeight * s
        let matrix = ledRows * pitch - (pitch - dot)
        // The font never lights the bottom row, so the text needs one pitch
        // more room above than the matrix does to look centred.
        padY   = (height - matrix + pitch) / 2
        padX   = pillPadX * s
    }

    func width(columns: Int) -> Int {
        let content = columns > 0 ? columns * pitch - (pitch - dot) : 0
        let w = padX * 2 + content
        return max(w, height)          // never narrower than a circle
    }
}

/// Width in points of a pill that shows `columns` LED columns.
func pillWidth(columns: Int) -> Double {
    let g = PillGeometry(scale: renderScale)
    return Double(g.width(columns: columns)) / Double(g.s)
}

private func dimmed(_ v: UInt32, _ f: Double) -> UInt32 {
    let r = UInt32(Double(v & 0xFF) * f)
    let g = UInt32(Double((v >> 8) & 0xFF) * f)
    let b = UInt32(Double((v >> 16) & 0xFF) * f)
    return r | (g << 8) | (b << 16) | (0xFF << 24)
}

private let packedOnDim: [LEDColor: UInt32] = {
    var t = [LEDColor: UInt32]()
    for (c, v) in packedOn { t[c] = c == .black ? packed(NSColor(white: 0.12, alpha: 1)) : dimmed(v, 0.14) }
    return t
}()

/// Renders a pill. `columns` are drawn from `offset`, `visibleCols` wide;
/// `widthCols` sets the capsule width (it may differ while opening or closing,
/// then the LED area is clipped to the capsule and right-aligned).
func renderPillFrame(columns: [ColoredColumn], offset: Int, visibleCols: Int,
                     widthCols: Int, blank: Bool = false) -> NSImage {
    let g    = PillGeometry(scale: renderScale)
    let pw   = g.width(columns: widthCols)
    let ph   = g.height
    let size = NSSize(width: Double(pw) / Double(g.s), height: Double(ph) / Double(g.s))

    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                     pixelsWide: pw, pixelsHigh: ph,
                                     bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB,
                                     bytesPerRow: pw * 4, bitsPerPixel: 32),
          let base = rep.bitmapData
    else { return NSImage(size: size) }
    let px = UnsafeMutableRawPointer(base).bindMemory(to: UInt32.self, capacity: pw * ph)

    // Capsule: black, edges antialiased by pixel coverage (premultiplied, so
    // black with alpha a is just the alpha byte).
    let r  = Double(ph) / 2
    for y in 0..<ph {
        let cy = Double(y) + 0.5
        for x in 0..<pw {
            let cx = Double(x) + 0.5
            let nx = min(max(cx, r), Double(pw) - r)          // nearest point on the spine
            let d  = ((cx - nx) * (cx - nx) + (cy - r) * (cy - r)).squareRoot()
            let a  = min(1, max(0, r - d + 0.5))
            px[y * pw + x] = UInt32(a * 255 + 0.5) << 24
        }
    }

    // LEDs, right-aligned inside the capsule
    let areaW   = pw - 2 * g.padX
    let fullW   = visibleCols * g.pitch - (g.pitch - g.dot)
    let shift   = fullW - areaW                               // > 0 while the pill is narrower
    for ci in 0..<visibleCols {
        let si = offset + ci
        guard si >= 0, si < columns.count else { break }
        let x0 = g.padX + ci * g.pitch - max(0, shift)
        guard x0 >= g.padX, x0 + g.dot <= pw - g.padX else { continue }
        let col = columns[si]
        for bit in 0..<ledRows {
            let v  = mix(packedOnDim[col.color] ?? packedOff,
                         packedOn[col.color] ?? packedTemplate,
                         blank ? 0 : col.level(bit))
            let y0 = g.padY + bit * g.pitch
            for dy in 0..<g.dot {
                let row = (y0 + dy) * pw + x0
                for dx in 0..<g.dot { px[row + dx] = v }
            }
        }
    }

    rep.size = size
    let img = NSImage(size: size)
    img.addRepresentation(rep)
    return img
}

/// Idle pill: the LED `<`, followed by the number of unseen messages if any.
func renderPillIdle(color: LEDColor, count: Int, countColor: LEDColor = .white,
                    lead: [ColoredColumn]? = nil) -> NSImage {
    let cols = pillIdleColumns(color: color, count: count, countColor: countColor, lead: lead)
    return renderPillFrame(columns: cols, offset: 0, visibleCols: cols.count, widthCols: cols.count)
}

/// `lead` replaces the arrow, e.g. with an activity animation.
func pillIdleColumns(color: LEDColor, count: Int, countColor: LEDColor = .white,
                     lead: [ColoredColumn]? = nil) -> [ColoredColumn] {
    var cols = lead ?? (FONT[Character("<")] ?? []).prefix(5).map { ColoredColumn(value: $0, color: color) }
    if count > 0 {
        cols.append(ColoredColumn(value: 0, color: color))
        cols.append(ColoredColumn(value: 0, color: color))
        let digits = count > 99 ? "99" : String(count)
        for (i, ch) in digits.enumerated() {
            if i > 0 { cols.append(ColoredColumn(value: 0, color: countColor)) }
            cols += (FONT[ch] ?? []).prefix(5).map { ColoredColumn(value: $0, color: countColor) }
        }
    }
    return cols
}
