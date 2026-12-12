// Agent Monitor Companion — a floating desktop character that mirrors live agent status.
//
// Strictly local: it only reads the SSE stream of the local backend (default 127.0.0.1:3456)
// and opens the local dashboard (default 127.0.0.1:5173) in the browser when clicked.
//
// Settings (UserDefaults, so both `-key value` launch arguments and `defaults write` work):
//   -apiURL http://127.0.0.1:3456   backend to watch   (env fallback: AGENT_MONITOR_API)
//   -uiURL  http://127.0.0.1:5173   dashboard to open  (env fallback: AGENT_MONITOR_UI)
//   -scale  4                       size of the character (3, 4 or 6 from the menu)
//   -style  smooth                  smooth, flat, sketch, neon (vector) or pixel, retro (pixel art)
//   -verbose YES                    print every status change to stdout
//   -autoStartServer NO             do not start `bun run dev` when the backend is unreachable
//   -projectDir <path>              project to start the server from (default: the folder this app was built in)
// Shortcut: Control+Option+B hides the character, or brings it back (to the bottom-right corner if it was off screen).
// Tools:  --render-frames <dir>     writes one PNG strip per mood and exits
//         --login-item on|off|status  toggles "open at login" and exits

import AppKit
import Carbon.HIToolbox
import ServiceManagement

// MARK: - Status model (a minimal port of src/lib/ingest.ts + displayStatus)

enum Status { case working, waiting, idle, ended }

enum Mood: String, CaseIterable { case offline, sleeping, idle, working, waiting }

struct Summary: Equatable {
  var connected = false
  var working = 0
  var waiting = 0
  var idle = 0
  var waitingId: String? // the session that has been waiting longest; a click jumps straight to it

  var mood: Mood {
    if !connected { return .offline }
    if waiting > 0 { return .waiting }
    if working > 0 { return .working }
    if idle > 0 { return .idle }
    return .sleeping
  }

  var text: String {
    if !connected { return "Server offline" }
    var parts: [String] = []
    if waiting > 0 { parts.append("\(waiting) need\(waiting == 1 ? "s" : "") you") }
    if working > 0 { parts.append("\(working) working") }
    if idle > 0 { parts.append("\(idle) idle") }
    return parts.isEmpty ? "No active sessions" : parts.joined(separator: " · ")
  }
}

struct SessionState {
  var status: Status = .idle
  var lastSeen: Double = 0 // ms since epoch
  var waitingSince: Double = 0
}

let nameAliases: [String: String] = [
  "beforesubmitprompt": "userpromptsubmit",
  "userprompt": "userpromptsubmit",
  "prompt": "userpromptsubmit",
  "toolstart": "pretooluse",
  "toolend": "posttooluse",
  "toolerror": "posttoolusefailure",
  "sessionresume": "sessionstart",
  "turnend": "stop",
]

func foldEventName(_ raw: String) -> String {
  let f = String(raw.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII })
  return nameAliases[f] ?? f
}

let waitRegex = try! NSRegularExpression(
  pattern: "permission|waiting for your (input|response)|approve", options: [.caseInsensitive])

struct Reducer {
  var sessions: [String: SessionState] = [:]

  mutating func reset() { sessions.removeAll() }

  mutating func apply(_ e: [String: Any]) {
    guard let rawName = e["hook_event_name"] as? String else { return }
    let name = foldEventName(rawName)
    let sid = (e["session_id"] as? String) ?? "unknown"
    let at = (e["received_at"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970 * 1000
    var s = sessions[sid] ?? SessionState(status: .idle, lastSeen: at)
    s.lastSeen = max(s.lastSeen, at)
    switch name {
    case "sessionstart", "userpromptsubmit", "pretooluse":
      s.status = .working
    case "posttooluse", "posttoolusefailure":
      if s.status == .waiting { s.status = .working }
    case "notification":
      let msg = (e["message"] as? String) ?? (e["notification"] as? String) ?? ""
      if waitRegex.firstMatch(in: msg, range: NSRange(msg.startIndex..., in: msg)) != nil {
        if s.status != .waiting { s.waitingSince = at }
        s.status = .waiting
      }
    case "stop":
      s.status = .idle
    case "sessionend":
      s.status = .ended
    default:
      break
    }
    sessions[sid] = s
  }

  // Same decay rules as displayStatus() in src/lib/constants.ts.
  func summary(now: Double, connected: Bool) -> Summary {
    var out = Summary(connected: connected)
    var oldestWait = Double.infinity
    for (id, s) in sessions {
      let quiet = now - s.lastSeen
      var st = s.status
      if st == .waiting {
        if quiet > 3_600_000 { st = .ended }
      } else if st != .ended {
        if quiet > 1_800_000 { st = .ended } else if st == .working && quiet > 600_000 { st = .idle }
      }
      switch st {
      case .working: out.working += 1
      case .waiting:
        out.waiting += 1
        if s.waitingSince < oldestWait {
          oldestWait = s.waitingSince
          out.waitingId = id
        }
      case .idle: out.idle += 1
      case .ended: break
      }
    }
    return out
  }
}

// MARK: - SSE client

final class EventStream: NSObject, URLSessionDataDelegate {
  private let url: URL
  private let onChange: (Summary) -> Void
  private let queue = DispatchQueue(label: "companion.sse")
  private lazy var opQueue: OperationQueue = {
    let q = OperationQueue()
    q.underlyingQueue = queue
    q.maxConcurrentOperationCount = 1
    return q
  }()
  private lazy var session: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 60 // the server pings every 25s; silence means a dead socket
    cfg.timeoutIntervalForResource = .infinity
    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
    return URLSession(configuration: cfg, delegate: self, delegateQueue: opQueue)
  }()
  private var buffer: [UInt8] = []
  private var scanned = 0
  private var reducer = Reducer()
  private var connected = false
  private var backoff = 1.0
  private var last: Summary?
  private var decayTimer: DispatchSourceTimer?

  init(url: URL, onChange: @escaping (Summary) -> Void) {
    self.url = url
    self.onChange = onChange
  }

  func start() {
    queue.async {
      self.connect()
      let t = DispatchSource.makeTimerSource(queue: self.queue)
      t.schedule(deadline: .now() + 5, repeating: 5)
      t.setEventHandler { [weak self] in self?.publish() }
      t.resume()
      self.decayTimer = t
    }
  }

  private func connect() {
    buffer.removeAll(keepingCapacity: false)
    scanned = 0
    var req = URLRequest(url: url.appendingPathComponent("events"))
    req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    session.dataTask(with: req).resume()
  }

  private func publish() {
    let s = reducer.summary(now: Date().timeIntervalSince1970 * 1000, connected: connected)
    if s == last { return }
    last = s
    DispatchQueue.main.async { self.onChange(s) }
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    let ok = (response as? HTTPURLResponse)?.statusCode == 200
    connected = ok
    if ok { backoff = 1 }
    completionHandler(ok ? .allow : .cancel)
    publish()
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    buffer.append(contentsOf: data)
    var lineStart = 0
    var i = scanned
    let n = buffer.count
    while i < n {
      if buffer[i] == 0x0A {
        handleLine(buffer[lineStart..<i])
        lineStart = i + 1
      }
      i += 1
    }
    if lineStart > 0 { buffer.removeFirst(lineStart) }
    scanned = buffer.count
    publish()
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    connected = false
    publish()
    let delay = backoff
    backoff = min(backoff * 2, 10)
    queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.connect() }
  }

  // Every SSE frame the server sends is a single `data: {json}` line.
  private func handleLine(_ line: ArraySlice<UInt8>) {
    let prefix: [UInt8] = Array("data:".utf8)
    guard line.count > prefix.count, line.starts(with: prefix) else { return }
    let payload = Data(line.dropFirst(prefix.count))
    guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return }
    if (obj["hook_event_name"] as? String) == "__history__" {
      reducer.reset() // the snapshot is re-sent on every (re)connect
      for e in (obj["events"] as? [[String: Any]]) ?? [] { reducer.apply(e) }
    } else {
      reducer.apply(obj)
    }
  }
}

// MARK: - Character (pixel art, drawn in code)
// The sprite is plain data: swapping the character means replacing `bodyRows`, the palette and the eye boxes.

let canvasW = 28
let canvasH = 31
let spriteX = 4
let spriteY = 10

let bodyRows: [String] = [
  "..KK............KK..",
  ".KDDK..........KDDK.",
  ".KDBBKKKKKKKKKKBBDK.",
  ".KBBBBBBBBBBBBBBBBK.",
  "KBBBBBBBBBBBBBBBBBBK",
  "KBBKKKKBBBBBBKKKKBBK",
  "KBKWWWWKBBBBKWWWWKBK",
  "KBKWWWWKBBBBKWWWWKBK",
  "KBKWWWWKBOOBKWWWWKBK",
  "KBKWWWWKBOOBKWWWWKBK",
  "KBBKKKKBBBOBBKKKKBBK",
  "KBBBBBBLLLLLLBBBBBBK",
  "KDBBBBLLLLLLLLBBBBDK",
  "KDBBBLLLLLLLLLLBBBDK",
  "KDDBBLLLLLLLLLLBBDDK",
  "KDDBBLLLLLLLLLLBBDDK",
  ".KDBBBLLLLLLLLBBBDK.",
  ".KKBBBBLLLLLLBBBBKK.",
  "..KKKKKKKKKKKKKKKK..",
  "...KFFK......KFFK...",
]

// Top-left corner of each 4x4 eye socket, in sprite coordinates.
let eyeBoxes = [(x: 3, y: 6), (x: 13, y: 6)]

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
  NSColor(
    srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
    blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

let palette: [Character: UInt32] = [
  "K": 0x2B1D3A, "B": 0xF2A03D, "D": 0xC9742A, "L": 0xFFE1A8, "W": 0xFFFFFF, "O": 0xFF6B4A, "F": 0xFF6B4A,
]

func grey(_ hex: UInt32) -> UInt32 {
  let r = Double((hex >> 16) & 0xFF), g = Double((hex >> 8) & 0xFF), b = Double(hex & 0xFF)
  let l = UInt32(min(255, (0.3 * r + 0.59 * g + 0.11 * b) * 0.8 + 30))
  return (l << 16) | (l << 8) | l
}

enum Style: String, CaseIterable {
  case smooth, flat, sketch, neon, pixel, retro
  var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
  var isPixel: Bool { self == .pixel || self == .retro }
}

// Four-tone handheld-console green, picked by brightness.
func retroTone(_ hex: UInt32) -> UInt32 {
  let r = Double((hex >> 16) & 0xFF), g = Double((hex >> 8) & 0xFF), b = Double(hex & 0xFF)
  let l = 0.3 * r + 0.59 * g + 0.11 * b
  return l < 70 ? 0x081820 : l < 150 ? 0x346856 : l < 215 ? 0x88C070 : 0xE0F8D0
}

struct Painter {
  let scale: CGFloat
  // Logical pixel (x, y) with y counted from the top of the canvas.
  func px(_ x: Int, _ y: Int, _ color: NSColor, w: Int = 1, h: Int = 1) {
    guard x >= 0, y >= 0, x + w <= canvasW, y + h <= canvasH else { return }
    color.setFill()
    NSRect(
      x: CGFloat(x) * scale, y: CGFloat(canvasH - y - h) * scale, width: CGFloat(w) * scale,
      height: CGFloat(h) * scale
    ).fill()
  }
}

// `hop` is the time in seconds since the pointer started hovering (nil = not hovering): the character only hops then.
func drawScene(mood: Mood, tick: Int, summary: Summary, scale: CGFloat, hop: Double? = nil, retro: Bool = false) {
  let p = Painter(scale: scale)
  let offline = mood == .offline
  func col(_ c: Character) -> NSColor {
    let hex = palette[c] ?? 0xFF00FF
    let h = offline ? grey(hex) : hex
    return rgb(retro ? retroTone(h) : h)
  }
  // Colours of the eye glint and the mood extras.
  func lit(_ hex: UInt32) -> NSColor { rgb(retro ? retroTone(hex) : hex) }

  // Vertical motion: a breathing bob; hopping only while the pointer hovers.
  var dy = 0
  switch mood {
  case .offline: dy = 0
  case .sleeping: dy = (tick / 8) % 2
  case .idle: dy = (tick / 6) % 2
  case .working: dy = (tick / 3) % 2
  case .waiting: dy = (tick / 4) % 2
  }
  if let hop { dy = [0, -2, -3, -2, 0, 0, 0, 0][Int(hop * 8) % 8] }

  // Ground shadow (shrinks while airborne).
  let lift = max(0, -dy)
  p.px(spriteX + 3 + lift, canvasH - 1, rgb(0x000000, 0.28), w: 14 - 2 * lift)

  let ox = spriteX
  let oy = spriteY + dy
  for (r, row) in bodyRows.enumerated() {
    for (c, ch) in row.enumerated() where ch != "." { p.px(ox + c, oy + r, col(ch)) }
  }

  // Eyes.
  let blink = (mood == .idle || mood == .working) && tick % 24 == 0
  for eye in eyeBoxes {
    let ex = ox + eye.x
    let ey = oy + eye.y
    if mood == .sleeping || blink {
      p.px(ex, ey, col("D"), w: 4, h: 4)
      p.px(ex, ey + 2, col("K"), w: 4)
    } else if offline {
      p.px(ex, ey, col("D"), w: 4, h: 4)
      for i in 0..<4 {
        p.px(ex + i, ey + i, col("K"))
        p.px(ex + 3 - i, ey + i, col("K"))
      }
    } else {
      var pxo = 1
      var pyo = 1
      if mood == .working {
        pxo = [0, 1, 2, 2, 1, 0][(tick / 2) % 6]
        pyo = 2
      }
      p.px(ex + pxo, ey + pyo, col("K"), w: 2, h: 2)
      if mood == .waiting { p.px(ex + pxo, ey + pyo, lit(0xFFFFFF)) } // glint: wide-eyed
    }
  }

  // Mood extras above the head.
  switch mood {
  case .sleeping:
    let z = lit(0xCFE3FF)
    let phase = (tick / 5) % 4
    if phase >= 1 {
      p.px(19, 6, z, w: 4)
      p.px(21, 7, z)
      p.px(20, 8, z)
      p.px(19, 9, z, w: 4)
    }
    if phase >= 2 {
      p.px(22, 0, z, w: 5)
      p.px(25, 1, z)
      p.px(24, 2, z)
      p.px(23, 3, z)
      p.px(22, 4, z, w: 5)
    }
  case .working:
    let active = (tick / 2) % 3
    for i in 0..<3 {
      let on = i == active
      p.px(10 + i * 3, on ? 4 : 5, lit(on ? 0x5FE3D6 : 0x2A8F87), w: 2, h: 2)
    }
  case .waiting:
    let bx = 11
    let by = 0 // pinned to the top edge; the character hops up towards it
    p.px(bx + 1, by, lit(0xFF4D5E), w: 4, h: 7)
    p.px(bx, by + 1, lit(0xFF4D5E), w: 6, h: 5)
    p.px(bx + 2, by + 1, lit(0xFFFFFF), w: 2, h: 3)
    p.px(bx + 2, by + 5, lit(0xFFFFFF), w: 2, h: 1)
  case .idle, .offline:
    break
  }

  drawBadge(summary: summary, scale: scale)
}

// Count badge (bottom-right): red = sessions needing the user, teal = sessions working.
func drawBadge(summary: Summary, scale: CGFloat) {
  let count = summary.waiting > 0 ? summary.waiting : summary.working
  if summary.connected && count > 0 {
    let text = "\(min(count, 99))" as NSString
    let font = NSFont.monospacedDigitSystemFont(ofSize: max(9, scale * 2.6), weight: .bold)
    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
    let size = text.size(withAttributes: attrs)
    let h = size.height + 2
    let w = max(h, size.width + 8)
    let rect = NSRect(x: CGFloat(canvasW) * scale - w - 1, y: scale + 1, width: w, height: h)
    let pill = NSBezierPath(roundedRect: rect, xRadius: h / 2, yRadius: h / 2)
    rgb(summary.waiting > 0 ? 0xE5384A : 0x1F9E94).setFill()
    pill.fill()
    rgb(0x2B1D3A).setStroke()
    pill.lineWidth = 1
    pill.stroke()
    text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attrs)
  }
}

// MARK: - Character (vector styles)
// Same canvas units as the pixel sprite (28 x 31, y counted from the top), drawn with curves and continuous time.
// One set of shapes, four looks: smooth (gradient + outline), flat (fills only), sketch (ink on paper) and
// neon (dark shapes with glowing coloured outlines).

func drawSmooth(
  mood: Mood, time t: Double, summary: Summary, scale: CGFloat, hop: Double? = nil, style: Style = .smooth
) {
  let offline = mood == .offline
  let sketch = style == .sketch
  let neon = style == .neon
  let paper = rgb(0xFFFDF5)
  let dark = rgb(0x15101F, 0.92)
  // Body colours: sketch leaves them as blank paper.
  func c(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor { sketch ? paper : rgb(offline ? grey(hex) : hex, a) }
  let ink = neon ? rgb(offline ? 0xB9B9B9 : 0xFFC65C) : rgb(offline ? grey(0x2B1D3A) : 0x2B1D3A)
  func oval(_ cx: CGFloat, _ cy: CGFloat, _ rx: CGFloat, _ ry: CGFloat) -> NSBezierPath {
    NSBezierPath(ovalIn: NSRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2))
  }
  func poly(_ pts: [(CGFloat, CGFloat)], close: Bool = true) -> NSBezierPath {
    let p = NSBezierPath()
    p.move(to: NSPoint(x: pts[0].0, y: pts[0].1))
    for q in pts.dropFirst() { p.line(to: NSPoint(x: q.0, y: q.1)) }
    if close { p.close() }
    p.lineJoinStyle = .round
    p.lineCapStyle = .round
    return p
  }
  // `solid` keeps the fill as it is in every style (pupils, glints, the mark in the alert bubble).
  func paint(
    _ p: NSBezierPath, fill: NSColor?, stroke: NSColor? = nil, width: CGFloat = 0.45, solid: Bool = false
  ) {
    var fill = fill
    var stroke = stroke
    var width = width
    switch style {
    case .flat:
      if fill != nil { stroke = nil }
    case .sketch:
      width *= 1.35
    case .neon:
      if let f = fill, !solid {
        stroke = f
        fill = dark
      } else if fill != nil {
        stroke = nil
      }
      width = max(width, 0.5)
    default:
      break
    }
    if let fill { fill.setFill(); p.fill() }
    if let stroke {
      NSGraphicsContext.saveGraphicsState()
      if neon {
        let glow = NSShadow()
        glow.shadowColor = stroke
        glow.shadowBlurRadius = scale * 0.7
        glow.shadowOffset = .zero
        glow.set()
      }
      stroke.setStroke()
      p.lineWidth = width
      p.stroke()
      NSGraphicsContext.restoreGraphicsState()
    }
  }

  NSGraphicsContext.saveGraphicsState()
  let flip = NSAffineTransform()
  flip.translateX(by: 0, yBy: CGFloat(canvasH) * scale)
  flip.scaleX(by: scale, yBy: -scale)
  flip.concat()

  var dy: CGFloat = 0
  switch mood {
  case .offline: dy = 0
  case .sleeping: dy = CGFloat(sin(t * 1.6)) * 0.35
  case .idle: dy = CGFloat(sin(t * 2.2)) * 0.35
  case .working: dy = CGFloat(sin(t * 5)) * 0.4
  case .waiting: dy = CGFloat(sin(t * 3.2)) * 0.4
  }
  if let hop {
    let p = hop.truncatingRemainder(dividingBy: 0.8)
    dy = p < 0.5 ? -CGFloat(sin(p * 2 * .pi)) * 2.2 : 0
  }
  let lift = max(0, -dy)

  // Ground shadow.
  paint(oval(14, 30.1, 7 - lift, 0.7), fill: rgb(0x000000, 0.22), solid: true)

  // Mood extras above the head (not affected by the body motion).
  switch mood {
  case .sleeping:
    for i in 0..<2 {
      let p = (t / 2.6 + Double(i) * 0.5).truncatingRemainder(dividingBy: 1.0)
      let x = 19.5 + CGFloat(p) * 5
      let y = 10 - CGFloat(p) * 8.5
      let s = 1.6 + CGFloat(p) * 1.8
      let z = poly([(x, y), (x + s, y), (x, y + s), (x + s, y + s)], close: false)
      paint(z, fill: nil, stroke: rgb(0xBFD6FF, CGFloat(sin(p * .pi))), width: 0.55)
    }
  case .working:
    for i in 0..<3 {
      let b = CGFloat(max(0, sin(t * 6 - Double(i) * 0.9)))
      paint(oval(11 + CGFloat(i) * 3, 6 - b * 1.6, 0.95, 0.95), fill: rgb(0x35C9BB), stroke: ink, width: 0.3)
    }
  case .waiting:
    let r = 3.2 * (1 + 0.07 * CGFloat(sin(t * 9)))
    paint(poly([(13, 6.4), (15, 6.4), (14, 8.0)]), fill: rgb(0xFF4D5E), stroke: ink, width: 0.4)
    paint(oval(14, 3.8, r, r), fill: rgb(0xFF4D5E), stroke: ink, width: 0.4)
    paint(NSBezierPath(roundedRect: NSRect(x: 13.5, y: 1.7, width: 1, height: 2.7), xRadius: 0.5, yRadius: 0.5),
      fill: .white, solid: true)
    paint(oval(14, 5.4, 0.55, 0.55), fill: .white, solid: true)
  case .idle, .offline:
    break
  }

  let move = NSAffineTransform()
  move.translateX(by: 0, yBy: dy)
  move.concat()

  // Feet, ear tufts, body.
  for x in [10.6, 17.4] as [CGFloat] { paint(oval(x, 29.4, 1.9, 1.0), fill: c(0xFF6B4A), stroke: ink) }
  for m in [false, true] {
    let f: (CGFloat) -> CGFloat = { m ? 28 - $0 : $0 }
    paint(poly([(f(5.6), 14.5), (f(5.4), 8.6), (f(11), 11.6)]), fill: c(0xD9812C), stroke: ink)
  }
  let body = NSBezierPath(roundedRect: NSRect(x: 4.5, y: 11, width: 19, height: 18.3), xRadius: 8.5, yRadius: 8.5)
  if style == .smooth {
    NSGradient(starting: c(0xF8B552), ending: c(0xE98A2B))?.draw(in: body, angle: 90)
    paint(body, fill: nil, stroke: ink)
  } else {
    paint(body, fill: c(0xF2A03D), stroke: ink)
  }

  // Wings and belly.
  for x in [4.9, 23.1] as [CGFloat] { paint(oval(x, 21.6, 1.7, 4), fill: c(0xD9812C), stroke: ink) }
  paint(oval(14, 23.7, 6, 4.9), fill: c(0xFFE7B8))
  for (x, y) in [(11.6, 22.4), (16.4, 22.4), (14, 24.8)] as [(CGFloat, CGFloat)] {
    paint(poly([(x - 0.9, y), (x, y + 0.8), (x + 0.9, y)], close: false), fill: nil, stroke: sketch ? ink.withAlphaComponent(0.45) : c(0xEDBE78), width: 0.4)
  }

  // Eyes.
  let blink = (mood == .idle || mood == .working) && t.truncatingRemainder(dividingBy: 3.6) < 0.13
  let r: CGFloat = mood == .waiting ? 3.9 : 3.6
  for cx in [9.9, 18.1] as [CGFloat] {
    let cy: CGFloat = 17.2
    if mood == .sleeping || blink || offline {
      paint(oval(cx, cy, r, r), fill: c(0xE0933A), stroke: ink)
      if offline {
        paint(poly([(cx - 1.4, cy - 1.4), (cx + 1.4, cy + 1.4)], close: false), fill: nil, stroke: ink, width: 0.55)
        paint(poly([(cx + 1.4, cy - 1.4), (cx - 1.4, cy + 1.4)], close: false), fill: nil, stroke: ink, width: 0.55)
      } else {
        let lid = NSBezierPath()
        lid.move(to: NSPoint(x: cx - 2, y: cy + 0.2))
        lid.curve(
          to: NSPoint(x: cx + 2, y: cy + 0.2), controlPoint1: NSPoint(x: cx - 1, y: cy + 1.7),
          controlPoint2: NSPoint(x: cx + 1, y: cy + 1.7))
        lid.lineCapStyle = .round
        paint(lid, fill: nil, stroke: ink, width: 0.55)
      }
    } else {
      paint(oval(cx, cy, r, r), fill: .white, stroke: ink)
      var ox: CGFloat = 0
      var oy: CGFloat = 0
      if mood == .working {
        ox = CGFloat(sin(t * 2.6)) * 1.3
        oy = 0.7
      }
      let pr: CGFloat = mood == .waiting ? 1.3 : 1.8
      paint(oval(cx + ox, cy + oy, pr, pr), fill: ink, solid: true)
      paint(oval(cx + ox - 0.55, cy + oy - 0.6, 0.55, 0.55), fill: neon ? dark : .white, solid: true)
    }
  }

  // Beak.
  paint(poly([(12.7, 19.6), (15.3, 19.6), (14, 22.1)]), fill: c(0xFF6B4A), stroke: ink, width: 0.35)

  NSGraphicsContext.restoreGraphicsState()
  drawBadge(summary: summary, scale: scale)
}

// MARK: - Window + view

final class CharacterView: NSView {
  var summary = Summary() { didSet { if summary != oldValue { needsDisplay = true; toolTip = summary.text } } }
  var frameNo = 0 // advances 30 times a second
  var style = Style.smooth
  var hoverStart: Int? // frame at which the pointer entered; nil while it is elsewhere
  var scale: CGFloat = 4
  var onClick: () -> Void = {}
  var onMoved: () -> Void = {}
  private var dragStartMouse = NSPoint.zero
  private var dragStartOrigin = NSPoint.zero
  private var dragged = false

  override func draw(_ dirtyRect: NSRect) {
    let hop = hoverStart.map { Double(frameNo - $0) / 30 }
    let s = summary
    if style.isPixel {
      drawScene(mood: s.mood, tick: frameNo * 8 / 30, summary: s, scale: scale, hop: hop, retro: style == .retro)
    } else {
      drawSmooth(mood: s.mood, time: Double(frameNo) / 30, summary: s, scale: scale, hop: hop, style: style)
    }
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(
      NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
  }

  override func mouseEntered(with event: NSEvent) { hoverStart = frameNo }
  override func mouseExited(with event: NSEvent) { hoverStart = nil }

  override func mouseDown(with event: NSEvent) {
    dragStartMouse = NSEvent.mouseLocation
    dragStartOrigin = window?.frame.origin ?? .zero
    dragged = false
  }

  override func mouseDragged(with event: NSEvent) {
    let m = NSEvent.mouseLocation
    let dx = m.x - dragStartMouse.x
    let dy = m.y - dragStartMouse.y
    if !dragged && abs(dx) < 3 && abs(dy) < 3 { return }
    dragged = true
    window?.setFrameOrigin(NSPoint(x: dragStartOrigin.x + dx, y: dragStartOrigin.y + dy))
  }

  override func mouseUp(with event: NSEvent) {
    if dragged { onMoved() } else { onClick() }
  }
}

// MARK: - Local server launcher
// Starts the project's own `bun run dev` when the backend is not reachable, and stops it again on quit.
// Only ever touches the process it started itself.

final class ServerLauncher {
  let root: URL
  private var process: Process?

  init?(defaults: UserDefaults) {
    let dir: URL
    if let custom = defaults.string(forKey: "projectDir") {
      dir = URL(fileURLWithPath: custom)
    } else {
      // companion/build/AgentCompanion.app -> project root
      dir = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
    guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("package.json").path) else { return nil }
    root = dir
  }

  var isRunning: Bool { process?.isRunning ?? false }

  func start() {
    if isRunning { return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    // Interactive login shell so bun/node resolve exactly as they do in the user's terminal.
    p.arguments = ["-ilc", "exec bun run dev"]
    p.currentDirectoryURL = root
    var env = ProcessInfo.processInfo.environment
    let home = NSHomeDirectory()
    env["PATH"] = "\(home)/.bun/bin:/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
    p.environment = env
    let log = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("server.log")
    FileManager.default.createFile(atPath: log.path, contents: nil)
    if let h = try? FileHandle(forWritingTo: log) {
      p.standardOutput = h
      p.standardError = h
    }
    p.standardInput = FileHandle.nullDevice
    do {
      try p.run()
      process = p
    } catch {
      NSLog("companion: could not start the server: \(error)")
    }
  }

  func stop() {
    if isRunning { process?.terminate() }
  }
}

func loginItemEnabled() -> Bool {
  if #available(macOS 13.0, *) { return SMAppService.mainApp.status == .enabled }
  return false
}

@discardableResult
func setLoginItem(_ on: Bool) -> Bool {
  guard #available(macOS 13.0, *) else { return false }
  do {
    if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    return true
  } catch {
    NSLog("companion: login item change failed: \(error)")
    return false
  }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
  var launcher: ServerLauncher?
  let defaults = UserDefaults.standard
  var panel: NSPanel!
  var view: CharacterView!
  var stream: EventStream!
  var timer: Timer?
  var apiURL: URL!
  var uiURL: URL!
  var verbose = false
  var hotKey: EventHotKeyRef?

  // Global Control+Option+B. A Carbon hot key needs no Accessibility permission and reads no other keystrokes.
  func registerHotKey() {
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(
      GetApplicationEventTarget(),
      { _, _, _ in
        DispatchQueue.main.async { (NSApp.delegate as? AppDelegate)?.toggleVisible() }
        return noErr
      }, 1, &spec, nil, nil)
    let id = EventHotKeyID(signature: OSType(0x4F57_4C31), id: 1)
    let status = RegisterEventHotKey(UInt32(kVK_ANSI_B), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKey)
    if status != noErr { NSLog("companion: could not register Control+Option+B (\(status))") }
  }

  // Opening the app again (Finder, Spotlight, `open`) also brings a hidden character back.
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !panel.isVisible { toggleVisible() }
    return false
  }

  func toggleVisible() {
    let onScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(panel.frame) }
    if panel.isVisible && onScreen {
      panel.orderOut(nil)
    } else {
      if !onScreen { panel.setFrameOrigin(defaultOrigin()) }
      panel.orderFrontRegardless()
    }
  }

  func setting(_ key: String, env: String, fallback: String) -> URL {
    let raw = defaults.string(forKey: key) ?? ProcessInfo.processInfo.environment[env] ?? fallback
    return URL(string: raw) ?? URL(string: fallback)!
  }

  func applicationDidFinishLaunching(_ note: Notification) {
    apiURL = setting("apiURL", env: "AGENT_MONITOR_API", fallback: "http://127.0.0.1:3456")
    uiURL = setting("uiURL", env: "AGENT_MONITOR_UI", fallback: "http://127.0.0.1:5173")
    verbose = defaults.bool(forKey: "verbose")
    let savedScale = defaults.integer(forKey: "scale")
    let scale = CGFloat((2...10).contains(savedScale) ? savedScale : 4)

    view = CharacterView(frame: .zero)
    view.scale = scale
    view.style = defaults.string(forKey: "style").flatMap(Style.init(rawValue:)) ?? .smooth
    view.onClick = { [weak self] in self?.openDashboard() }
    view.onMoved = { [weak self] in self?.savePosition() }
    view.toolTip = Summary().text
    let menu = NSMenu()
    menu.delegate = self
    view.menu = menu

    panel = NSPanel(
      contentRect: NSRect(origin: .zero, size: sizeFor(scale)), styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.isFloatingPanel = true
    panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
    panel.contentView = view
    restorePosition()
    panel.orderFrontRegardless()
    registerHotKey()

    let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
      guard let v = self?.view else { return }
      v.frameNo &+= 1
      v.needsDisplay = true
    }
    RunLoop.main.add(t, forMode: .common)
    timer = t

    stream = EventStream(url: apiURL) { [weak self] s in
      guard let self else { return }
      self.view.summary = s
      if self.verbose { print("status: \(s.mood.rawValue) — \(s.text)"); fflush(stdout) }
    }
    stream.start()

    // Dev tool: -snapshot <png> writes what the live view shows 4 seconds after launch.
    if let path = defaults.string(forKey: "snapshot") {
      DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
        guard let v = self?.view, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
      }
    }

    // If the backend is still unreachable shortly after launch (e.g. right after login), start it.
    launcher = ServerLauncher(defaults: defaults)
    let autoStart = defaults.object(forKey: "autoStartServer") == nil || defaults.bool(forKey: "autoStartServer")
    if autoStart {
      DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
        guard let self, !self.view.summary.connected else { return }
        self.launcher?.start()
      }
    }
  }

  func applicationWillTerminate(_ note: Notification) { launcher?.stop() }

  func sizeFor(_ scale: CGFloat) -> NSSize { NSSize(width: CGFloat(canvasW) * scale, height: CGFloat(canvasH) * scale) }

  func defaultOrigin() -> NSPoint {
    let vf = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
    return NSPoint(x: vf.maxX - panel.frame.width - 24, y: vf.minY + 24)
  }

  func restorePosition() {
    var origin = defaultOrigin()
    if defaults.object(forKey: "posX") != nil {
      let saved = NSPoint(x: defaults.double(forKey: "posX"), y: defaults.double(forKey: "posY"))
      let frame = NSRect(origin: saved, size: panel.frame.size)
      // Ignore a saved spot that is no longer on any screen (e.g. an unplugged monitor).
      if NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) }) { origin = saved }
    }
    panel.setFrameOrigin(origin)
  }

  func savePosition() {
    defaults.set(Double(panel.frame.origin.x), forKey: "posX")
    defaults.set(Double(panel.frame.origin.y), forKey: "posY")
  }

  // Opens the dashboard; when a session needs the user, lands directly on that session (?s=<id>).
  func openDashboard() {
    var target = uiURL!
    if let id = view.summary.waitingId, var parts = URLComponents(url: uiURL, resolvingAgainstBaseURL: false) {
      parts.queryItems = [URLQueryItem(name: "s", value: id)]
      target = parts.url ?? uiURL
    }
    let sessionId = view.summary.waitingId
    let open = { [weak self] in
      if self?.focusExistingTab(target: target, sessionId: sessionId) != true { NSWorkspace.shared.open(target) }
    }
    if view.summary.connected {
      open()
      return
    }
    // Server is down: start it first and give the UI a moment to come up before opening the page.
    launcher?.start()
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { open() }
  }

  // Switches to a dashboard tab that is already open in the default browser instead of opening another one.
  // Works for Safari and Chromium browsers (they are scriptable); returns false for anything else, when no such
  // tab exists, or when macOS has not allowed this app to control the browser — the caller then opens a new tab.
  func focusExistingTab(target: URL, sessionId: String?) -> Bool {
    guard let appURL = NSWorkspace.shared.urlForApplication(toOpen: uiURL),
      let bundleId = Bundle(url: appURL)?.bundleIdentifier,
      !NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).isEmpty, // do not launch it
      let scheme = uiURL.scheme, let host = uiURL.host
    else { return false }
    let chromium = [
      "com.google.Chrome", "com.google.Chrome.canary", "org.chromium.Chromium", "com.brave.Browser",
      "com.microsoft.edgemac", "com.vivaldi.Vivaldi",
    ]
    let safari = bundleId == "com.apple.Safari"
    guard safari || chromium.contains(bundleId) else { return false }

    func quoted(_ s: String) -> String {
      "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
    // The same page may be open as localhost or as 127.0.0.1.
    var hosts = [host]
    if host == "127.0.0.1" { hosts.append("localhost") } else if host == "localhost" { hosts.append("127.0.0.1") }
    let port = uiURL.port.map { ":\($0)" } ?? ""
    let isDashboard = hosts.map { "(u starts with \(quoted("\(scheme)://\($0)\(port)/")))" }.joined(separator: " or ")
    // A session that needs the user: send the found tab there unless it already shows it.
    let navigate = sessionId.map {
      "if u does not contain \(quoted("s=\($0)")) then set URL of t to \(quoted(target.absoluteString))"
    } ?? ""
    let select = safari ? "set current tab of w to t" : "set active tab index of w to i"
    let source = """
      tell application id \(quoted(bundleId))
        repeat with w in windows
          set i to 0
          repeat with t in tabs of w
            set i to i + 1
            set u to URL of t
            if u is missing value then set u to ""
            if \(isDashboard) then
              \(navigate)
              \(select)
              set index of w to 1
              activate
              return true
            end if
          end repeat
        end repeat
        return false
      end tell
      """
    var error: NSDictionary?
    let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
    if let error, verbose { print("focus tab failed: \(error)") }
    return result?.booleanValue ?? false
  }

  // Right-click menu, rebuilt each time so the status line is current.
  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    let status = NSMenuItem(title: view.summary.text, action: nil, keyEquivalent: "")
    status.isEnabled = false
    menu.addItem(status)
    menu.addItem(.separator())
    menu.addItem(withTitle: "Open Dashboard", action: #selector(menuOpen), keyEquivalent: "").target = self
    let sizes = NSMenu()
    for (title, value) in [("Small", 3), ("Medium", 4), ("Large", 6)] {
      let item = NSMenuItem(title: title, action: #selector(menuSize(_:)), keyEquivalent: "")
      item.target = self
      item.tag = value
      item.state = Int(view.scale) == value ? .on : .off
      sizes.addItem(item)
    }
    let sizeItem = NSMenuItem(title: "Size", action: nil, keyEquivalent: "")
    sizeItem.submenu = sizes
    menu.addItem(sizeItem)
    let styles = NSMenu()
    for (i, style) in Style.allCases.enumerated() {
      if style == .pixel { styles.addItem(.separator()) } // vector looks above, pixel art below
      let item = NSMenuItem(title: style.title, action: #selector(menuStyle(_:)), keyEquivalent: "")
      item.target = self
      item.tag = i
      item.state = view.style == style ? .on : .off
      styles.addItem(item)
    }
    let styleItem = NSMenuItem(title: "Style", action: nil, keyEquivalent: "")
    styleItem.submenu = styles
    menu.addItem(styleItem)
    menu.addItem(withTitle: "Reset Position", action: #selector(menuReset), keyEquivalent: "").target = self
    menu.addItem(withTitle: "Hide (⌃⌥B brings it back)", action: #selector(menuHide), keyEquivalent: "").target = self
    menu.addItem(.separator())
    menu.addItem(withTitle: "Quit Companion", action: #selector(menuQuit), keyEquivalent: "").target = self
  }

  @objc func menuOpen() { openDashboard() }

  @objc func menuSize(_ sender: NSMenuItem) {
    let scale = CGFloat(sender.tag)
    defaults.set(sender.tag, forKey: "scale")
    view.scale = scale
    // Keep the bottom-right corner anchored while resizing.
    let old = panel.frame
    let size = sizeFor(scale)
    panel.setFrame(NSRect(x: old.maxX - size.width, y: old.minY, width: size.width, height: size.height), display: true)
    savePosition()
  }

  @objc func menuStyle(_ sender: NSMenuItem) {
    view.style = Style.allCases[sender.tag]
    defaults.set(view.style.rawValue, forKey: "style")
    view.needsDisplay = true
  }

  @objc func menuHide() { panel.orderOut(nil) }

  @objc func menuReset() {
    defaults.removeObject(forKey: "posX")
    defaults.removeObject(forKey: "posY")
    panel.setFrameOrigin(defaultOrigin())
  }

  @objc func menuQuit() { NSApp.terminate(nil) }
}

// MARK: - Dev tool: render every mood to PNG strips

func renderFrames(to dir: String) {
  precondition(bodyRows.allSatisfy { $0.count == bodyRows[0].count }, "sprite rows must have equal width")
  let scale: CGFloat = 6
  let frames = 8
  let fw = Int(CGFloat(canvasW) * scale)
  let fh = Int(CGFloat(canvasH) * scale)
  try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
  for mood in Mood.allCases { for style in Style.allCases {
    var summary = Summary(connected: mood != .offline)
    if mood == .working { summary.working = 3 }
    if mood == .waiting { summary.waiting = 1; summary.working = 2 }
    if mood == .idle { summary.idle = 1 }
    guard
      let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: fw * frames, pixelsHigh: fh, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let ctx = NSGraphicsContext(bitmapImageRep: rep)
    else { continue }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    rgb(0x14161C).setFill()
    NSRect(x: 0, y: 0, width: fw * frames, height: fh).fill()
    for f in 0..<frames {
      let t = NSAffineTransform()
      t.translateX(by: CGFloat(f * fw), yBy: 0)
      t.concat()
      // Sample ticks 3 apart so blinks, hops and scans all show up in one strip.
      if style.isPixel {
        drawScene(mood: mood, tick: f * 3, summary: summary, scale: scale, retro: style == .retro)
      } else {
        drawSmooth(
          mood: mood, time: Double(f) * 0.14, summary: summary, scale: scale,
          hop: mood == .idle ? Double(f) * 0.1 : nil, style: style)
      }
      t.invert()
      t.concat()
    }
    NSGraphicsContext.restoreGraphicsState()
    let path = (dir as NSString).appendingPathComponent("\(mood.rawValue)\(style == .smooth ? "" : "-\(style.rawValue)").png")
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    print("wrote \(path)")
  } }
}

// MARK: - Entry point

let args = CommandLine.arguments
if let i = args.firstIndex(of: "--render-frames"), i + 1 < args.count {
  renderFrames(to: args[i + 1])
  exit(0)
}

if let i = args.firstIndex(of: "--login-item"), i + 1 < args.count {
  if args[i + 1] != "status" { setLoginItem(args[i + 1] == "on") }
  print("login item: \(loginItemEnabled() ? "enabled" : "disabled")")
  exit(0)
}

// One character on screen is enough: a second launch of the bundled app just exits.
if let id = Bundle.main.bundleIdentifier, NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
  exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
