import Accelerate
import BackgroundTasks
import CoreImage
import CoreText
import CryptoKit
import Metal
import Network
import QuartzCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Vision
import WebKit

@main
struct SFDuoApp: App {
  #if DEBUG
    // Simulator check for offline reading: launch with -debug.offline YES.
    init() {
      guard UserDefaults.standard.bool(forKey: "debug.offline") else { return }
      WKWebsiteDataStore.default().proxyConfigurations = [
        ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: 9))
      ]
    }
  #endif
  var body: some Scene { WindowGroup { LibraryScreen() } }
}

struct Chapter {
  let url: URL
  let title: String
  let text: String
  let prev, next, catalog, book: URL?
  let fraction: Double
  var cached = false
  var offline = false
  // Paid chapters come as pictures instead of text.
  var pictures: [ChapterPicture] = []
  // The pictures a chapter's text was read from.
  var scans: [ChapterPicture] = []
  var heading: String { offline ? title + " · 离线" : title }
  var progressKey: String { Self.key("position.", url) }
  var scrollKey: String { Self.key("scroll.", url) }
  private static func key(_ kind: String, _ url: URL) -> String { kind + (url.host ?? "") + url.path }
  // Turning past the last page opens the next chapter at its start, turning back opens the
  // previous one at its end, wherever they were left before.
  static func setPlace(_ url: URL, atEnd: Bool) {
    UserDefaults.standard.set(atEnd ? Int.max : 0, forKey: key("position.", url))
    UserDefaults.standard.set(atEnd ? 1.0 : 0.0, forKey: key("scroll.", url))
  }
}

struct ChapterPicture: Codable, Equatable {
  let file: String
  let width, height: Int
  // Dark writing on a light ground, which can follow the page colors.
  let ink: Bool
  var url: URL { ChapterCache.folder.appending(path: file) }
}

// Copies the pictures an official chapter page is showing. SF decides whether to show them.
@MainActor final class PictureGrabber: NSObject, WKDownloadDelegate {
  struct Strip {
    let data: Data
    let width, height: Int
    let ink: Bool
  }
  struct Result {
    var strips: [Strip] = []
    var note = ""
    var digest: String {
      var hash = SHA256()
      for strip in strips { hash.update(data: strip.data) }
      return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
  }
  static func grab(_ web: WKWebView) async -> Result {
    let found =
      try? await web.callAsyncJavaScript(
        "return await globalThis.chapterPictures?.() ?? []", arguments: [:], in: nil,
        contentWorld: ReaderWebView.world) as? [[String: Any]]
    guard let found, !found.isEmpty else { return Result(note: "页面里没有可保存的图片") }
    var result = Result()
    var notes: [String] = []
    for item in found {
      // Pages still name http pictures, which the web view loads over https.
      var address = URLComponents(string: item["source"] as? String ?? "")
      if address?.scheme == "http" { address?.scheme = "https" }
      let source = address?.url
      let place = (source?.host ?? source?.scheme ?? "?") + (source?.path ?? "").prefix(60)
      var note = "\(item["width"] ?? 0)×\(item["height"] ?? 0) 显示宽 \(item["shown"] ?? 0) \(place)"
      var images = (item["strips"] as? [String] ?? []).compactMap { Data(base64Encoded: $0) }
        .compactMap { data in UIImage(data: data)?.cgImage.map { (data, $0) } }
      if images.isEmpty, let source {
        // The page may not copy pictures from another SF host. Let the web view fetch it instead.
        note += " 改用下载（\(item["error"] ?? "")）"
        let grabber = PictureGrabber()
        let data = await grabber.download(source, in: web)
        if let problem = grabber.problem { note += "，\(problem)" }
        if let data, let whole = UIImage(data: data)?.cgImage
        {
          images = stride(from: 0, to: whole.height, by: 2000).compactMap { top in
            let area = CGRect(
              x: 0, y: top, width: whole.width, height: min(2000, whole.height - top))
            guard let part = whole.cropping(to: area),
              let png = UIImage(cgImage: part).pngData()
            else { return nil }
            return (png, part)
          }
        }
      }
      notes.append(note)
      // A chapter with a missing part is not a saved chapter.
      guard !images.isEmpty else {
        return Result(note: notes.joined(separator: "；") + " 没有取到")
      }
      for (data, image) in images {
        let ink = isInk(image)
        let small = ink ? nil : UIImage(cgImage: image).jpegData(compressionQuality: 0.85)
        result.strips.append(
          Strip(data: small ?? data, width: image.width, height: image.height, ink: ink))
      }
    }
    result.note = notes.joined(separator: "；")
    return result
  }
  private static func isInk(_ image: CGImage) -> Bool {
    let side = 64
    var pixels = [UInt8](repeating: 255, count: side * side * 4)
    guard
      let context = CGContext(
        data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return false }
    let area = CGRect(x: 0, y: 0, width: side, height: side)
    context.setFillColor(UIColor.white.cgColor)
    context.fill(area)
    context.draw(image, in: area)
    var colored = 0
    var light = 0
    for i in stride(from: 0, to: pixels.count, by: 4) {
      let values = pixels[i..<i + 3]
      if values.max()! - values.min()! > 40 { colored += 1 }
      if values.min()! > 150 { light += 1 }
    }
    let total = side * side
    return colored * 50 < total && light * 10 > total * 6
  }

  private var target: URL?
  private var problem: String?
  private var finished: (() -> Void)?
  private func download(_ url: URL, in web: WKWebView) async -> Data? {
    guard ReaderModel.supported(url) else {
      problem = "不是 SF 的图片"
      return nil
    }
    await withCheckedContinuation { continuation in
      finished = { continuation.resume() }
      // The delegate has to be in place before this returns.
      web.startDownload(using: URLRequest(url: url, timeoutInterval: 20)) { $0.delegate = self }
    }
    guard let target else { return nil }
    defer { try? FileManager.default.removeItem(at: target) }
    return problem == nil ? try? Data(contentsOf: target) : nil
  }
  private func finish(_ problem: String?) {
    if finished != nil { self.problem = problem }
    finished?()
    finished = nil
  }
  func download(
    _ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String
  ) async -> URL? {
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 200, response.mimeType?.hasPrefix("image/") == true,
      response.expectedContentLength < 30_000_000
    else {
      finish("服务器回应 \(status) \(response.mimeType ?? "")")
      return nil
    }
    let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
    target = file
    return file
  }
  func downloadDidFinish(_ download: WKDownload) { finish(nil) }
  func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
    finish(error.localizedDescription)
  }
}

// Turns the text pictures of a bought chapter into text, on the phone. SF draws them as
// evenly spaced lines with pinyin above every character.
enum PictureText {
  // Chapters read by an earlier version are read again.
  static let version = 2
  struct Result {
    var paragraphs: [String]
    // Characters seen in the picture, and rows whose count differs from the text.
    var expected: Int
    var missing: Int
    // Characters changed after comparing shapes and pinyin.
    var corrected = 0
    var note: String
  }
  fileprivate struct Glyph {
    let x: Int
    let width: Int
    let line: Int
    // Only characters have pinyin above them.
    let isCharacter: Bool
    let sign: Sign?
    // What a mark standing on its own looks like.
    let shape: String
    let isLow: Bool
  }
  // Marks with a plain shape are read from the picture itself, which is surer than recognition.
  fileprivate enum Sign { case quote, dots, bracket, dash }
  fileprivate struct Row {
    let paragraph: Int
    var sign: Sign?
    var count = 1
    var glyphs: [Glyph] = []
  }

  // The picture is not laid out like a chapter, so another try would not help.
  struct Unreadable: Error {}
  static func read(_ images: [CGImage]) throws -> Result {
    guard let page = Page(images), let grid = page.grid() else { throw Unreadable() }
    let paragraphs = page.paragraphs(grid)
    guard !paragraphs.isEmpty else { throw Unreadable() }
    var rows: [Row] = []
    for (index, glyphs) in paragraphs.enumerated() {
      var row = Row(paragraph: index)
      func finish() {
        if !row.glyphs.isEmpty { rows.append(row) }
        row.glyphs = []
      }
      for glyph in glyphs {
        if let sign = glyph.sign {
          finish()
          rows.append(Row(paragraph: index, sign: sign, count: max(1, (glyph.width + 6) / 24)))
          continue
        }
        // A mark stays on the row of the character before it.
        if row.glyphs.count >= 22, glyph.isCharacter { finish() }
        row.glyphs.append(glyph)
      }
      finish()
    }
    let written = rows.indices.filter { rows[$0].sign == nil }
    // One look misreads a character now and then, but seldom the same one with another stroke
    // weight. Rows that come back different get a third look, and the majority counts.
    var looks: [[Int: String]] = []
    for (weight, zoom, spread) in tries {
      let rest = looks.count < 2 ? written : written.filter { looks[0][$0] != looks[1][$0] }
      var look: [Int: String] = [:]
      for start in stride(from: 0, to: rest.count, by: 14) {
        let part = Array(rest[start..<min(rest.count, start + 14)])
        let found = try page.recognize(
          part.map { rows[$0].glyphs }, grid, weight: weight, zoom: zoom, spread: spread)
        for (index, text) in zip(part, found) { look[index] = tidy(text) }
      }
      looks.append(look)
    }
    var texts = [String](repeating: "", count: rows.count)
    for index in written {
      texts[index] = agreed(looks.compactMap { $0[index] }, expected: rows[index].glyphs.filter(\.isCharacter).count)
    }
    var result = Result(paragraphs: [], expected: 0, missing: 0, note: "")
    var isRefined = false
    if grid.hasPinyin, let refined = Refiner(page, grid)?.refine(rows, written, looks, texts) {
      texts = refined.texts
      result.corrected = refined.corrected
      isRefined = true
    }
    var joined = [String](repeating: "", count: paragraphs.count)
    var quoted = false
    var bracketed = false
    for (index, row) in rows.enumerated() {
      if index > 0, rows[index - 1].paragraph != row.paragraph { (quoted, bracketed) = (false, false) }
      switch row.sign {
      case .quote:
        quoted.toggle()
        joined[row.paragraph] += quoted ? "“" : "”"
      case .bracket:
        bracketed.toggle()
        joined[row.paragraph] += bracketed ? "【" : "】"
      case .dots:
        if !joined[row.paragraph].hasSuffix("……") { joined[row.paragraph] += "……" }
      case .dash:
        joined[row.paragraph] += String(repeating: "—", count: row.count)
      case nil:
        let expected = row.glyphs.filter(\.isCharacter).count
        var difference = abs(expected - characters(texts[index]))
        // Look again, larger and with other spacing, when a character went missing or came
        // back as a letter.
        for look in [(2, 5), (3, 8), (4, 3)] where difference > 0 && !isRefined {
          let looked = try page.recognize([row.glyphs], grid, zoom: look.0, spread: look.1)
          guard let again = looked.first.map(tidy) else { break }
          let other = abs(expected - characters(again))
          if other < difference {
            texts[index] = again
            difference = other
          }
        }
        if expected == 0, !texts[index].contains(where: { $0.isLetter || $0.isNumber }) {
          texts[index] = row.glyphs.map(\.shape).joined()
        }
        result.expected += expected
        result.missing += difference
        joined[row.paragraph] += texts[index]
      }
    }
    result.paragraphs = joined.filter { !$0.isEmpty }
    result.note = "改正 \(result.corrected) 字，行距 \(grid.pitch)，\(grid.hasPinyin ? "有" : "无")拼音"
    return result
  }

  private static func agreed(_ looks: [String], expected: Int) -> String {
    guard let first = looks.first, looks.contains(where: { $0 != first }) else { return looks.first ?? "" }
    // Looks with a character missing do not get a vote.
    let whole = looks.filter { characters($0) == expected }
    let votes = whole.isEmpty ? looks : whole
    func most<T: Hashable>(_ values: [T]) -> T? {
      let counts = values.reduce(into: [T: Int]()) { $0[$1, default: 0] += 1 }
      return values.first { counts[$0] == counts.values.max() }
    }
    let length = most(votes.map(\.count))
    let lines = votes.filter { $0.count == length }.map(Array.init)
    guard let line = lines.first else { return first }
    return String(line.indices.compactMap { index in most(lines.map { $0[index] }) })
  }

  fileprivate static func characters(_ text: String) -> Int {
    text.unicodeScalars.filter { $0.properties.isIdeographic }.count
  }

  private static func tidy(_ text: String) -> String {
    let marks: [(String, String)] = [
      (" ", ""), (",", "，"), ("!", "！"), ("?", "？"), (":", "："), (";", "；"), ("(", "（"), (")", "）"),
      ("~", "～"), ("自已", "自己"),
    ]
    // Quotes were read from the picture already; any here are misread specks.
    let text = text.replacingOccurrences(
      of: "(?<![A-Za-z])[\"'‘’“”＂＇]|[\"'‘’“”＂＇](?![A-Za-z])", with: "", options: .regularExpression)
    return marks.reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
  }

  // Stroke weight in tenths, extra zoom, and spacing for each look.
  private static let tries = [(16, 0, 5), (10, 0, 5), (16, 2, 5)]

  struct Grid {
    let pitch: Int
    let top: Int
    // Where the characters sit within a line, below any pinyin.
    let text: Range<Int>
    let hasPinyin: Bool
  }

  final class Page {
    let width: Int
    let height: Int
    // 0 is paper, 255 is ink.
    private var ink: [UInt8]

    init?(_ images: [CGImage]) {
      guard let first = images.first, images.allSatisfy({ $0.width == first.width }) else { return nil }
      width = first.width
      height = images.reduce(0) { $0 + $1.height }
      ink = [UInt8](repeating: 255, count: width * height)
      let width = width, height = height
      let drawn = ink.withUnsafeMutableBytes { bytes -> Bool in
        guard
          let context = CGContext(
            data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return false }
        var y = height
        for image in images {
          y -= image.height
          context.draw(image, in: CGRect(x: 0, y: y, width: width, height: image.height))
        }
        return true
      }
      guard drawn else { return nil }
      for index in ink.indices { ink[index] = 255 - ink[index] }
    }

    func grid() -> Grid? {
      let profile = (0..<height).map { y in
        Double((0..<width).reduce(0) { $0 + (ink[y * width + $1] > 60 ? 1 : 0) })
      }
      let mean = profile.reduce(0, +) / Double(height)
      let flat = profile.map { $0 - mean }
      let power = flat.reduce(0) { $0 + $1 * $1 } / Double(height)
      guard power > 0, height > 200 else { return nil }
      var scores: [(lag: Int, score: Double)] = []
      for lag in 14...min(160, height / 3) {
        var sum = 0.0
        for y in 0..<(height - lag) { sum += flat[y] * flat[y + lag] }
        scores.append((lag, sum / Double(height - lag) / power))
      }
      guard let best = scores.map(\.score).max(), best > 0.3,
        let pitch = scores.first(where: { item in
          item.score >= best * 0.9 && !scores.contains { abs($0.lag - item.lag) <= 2 && $0.score > item.score }
        })?.lag
      else { return nil }
      var folded = [Double](repeating: 0, count: pitch)
      for y in 0..<height { folded[y % pitch] += profile[y] }
      let low = (folded.max() ?? 0) * 0.2
      // Quiet stretches around the cycle: the longest separates lines, a second one the pinyin.
      var gaps: [(start: Int, length: Int)] = []
      for start in 0..<pitch where folded[start] < low && folded[(start + pitch - 1) % pitch] >= low {
        var length = 1
        while length < pitch, folded[(start + length) % pitch] < low { length += 1 }
        gaps.append((start, length))
      }
      gaps.sort { $0.length > $1.length }
      guard let gap = gaps.first else { return nil }
      let top = (gap.start + gap.length / 2) % pitch
      var split = 0
      if gaps.count > 1 {
        let quiet = (0..<gaps[1].length).map { (gaps[1].start + $0) % pitch }
        if let last = quiet.last {
          let phase = (last - top + pitch) % pitch
          if phase > pitch / 5, phase < pitch * 3 / 5 { split = phase }
        }
      }
      if split > 0 { return Grid(pitch: pitch, top: top, text: split..<pitch, hasPinyin: true) }
      let inked = (0..<pitch).filter { folded[($0 + top) % pitch] >= low }
      guard let first = inked.first, let last = inked.last, last > first else { return nil }
      let text = max(0, first - 2)..<min(pitch, last + 1 + (last - first) / 5)
      return Grid(pitch: pitch, top: top, text: text, hasPinyin: false)
    }

    fileprivate func band(_ line: Int, _ grid: Grid) -> Range<Int> {
      let start = grid.top - grid.pitch + line * grid.pitch
      return max(0, min(height, start + grid.text.lowerBound))..<max(0, min(height, start + grid.text.upperBound))
    }

    fileprivate func paragraphs(_ grid: Grid) -> [[Glyph]] {
      let size = grid.text.count
      var lines: [[Glyph]] = []
      for line in 0...(height / grid.pitch + 1) {
        let band = band(line, grid)
        guard band.count > size / 2 else { continue }
        let columns = (0..<width).filter { x in band.contains { ink[$0 * width + x] > 60 } }
        func runs(_ columns: [Int], gap: Int) -> [(start: Int, end: Int)] {
          columns.reduce(into: []) { runs, x in
            if let last = runs.last, x - last.end <= gap { runs[runs.count - 1].end = x } else { runs.append((x, x)) }
          }
        }
        let start = max(0, band.lowerBound - grid.text.lowerBound)
        let above = start..<max(start, band.lowerBound - size / 5)
        func isSpoken(_ run: (start: Int, end: Int)) -> Bool {
          let middle = (run.start + run.end) / 2
          return above.contains { y in
            (max(0, middle - 3)...min(width - 1, middle + 3)).contains { ink[y * width + $0] > 60 }
          }
        }
        // Parts of one character sit further apart than two marks may.
        let parts = runs(columns, gap: max(3, size * 3 / 10)).flatMap { run -> [(start: Int, end: Int)] in
          guard grid.hasPinyin, !isSpoken(run) else { return [run] }
          return runs(columns.filter { $0 >= run.start && $0 <= run.end }, gap: max(2, size / 5))
        }
        let glyphs = parts.map { run -> Glyph in
          let spoken = isSpoken(run)
          let rows = band.filter { y in (run.start...run.end).contains { ink[y * width + $0] > 60 } }
          let tall = (rows.last ?? 0) - (rows.first ?? 0) + 1
          let wide = run.end - run.start + 1
          let sinks = (rows.first ?? 0) - band.lowerBound > size / 2
          let isCharacter = grid.hasPinyin ? spoken : wide * 5 >= size * 2 && !(tall * 3 < size && sinks)
          let filled = rows.reduce(0) { sum, y in
            sum + (run.start...run.end).filter { ink[y * width + $0] > 60 }.count
          }
          // Several dots in a row leave clear columns; a full stop does not.
          let broken = (run.start...run.end).contains { x in !rows.contains { ink[$0 * width + x] > 60 } }
          var sign: Sign?
          if isCharacter {
            sign = nil
          } else if tall * 5 <= size, sinks && broken || wide * 7 <= size && tall * 7 <= size {
            sign = .dots
          } else if wide * 2 <= size, tall * 2 <= size, (rows.last ?? 0) - band.lowerBound < size * 2 / 5 {
            sign = .quote
          } else if wide * 2 <= size, wide * 4 >= size, tall * 10 >= size * 7, filled * 2 > wide * tall {
            sign = .bracket
          } else if wide * 2 > size, tall * 10 <= size, grid.hasPinyin {
            sign = .dash
          }
          let shape = tall * 2 <= size ? (wide * 2 > size ? "～" : wide >= 5 ? "。" : "，") : wide * 5 > size ? "？" : "！"
          return Glyph(x: run.start, width: wide, line: line, isCharacter: isCharacter, sign: sign, shape: shape, isLow: sinks)
        }
        if !glyphs.isEmpty { lines.append(glyphs) }
      }
      let left = lines.map { $0[0].x }.min() ?? 0
      var steps: [Int] = []
      for line in lines { for (a, b) in zip(line, line.dropFirst()) { steps.append(b.x - a.x) } }
      let step = steps.isEmpty ? size : steps.sorted()[steps.count / 2]
      var result: [[Glyph]] = []
      for line in lines {
        if result.isEmpty || line[0].x > left + step * 6 / 5 {
          result.append(line)
        } else {
          result[result.count - 1] += line
        }
      }
      return result
    }

    // A character, or the pinyin above it, centered on a board of its own.
    fileprivate func board(_ glyph: Glyph, _ grid: Grid, width side: Int, pinyin: Bool) -> [Float] {
      let band = band(glyph.line, grid)
      let height = pinyin ? grid.text.lowerBound : grid.text.count
      let top = pinyin ? band.upperBound - grid.text.upperBound : band.upperBound - grid.text.count
      let left = glyph.x + glyph.width / 2 - side / 2
      var result = [Float](repeating: 0, count: side * height)
      for y in 0..<height where top + y >= 0 && top + y < self.height {
        for x in 0..<side where left + x >= 0 && left + x < width {
          if !pinyin, left + x < glyph.x || left + x >= glyph.x + glyph.width { continue }
          result[y * side + x] = Float(ink[(top + y) * width + left + x])
        }
      }
      return result
    }

    fileprivate func recognize(
      _ rows: [[Glyph]], _ grid: Grid, weight: Int = 16, zoom: Int = 0, spread: Int = 5
    ) throws -> [String] {
      let size = grid.text.count
      let scale = max(2, 64 / size) + zoom
      let gap = max(2, size / spread)
      let leading = size * 2
      let wide = (rows.map { $0.reduce(0) { $0 + $1.width + gap } }.max() ?? 0) + size * 2
      let tall = leading * rows.count + size
      var paper = [UInt8](repeating: 255, count: wide * tall)
      for (index, row) in rows.enumerated() {
        var x = size
        for glyph in row {
          for (offset, y) in band(glyph.line, grid).enumerated() {
            for column in 0..<glyph.width {
              paper[(size / 2 + index * leading + offset) * wide + x + column] =
                255 - UInt8(min(255, Int(ink[y * width + glyph.x + column]) * weight / 10))
            }
          }
          x += glyph.width + gap
        }
      }
      let small = paper.withUnsafeMutableBytes { bytes in
        CGContext(
          data: bytes.baseAddress, width: wide, height: tall, bitsPerComponent: 8, bytesPerRow: wide,
          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage()
      }
      guard let small,
        let large = CGContext(
          data: nil, width: wide * scale, height: tall * scale, bitsPerComponent: 8, bytesPerRow: 0,
          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
      else { throw Unreadable() }
      large.interpolationQuality = .high
      large.draw(small, in: CGRect(x: 0, y: 0, width: wide * scale, height: tall * scale))
      guard let image = large.makeImage() else { throw Unreadable() }
      let request = VNRecognizeTextRequest()
      request.recognitionLanguages = ["zh-Hans"]
      request.recognitionLevel = .accurate
      request.usesLanguageCorrection = true
      try VNImageRequestHandler(cgImage: image).perform([request])
      var found = [[(x: CGFloat, text: String)]](repeating: [], count: rows.count)
      for item in request.results ?? [] {
        guard let text = item.topCandidates(1).first?.string else { continue }
        let y = (1 - item.boundingBox.midY) * CGFloat(tall)
        let row = Int((y - CGFloat(size / 2) + CGFloat(leading - size) / 2) / CGFloat(leading))
        if found.indices.contains(row) { found[row].append((item.boundingBox.minX, text)) }
      }
      return found.map { $0.sorted { $0.x < $1.x }.map(\.text).joined() }
    }
  }

  // Checks every character against three things: how the same shape was read elsewhere in the
  // chapter, how the character looks in a system font, and the pinyin SF printed above it.
  final class Refiner {
    private let page: Page
    private let grid: Grid
    private let side: Int
    private let unit: Double
    private var textHeight: Int { grid.text.count }
    private var pinyinHeight: Int { grid.text.lowerBound }

    init?(_ page: Page, _ grid: Grid) {
      unit = Double(grid.text.count) / 23
      guard unit > 0.6, unit < 2.5 else { return nil }
      (self.page, self.grid) = (page, grid)
      side = Int((31 * unit).rounded()) | 1
    }

    // The 6763 characters of GB 2312. The first 3755 are the common ones.
    private static let known: [Character] = {
      let encoding = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(
          CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
      return (0xB0...0xF7).flatMap { high in
        (0xA1...0xFE).compactMap { low -> Character? in
          let text = String(data: Data([UInt8(high), UInt8(low)]), encoding: encoding)
          guard let first = text?.unicodeScalars.first, first.properties.isIdeographic else { return nil }
          return Character(first)
        }
      }
    }()
    private static let common = 3755
    // Other readings of everyday characters. The system only knows one for each.
    private static let others: [Character: [String]] = {
      let list = """
        了liǎo 着zhuó,zháo 得dé,děi 地dì 的dì,dí 还hái,huán 都dū,dōu 长cháng,zhǎng 重chóng,zhòng \
        行háng,xíng 乐yuè,lè 觉jiào,jué 会kuài 没mò,méi 朝zhāo,cháo 调diào,tiáo 便pián,biàn \
        差chāi,cī,chà 传zhuàn,chuán 弹dàn,tán 更gèng,gēng 和huò,huó,hé 降xiáng,jiàng 角jué,jiǎo \
        藏zàng,cáng 曾zēng,céng 参shēn,cān 单shàn,dān 恶wù,ě,è 否pǐ,fǒu 给jǐ,gěi 系jì,xì \
        血xiě,xuè 说shuì,shuō 宿xiǔ,sù 吓hè,xià 呢ní,ne 么me,mó 嗯en,ēn,ńg 啊a,ā 哪něi,nǎ \
        谁shéi,shuí 什shí,shén 解xiè,jiě 强qiǎng,jiàng,qiáng 似shì,sì 熟shóu,shú 薄bó,báo \
        露lòu,lù 落là,lào,luò 模mú,mó 省xǐng,shěng 盛chéng,shèng 提dī,tí 削xuē,xiāo 约yāo,yuē \
        校jiào,xiào 仔zǎi,zǐ 择zhái,zé 占zhān,zhàn 扎zā,zhā 车jū,chē 大dài,dà 度duó,dù 番pān,fān \
        佛fú,fó 脯pú,fǔ 咖gā,kā 括kuò,guā 俩liǎ,liǎng 率lǜ,shuài 绿lù,lǜ 脉mò,mài 蒙měng,méng \
        泌bì,mì 秘bì,mì 粘nián,zhān 屏bǐng,píng 迫pǎi,pò 奇jī,qí 茄jiā,qié 翘qiào,qiáo 圈juàn,quān \
        塞sè,sāi 厦shà,xià 识zhì,shí 刷shuà,shuā 拓tà,tuò 畜xù,chù 叶xié,yè 殷yān,yīn 载zǎi,zài \
        脏zàng,zāng 折shé,zhé 只zhǐ,zhī 种chóng,zhǒng 属zhǔ,shǔ 琢zuó,zhuó 吧ba,bā 吗ma,má 她tā 它tā
        """
      var result: [Character: [String]] = [:]
      for entry in list.split(whereSeparator: \.isWhitespace) {
        guard let first = entry.first else { continue }
        result[first] = entry.dropFirst().split(separator: ",").map(String.init)
      }
      return result
    }()
    private static func readings(_ character: Character) -> [String] {
      let text = NSMutableString(string: String(character))
      CFStringTransform(text, nil, kCFStringTransformMandarinLatin, false)
      return [text as String] + (others[character] ?? [])
    }

    // Thin strokes a pixel apart should still count as close.
    private func soft(_ board: [Float]) -> [Float] {
      let height = board.count / side
      var across = board
      for y in 0..<height {
        for x in 0..<side {
          let place = y * side + x
          let before = x > 0 ? board[place - 1] : 0
          let after = x < side - 1 ? board[place + 1] : 0
          across[place] = (before + 2 * board[place] + after) / 4
        }
      }
      var result = across
      for y in 0..<height {
        for x in 0..<side {
          let place = y * side + x
          let above = y > 0 ? across[place - side] : 0
          let below = y < height - 1 ? across[place + side] : 0
          result[place] = (above + 2 * across[place] + below) / 4
        }
      }
      return result
    }
    // Zero mean and unit length, so that a product of two boards is their agreement.
    private func normalized(_ board: [Float]) -> [Float] {
      var mean: Float = 0
      vDSP_meanv(board, 1, &mean, vDSP_Length(board.count))
      var down = -mean
      var result = [Float](repeating: 0, count: board.count)
      vDSP_vsadd(board, 1, &down, &result, 1, vDSP_Length(board.count))
      var power: Float = 0
      vDSP_svesq(result, 1, &power, vDSP_Length(board.count))
      var scale = 1 / max(1, power.squareRoot())
      vDSP_vsmul(result, 1, &scale, &result, 1, vDSP_Length(board.count))
      return result
    }
    private func shifted(_ board: [Float], _ dx: Int, _ dy: Int) -> [Float] {
      if dx == 0 && dy == 0 { return board }
      let height = board.count / side
      var result = [Float](repeating: 0, count: board.count)
      for y in max(0, -dy)..<min(height, height - dy) {
        for x in max(0, -dx)..<min(side, side - dx) {
          result[y * side + x] = board[(y + dy) * side + x + dx]
        }
      }
      return result
    }
    private struct Templates {
      let count, size: Int
      // One column per template.
      let columns: [Float]
    }
    private func templates(_ boards: [[Float]]) -> Templates {
      let size = boards.first?.count ?? 0
      let rows = boards.flatMap(normalized)
      var columns = [Float](repeating: 0, count: rows.count)
      vDSP_mtrans(rows, 1, &columns, 1, vDSP_Length(size), vDSP_Length(boards.count))
      return Templates(count: boards.count, size: size, columns: columns)
    }
    // The best agreement of each board with each template, allowing small shifts.
    private func compare(_ boards: [[Float]], _ templates: Templates, dx: Int, dy: Int) -> [Float] {
      let count = vDSP_Length(boards.count * templates.count)
      var best = [Float](repeating: -1, count: Int(count))
      var now = best
      for y in -dy...dy {
        for x in -dx...dx {
          let rows = boards.flatMap { normalized(shifted($0, x, y)) }
          vDSP_mmul(
            rows, 1, templates.columns, 1, &now, 1, vDSP_Length(boards.count),
            vDSP_Length(templates.count), vDSP_Length(templates.size))
          vDSP_vmax(best, 1, now, 1, &best, 1, count)
        }
      }
      return best
    }
    private func drawn(_ texts: [String], font name: String, size: Double, height: Int, base: Double) -> [[Float]] {
      let font = CTFontCreateWithName(name as CFString, size * unit, nil)
      let color = CGColor(gray: 1, alpha: 1)
      return texts.map { text in
        var pixels = [UInt8](repeating: 0, count: side * height)
        pixels.withUnsafeMutableBytes { bytes in
          guard
            let context = CGContext(
              data: bytes.baseAddress, width: side, height: height, bitsPerComponent: 8, bytesPerRow: side,
              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
          else { return }
          let line = CTLineCreateWithAttributedString(
            NSAttributedString(
              string: text,
              attributes: [
                .init(kCTFontAttributeName as String): font,
                .init(kCTForegroundColorAttributeName as String): color,
              ]))
          let width = CTLineGetTypographicBounds(line, nil, nil, nil)
          context.textPosition = CGPoint(x: (Double(side) - width) / 2, y: base * unit)
          CTLineDraw(line, context)
        }
        return pixels.map(Float.init)
      }
    }
    private func shapes(_ characters: [Character], size: Double) -> Templates {
      templates(
        drawn(
          characters.map(String.init), font: "PingFangSC-Light", size: size, height: textHeight, base: 5
        ).map(soft))
    }
    private func sounds(_ readings: [String], size: Double) -> Templates {
      templates(
        drawn(readings, font: "ArialMT", size: size, height: pinyinHeight, base: 4).map(soft))
    }

    private struct Cell {
      let row, place: Int
      let glyph: Glyph
      var votes: [Character: Float] = [:]
    }

    fileprivate func refine(
      _ rows: [Row], _ written: [Int], _ looks: [[Int: String]], _ texts: [String]
    ) -> (texts: [String], corrected: Int)? {
      var texts = texts
      var corrected = 0
      var start = 0
      // Long chapters go in parts to keep the memory small.
      while start < written.count {
        var end = start
        var count = 0
        while end < written.count, count < 2000 {
          count += rows[written[end]].glyphs.filter(\.isCharacter).count
          end += 1
        }
        corrected += refinePart(rows, Array(written[start..<end]), looks, &texts)
        start = end
      }
      return (texts, corrected)
    }

    private func ideographs(_ text: String) -> [Character] {
      text.filter { $0.unicodeScalars.first?.properties.isIdeographic == true }
    }

    private func refinePart(
      _ rows: [Row], _ part: [Int], _ looks: [[Int: String]], _ texts: inout [String]
    ) -> Int {
      var cells: [Cell] = []
      var first: [Int: Int] = [:]
      for index in part {
        first[index] = cells.count
        for (place, glyph) in rows[index].glyphs.filter(\.isCharacter).enumerated() {
          cells.append(Cell(row: index, place: place, glyph: glyph))
        }
      }
      guard !cells.isEmpty else { return 0 }
      let faces = cells.map { page.board($0.glyph, grid, width: side, pinyin: false) }
      let voices = cells.map { page.board($0.glyph, grid, width: side, pinyin: true) }

      // What each look said about each character.
      for index in part {
        let count = rows[index].glyphs.filter(\.isCharacter).count
        guard count > 0, let first = first[index] else { continue }
        for look in looks {
          guard let text = look[index] else { continue }
          let found = ideographs(text)
          if found.count == count {
            for (place, character) in found.enumerated() { cells[first + place].votes[character, default: 0] += 1 }
          } else if !found.isEmpty {
            let match = compare(faces[first..<first + count].map(soft), shapes(found, size: 19), dx: 1, dy: 3)
            for (place, item) in aligned(match, count, found.count) {
              cells[first + place].votes[found[item], default: 0] += 1
            }
          }
        }
      }

      let voted = Set(cells.flatMap(\.votes.keys))
      let characters = Self.known + voted.subtracting(Self.known).sorted()
      let number = Dictionary(uniqueKeysWithValues: characters.enumerated().map { ($1, $0) })
      let spoken = characters.map(Self.readings)
      let readings = Array(Set(spoken.joined())).sorted()
      let reading = Dictionary(uniqueKeysWithValues: readings.enumerated().map { ($1, $0) })
      let sound = spoken.map { $0.compactMap { reading[$0] } }

      // Find the type sizes that fit best, from characters all looks agree on.
      let sure = cells.indices.filter { cells[$0].votes.count == 1 }
      let sample = stride(from: 0, to: sure.count, by: max(1, sure.count / 60)).map { sure[$0] }
      let sampled = sample.compactMap { cells[$0].votes.keys.first }
      func fit(_ sizes: [Double], _ score: (Double) -> Float) -> Double {
        sizes.map { ($0, score($0)) }.max { $0.1 < $1.1 }?.0 ?? sizes[0]
      }
      func diagonal(_ values: [Float], _ count: Int) -> Float {
        (0..<count).reduce(0) { $0 + values[$1 * count + $1] }
      }
      let faceSize = fit([19, 18, 18.5, 19.5, 20]) {
        diagonal(compare(sample.map { soft(faces[$0]) }, shapes(sampled, size: $0), dx: 1, dy: 3), sample.count)
      }
      let voiceSize = fit([11.5, 10.5, 11, 12]) {
        let texts = sampled.map { Self.readings($0)[0] }
        return diagonal(compare(sample.map { soft(voices[$0]) }, sounds(texts, size: $0), dx: 2, dy: 3), sample.count)
      }
      let shapeTemplates = shapes(characters, size: faceSize)
      let soundTemplates = sounds(readings, size: voiceSize)

      var chosen = [Character](repeating: "　", count: cells.count)
      let faceColumns = templates(faces)
      let voiceColumns = templates(voices)
      for start in stride(from: 0, to: cells.count, by: 128) {
        let range = start..<min(cells.count, start + 128)
        let alike = compare(Array(faces[range]), faceColumns, dx: 1, dy: 1)
        let sameSound = compare(Array(voices[range]), voiceColumns, dx: 1, dy: 1)
        var faceMeans: [[Float]] = []
        var voiceMeans: [[Float]] = []
        var around: [[Character: Float]] = []
        var sizes: [Int] = []
        for index in range {
          let row = (index - start) * cells.count
          // The same shape with the same pinyin is the same character.
          let group = cells.indices.filter {
            $0 == index || alike[row + $0] >= 0.88 && sameSound[row + $0] >= 0.7
          }
          var votes: [Character: Float] = [:]
          for other in group { votes.merge(cells[other].votes, uniquingKeysWith: +) }
          around.append(votes)
          sizes.append(group.count)
          let near = group.sorted { alike[row + $0] > alike[row + $1] }.prefix(8)
          faceMeans.append(mean(near.map { faces[$0] }))
          voiceMeans.append(mean(near.map { voices[$0] }))
        }
        let faceScores = compare(faceMeans.map(soft), shapeTemplates, dx: 1, dy: 3)
        let voiceScores = compare(voiceMeans.map(soft), soundTemplates, dx: 2, dy: 3)
        for index in range {
          let face = (index - start) * characters.count
          let voice = (index - start) * readings.count
          func evidence(_ item: Int) -> Float {
            faceScores[face + item] + 0.8 * (sound[item].map { voiceScores[voice + $0] }.max() ?? 0)
          }
          let own = cells[index].votes
          let ownTotal = max(1, own.values.reduce(0, +))
          let group = around[index - start]
          let groupTotal = max(1, group.values.reduce(0, +))
          var best: (item: Int, score: Float) = (0, -9)
          for item in characters.indices {
            var score = evidence(item)
            let character = characters[item]
            if let votes = group[character] {
              // Recognition weighs less for a character hardly anyone uses.
              let weight: Float = item < Self.common ? 0.2 : item < Self.known.count ? 0.1 : 0.05
              // The more often a shape appears, the less a single reading of it counts.
              let single: Float = own.isEmpty ? 0 : sizes[index - start] >= 4 ? 0.2 : 0.5
              let share = single * (own[character] ?? 0) / ownTotal + (1 - single) * votes / groupTotal
              score += weight * share
            } else if item >= Self.common {
              score -= 0.03
            }
            if score > best.score { best = (item, score) }
          }
          chosen[index] = characters[best.item]
        }
      }

      var corrected = 0
      for index in part {
        let row = rows[index]
        let count = row.glyphs.filter(\.isCharacter).count
        guard let first = first[index] else { continue }
        let picked = Array(chosen[first..<first + count])
        let text = texts[index]
        let before = ideographs(text)
        corrected += before.count == count ? zip(before, picked).filter { $0 != $1 }.count : count - min(count, before.count)
        texts[index] = rebuilt(row, picked, text)
      }
      return corrected
    }

    private func mean(_ boards: [[Float]]) -> [Float] {
      guard let first = boards.first, boards.count > 1 else { return boards.first ?? [] }
      var sum = first
      for board in boards.dropFirst() {
        // Line up with the first before adding.
        let target = normalized(first)
        var best: (board: [Float], score: Float) = (board, -1)
        for y in -1...1 {
          for x in -1...1 {
            let moved = shifted(board, x, y)
            let score = vDSP.dot(normalized(moved), target)
            if score > best.score { best = (moved, score) }
          }
        }
        sum = vDSP.add(sum, best.board)
      }
      return sum
    }

    // Pairs characters with recognized ones when some are missing or extra.
    private func aligned(_ match: [Float], _ count: Int, _ found: Int) -> [(Int, Int)] {
      var best = [[Float]](repeating: [Float](repeating: 0, count: found + 1), count: count + 1)
      for i in 1...count {
        for j in 1...found {
          best[i][j] = max(
            best[i - 1][j], best[i][j - 1], best[i - 1][j - 1] + match[(i - 1) * found + j - 1] - 0.35)
        }
      }
      var pairs: [(Int, Int)] = []
      var (i, j) = (count, found)
      while i > 0, j > 0 {
        if best[i][j] == best[i - 1][j] {
          i -= 1
        } else if best[i][j] == best[i][j - 1] {
          j -= 1
        } else {
          (i, j) = (i - 1, j - 1)
          pairs.append((i, j))
        }
      }
      return pairs
    }

    private func rebuilt(_ row: Row, _ picked: [Character], _ text: String) -> String {
      let places = row.glyphs.count - picked.count
      var marks = text.filter { $0.unicodeScalars.first?.properties.isIdeographic != true }
      if text.count == row.glyphs.count {
        // One to one: a letter under pinyin was a misread character, not a mark.
        marks = String(zip(text, row.glyphs).filter { !$0.1.isCharacter }.map(\.0))
      } else if marks.count != places, ideographs(text).count == picked.count,
        marks.contains(where: { $0.isLetter || $0.isNumber })
      {
        // Letters may sit together as one shape, so keep the row as it was read.
        var rest = picked[...]
        return String(text.map { $0.unicodeScalars.first?.properties.isIdeographic == true ? rest.removeFirst() : $0 })
      } else if marks.count != places {
        marks = marks.filter { !$0.isLetter && !$0.isNumber }
      }
      var characters = picked[...]
      var signs = marks.count == places ? Array(marks)[...] : []
      return row.glyphs.map { glyph -> String in
        if glyph.isCharacter { return String(characters.removeFirst()) }
        guard let sign = signs.popFirst() else { return glyph.shape }
        // Commas and full stops sit low; everything else does not.
        return sign.unicodeScalars.first?.properties.isIdeographic != true
          && (glyph.isLow == "，。、.".contains(sign) || sign.isLetter || sign.isNumber || "～—-".contains(sign))
          ? String(sign) : glyph.shape
      }.joined()
    }
  }
}

@MainActor
final class ReaderModel: ObservableObject {
  static let home = URL(string: "https://m.sfacg.com/")!
  static let search = URL(string: "search.html", relativeTo: home)!.absoluteURL
  static let shelf = URL(string: "sheets/", relativeTo: home)!.absoluteURL
  static let account = URL(string: "my/", relativeTo: home)!.absoluteURL
  static let login = URL(string: "login", relativeTo: home)!.absoluteURL
  static let resetPassword = URL(string: "https://passport.sfacg.com/FindPassword.aspx")!
  static let initial = URL(string: "c/9385832/", relativeTo: home)!.absoluteURL
  let library: Library
  let start: URL
  @Published var qqLogin = false

  // QQ only returns one-tap sign-ins to browsers on Tencent's own list, otherwise to
  // Safari. The QR page instead collects the result itself, so the session is created
  // in this web view. The OAuth client, redirect URI and state remain SF's own.
  // QQ blocks codes handed over on the same phone as risky, so they must be scanned.
  static let tencentHosts: Set<String> = [
    "graph.qq.com", "xui.ptlogin2.qq.com", "ui.ptlogin2.qq.com", "ssl.ptlogin2.qq.com",
    "ptlogin2.qq.com", "xui.ptlogin2.tencent.com", "ptlogin2.graph.qq.com",
    "ssl.ptlogin2.graph.qq.com", "connect.qq.com",
  ]
  static func qrAuthorization(_ official: URL) -> URL? {
    guard var parts = URLComponents(url: official, resolvingAgainstBaseURL: false),
      let query = parts.percentEncodedQuery, !query.isEmpty
    else { return nil }
    parts.path = "/oauth2.0/show"
    parts.percentEncodedQuery = "which=Login&display=pc&" + query
    return parts.url
  }
  static func isLoginCode(_ text: String) -> Bool {
    guard let parts = URLComponents(string: text) else { return false }
    // Tencent's codes name an http address. It is only recognized, never loaded here.
    return ["http", "https"].contains(parts.scheme ?? "") && parts.host == "txz.qq.com" && parts.path == "/p"
      && parts.queryItems?.contains { $0.name == "k" && $0.value?.isEmpty == false } == true
  }
  private func visibleCode() async -> UIImage? {
    guard let web, let host = web.url?.host, Self.tencentHosts.contains(host),
      let page = try? await web.takeSnapshot(configuration: nil),
      let image = CIImage(image: page)?.samplingNearest().transformed(by: .init(scaleX: 2, y: 2)),
      let detector = CIDetector(
        ofType: CIDetectorTypeQRCode, context: nil,
        options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
    else { return nil }
    let codes = detector.features(in: image).compactMap { $0 as? CIQRCodeFeature }
    guard let code = codes.first(where: { Self.isLoginCode($0.messageString ?? "") })
    else { return nil }
    let area = code.bounds.insetBy(dx: -code.bounds.width * 0.12, dy: -code.bounds.height * 0.12)
      .intersection(image.extent)
    guard let crop = CIContext().createCGImage(image, from: area) else { return nil }
    return UIImage(cgImage: crop)
  }
  func shareCode() {
    Task {
      if let image = await visibleCode() {
        sharedCode = SharedCode(image: image)
      } else {
        missingCode = true
      }
    }
  }
  @Published var sharedCode: SharedCode?

  @Published var awaitingLogin = false
  @Published var loginStatus: String?
  var returnChapter: URL?
  var loginAttempt: Task<Void, Never>?
  func verifyLogin(retry: Bool = false) {
    guard awaitingLogin else { return }
    loginAttempt?.cancel()
    loginStatus = "正在确认 SF 登录状态…"
    library.refreshSession(afterLogin: true) { [weak self] state in
      guard let self, self.awaitingLogin, self.library.visit != nil else { return }
      switch state {
      case .member:
        self.awaitingLogin = false
        self.qqLogin = false
        if let chapter = self.returnChapter {
          self.returnChapter = nil
          self.loginStatus = "登录成功"
          self.go(chapter)
          self.loginAttempt = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            self?.loginStatus = nil
          }
        } else {
          self.loginStatus = nil
          self.library.accountConfirmed()
        }
      case .guest, .unknown, .checking:
        if retry {
          self.loginAttempt = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { self?.verifyLogin() }
          }
        } else {
          self.loginStatus = state == .guest ? "应用内尚未登录 SF" : "暂时无法确认登录状态"
        }
      }
    }
  }
  func trackLogin(_ url: URL) {
    guard Self.supported(url) else { return }
    let path = url.path.lowercased()
    if awaitingLogin && Self.isChapter(url) {
      // Reading resumed. Refresh quietly instead of keeping the sign-in bar over the page.
      awaitingLogin = false
      loginAttempt?.cancel()
      loginStatus = nil
      returnChapter = nil
      library.refreshSession()
    } else if url.host == "m.sfacg.com" && path == "/login" {
      awaitingLogin = true
      library.session = .guest
      loginStatus = nil
    } else if awaitingLogin && (url.host == "m.sfacg.com" || path == "/oauth/qq/authsuccess.ashx") {
      verifyLogin(retry: true)
    }
  }

  @Published var missingCode = false
  init(_ library: Library, start: URL) {
    self.library = library
    self.start = start
    pending = start
    if let saved = ChapterCache.shared.chapter(start) {
      chapter = saved
      Task { [weak self] in self?.opened(saved, title: ChapterCache.shared.bookTitle(start)) }
    }
  }
  // The page the web view was last asked for. It tells an offline failure of the
  // chapter being read apart from a failed visit to some other page.
  var pending: URL?
  func navigating(to url: URL) {
    pending = url
    guard !(reading && chapter?.url.path == url.path),
      let saved = ChapterCache.shared.chapter(url)
    else { return }
    chapter = saved
    original = false
    error = nil
    opened(saved, title: ChapterCache.shared.bookTitle(url))
  }
  func committed(_ url: URL?) {
    if let chapter, chapter.cached, chapter.url.path == url?.path { return }
    chapter = url.flatMap { ChapterCache.shared.chapter($0) }
    original = false
  }
  func failed(_ message: String) {
    loading = false
    if let chapter, chapter.cached, chapter.url.path == pending?.path {
      self.chapter?.offline = true
    } else {
      error = message
    }
  }
  private func opened(_ chapter: Chapter, title: String) {
    UserDefaults.standard.set(chapter.url.absoluteString, forKey: "lastChapter")
    library.remember(chapter, title: title)
  }
  @Published var chapter: Chapter?
  @Published var original = false
  @Published var loading = false
  @Published var error: String?
  @Published var current: URL?
  weak var web: WKWebView?
  var reading: Bool { chapter != nil && !original && error == nil }
  static func supported(_ url: URL) -> Bool {
    guard url.scheme == "https", let host = url.host?.lowercased(),
      url.user == nil, url.password == nil
    else { return false }
    return host == "sfacg.com" || host.hasSuffix(".sfacg.com")
  }
  static func isChapter(_ url: URL) -> Bool {
    supported(url) && ["m.sfacg.com", "book.sfacg.com"].contains(url.host ?? "")
      && url.path.range(
        of: #"^/(c/\d+|vip/c/\d+|Novel/\d+/\d+/\d+)/?$"#,
        options: [.regularExpression, .caseInsensitive]) != nil
  }
  static func clean(_ url: URL) -> URL? {
    guard supported(url), let host = url.host else { return nil }
    var parts = URLComponents()
    parts.scheme = "https"
    parts.host = host
    parts.path = url.path
    return parts.url
  }
  var resume: URL {
    if let raw = UserDefaults.standard.string(forKey: "lastChapter"),
      let url = URL(string: raw), Self.isChapter(url), let clean = Self.clean(url)
    {
      return clean
    }
    return Self.initial
  }
  var browserTitle: String {
    if qqLogin { return "QQ 授权" }
    if let current {
      if Self.isChapter(current) { return "官方章节" }
      if current.path.hasPrefix("/i/") { return "本书目录" }
      if current.path.hasPrefix("/b/") { return "作品详情" }
    }
    switch current?.path.lowercased() {
    case "/login": return "官方登录"
    case "/findpassword.aspx": return "设置或找回密码"
    case "/my": return "我的"
    case "/sheets": return "书架"
    case "/search.html": return "搜索"
    case "/", "": return "发现"
    default: return "SF Duo"
    }
  }
  func go(_ url: URL) {
    guard Self.supported(url) else { return }
    if url == Self.account, let chapter { returnChapter = chapter.url }
    error = nil
    navigating(to: url)
    web?.load(URLRequest(url: url))
  }
  func reload() {
    let retry = error != nil || chapter?.offline == true ? pending : nil
    error = nil
    if let retry { go(retry) } else if web?.url == nil { go(resume) } else { web?.reload() }
  }
  func back() {
    if error != nil && chapter != nil {
      error = nil
      return
    }
    error = nil
    if awaitingLogin {
      awaitingLogin = false
      loginAttempt?.cancel()
      loginStatus = nil
      qqLogin = false
      library.visit = nil
      return
    }
    if original && chapter != nil {
      original = false
      return
    }
    guard let web, chapter?.offline != true else {
      library.visit = nil
      return
    }
    if let current, Self.isChapter(current) {
      if let item = web.backForwardList.backList.reversed().first(where: {
        Self.supported($0.url)
          && ($0.url.path.hasPrefix("/i/") || $0.url.path.hasPrefix("/b/")
            || $0.url.path.hasPrefix("/Novel/") && !Self.isChapter($0.url))
      }) {
        web.go(to: item)
      } else {
        library.visit = nil
      }
    } else if qqLogin || current?.path.lowercased() == "/login" {
      if let item = web.backForwardList.backList.reversed().first(where: { Self.isChapter($0.url) })
      {
        web.go(to: item)
      } else {
        library.visit = nil
      }
    } else if web.canGoBack {
      web.goBack()
    } else {
      library.visit = nil
    }
  }
  static func parse(_ data: [String: Any]?, url: URL) -> Chapter? {
    guard let data, let paragraphs = data["paragraphs"] as? [String], !paragraphs.isEmpty
    else { return nil }
    return chapter(data, text: paragraphs.joined(separator: "\n"), url: url)
  }
  static func chapter(_ data: [String: Any], text: String, url: URL) -> Chapter? {
    guard let cleanURL = clean(url) else { return nil }
    func link(_ name: String) -> URL? {
      guard let raw = data[name] as? String, let link = URL(string: raw), supported(link)
      else { return nil }
      return clean(link)
    }
    let catalog = link("catalog")
    var book = link("book")
    if book == nil, let catalog, catalog.path.hasPrefix("/i/") {
      book = URL(string: "b/" + catalog.lastPathComponent + "/", relativeTo: home)?.absoluteURL
    }
    return Chapter(
      url: cleanURL, title: data["title"] as? String ?? "正文",
      text: text,
      prev: link("prev"), next: link("next"), catalog: catalog, book: book,
      fraction: min(1, max(0, data["fraction"] as? Double ?? 0)))
  }
  // Keep a picture chapter the page is showing, then read it in the app like any other.
  private var grabbing: String?
  func receivePictures(_ about: [String: Any], url: URL) {
    guard ChapterCache.enabled, let web, grabbing != url.path,
      !(chapter?.cached == true && chapter?.url.path == url.path),
      let page = Self.chapter(about, text: "", url: url)
    else { return }
    grabbing = url.path
    let title = about["bookTitle"] as? String ?? ""
    opened(page, title: title)
    Task { [weak self, weak web] in
      defer { if self?.grabbing == url.path { self?.grabbing = nil } }
      guard let web else { return }
      let result = await PictureGrabber.grab(web)
      guard !result.strips.isEmpty else {
        DownloadLog.add("阅读「\(page.title)」：图片没有保存。\(result.note)")
        return
      }
      guard ChapterCache.shared.save(page, strips: result.strips, bookTitle: title),
        let self, web.url?.path == url.path, self.chapter == nil, self.error == nil
      else { return }
      self.chapter = ChapterCache.shared.chapter(url)
    }
  }
  // Turn the pictures into text once, and switch to it if the chapter is still open.
  @Published var converting = false
  func readPictures() async {
    guard let url = chapter?.url, chapter?.text.isEmpty == true, !converting else { return }
    converting = true
    let note = await ChapterCache.shared.readPictures(url)
    converting = false
    guard let note else { return }
    DownloadLog.add("阅读「\(chapter?.title ?? "")」：\(note)")
    guard let current = chapter, current.url == url, var read = ChapterCache.shared.chapter(url),
      !read.text.isEmpty
    else { return }
    read.offline = current.offline
    chapter = read
  }
  func showScans(_ show: Bool) {
    guard var chapter, !chapter.scans.isEmpty else { return }
    chapter.pictures = show ? chapter.scans : []
    self.chapter = chapter
  }
  func receive(_ data: [String: Any]?, denied: Bool, url: URL) {
    guard let data, let parsed = Self.parse(data, url: url) else {
      // SF decides who may read. Its sign-in or purchase prompt outranks a saved copy.
      if denied { ChapterCache.shared.remove([ChapterCache.key(url)]) }
      if denied || chapter?.cached != true || chapter?.url.path != url.path { chapter = nil }
      return
    }
    let prefs = UserDefaults.standard
    if !prefs.bool(forKey: "reader.migrated") {
      if prefs.object(forKey: "reader.font") == nil, let f = data["font"] as? Int {
        prefs.set(min(28, max(15, f)), forKey: "reader.font")
      }
      if prefs.object(forKey: "reader.dark") == nil, let d = data["dark"] as? Bool {
        prefs.set(d, forKey: "reader.dark")
      }
      if prefs.object(forKey: "reader.mode") == nil, let m = data["mode"] as? String,
        ["auto", "single", "double"].contains(m)
      {
        prefs.set(m, forKey: "reader.mode")
      }
      prefs.set(true, forKey: "reader.migrated")
    }
    chapter = parsed
    if let chapter {
      let title = data["bookTitle"] as? String ?? ""
      opened(chapter, title: title)
      ChapterCache.shared.save(chapter, bookTitle: title)
    }
  }
}

struct SharedCode: Identifiable {
  let id = UUID()
  let image: UIImage
}
struct ShareSheet: UIViewControllerRepresentable {
  let image: UIImage
  func makeUIViewController(context: Context) -> UIActivityViewController {
    UIActivityViewController(activityItems: [image], applicationActivities: nil)
  }
  func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct ReaderScreen: View {
  @StateObject private var model: ReaderModel
  init(library: Library, start: URL) {
    _model = StateObject(wrappedValue: ReaderModel(library, start: start))
  }
  @AppStorage("reader.font") private var font = 19
  @AppStorage("reader.portraitFont") private var portraitFont = 0
  private var portraitSize: Int { portraitFont == 0 ? max(font, 24) : portraitFont }
  @AppStorage("reader.mode") private var mode = "auto"
  @AppStorage("reader.dark") private var dark =
    (UITraitCollection.current.userInterfaceStyle == .dark)
  @AppStorage(PageTone.setting) private var light = PageTone.cream
  @ObservedObject private var typefaces = Typefaces.shared
  private var tone: PageTone { dark ? .night : light }
  @State private var settings = false
  @State private var download: DownloadTarget?
  @State private var offline = false
  private var downloadTarget: DownloadTarget? {
    let library = model.library
    if model.reading, let chapter = model.chapter {
      guard let page = chapter.book ?? chapter.catalog, let number = Book.number(page) else {
        return nil
      }
      return DownloadTarget(
        title: library.title(number), number: number, after: chapter.url, afterTitle: chapter.title)
    }
    guard let page = model.current, let number = Book.number(page) else { return nil }
    return library.target(number)
  }
  private var paper: Color { tone.paper }
  private var ink: Color { Color(uiColor: tone.ink) }
  private var accent: Color {
    dark ? Color(red: 0.5, green: 0.8, blue: 0.72) : Color(red: 0.1, green: 0.38, blue: 0.32)
  }
  private func icon(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol).frame(width: 44, height: 44).contentShape(Rectangle())
    }
    .accessibilityLabel(label)
  }
  private var more: some View {
    Menu {
      if let toc = model.chapter?.catalog {
        Button("本书目录", systemImage: "list.bullet") { model.go(toc) }
      }
      if let book = model.chapter?.book {
        Button("作品详情", systemImage: "book.closed") { model.go(book) }
      }
      if let target = downloadTarget {
        Button("下载后面的章节", systemImage: "arrow.down.circle") { download = target }
      }
      Button("离线章节", systemImage: "tray.full") { offline = true }
      Button("首页", systemImage: "house") { model.library.show(.home) }
      Button("搜索小说", systemImage: "magnifyingglass") { model.library.show(.search) }
      Button("我的书架", systemImage: "books.vertical") { model.library.show(.shelf) }
      Button("登录与个人中心", systemImage: "person.crop.circle") { model.go(ReaderModel.account) }
      Divider()
      if model.reading {
        if let chapter = model.chapter, !chapter.scans.isEmpty {
          if chapter.pictures.isEmpty {
            Button("对照 SF 原图", systemImage: "photo") { model.showScans(true) }
          } else {
            Button("回到文字", systemImage: "text.alignleft") { model.showScans(false) }
          }
        }
        Button("查看官方原页", systemImage: "doc.text") { model.original = true }
      } else {
        Button("继续阅读", systemImage: "book") { model.go(model.resume) }
      }
      Button("重新载入", systemImage: "arrow.clockwise", action: model.reload)
    } label: {
      Image(systemName: "ellipsis.circle").frame(width: 44, height: 44).contentShape(Rectangle())
    }.accessibilityLabel("更多")
  }
  private var navigation: some View {
    HStack(spacing: 0) {
      icon("chevron.left", "返回", action: model.back)
      Text(model.reading ? (model.chapter?.heading ?? "") : model.browserTitle)
        .font(.system(size: 15, weight: .medium)).lineLimit(1).frame(
          maxWidth: .infinity, alignment: .leading)
      if model.reading {
        if let toc = model.chapter?.catalog {
          icon("list.bullet", "目录") { model.go(toc) }
        }
        if let target = downloadTarget {
          icon("arrow.down.circle", "下载后面的章节") { download = target }
        }
        icon("textformat.size", "排版") { settings = true }
      } else {
        if let target = downloadTarget {
          icon("arrow.down.circle", "下载章节") { download = target }
        }
        icon("book", "继续阅读") {
          if model.chapter != nil { model.original = false } else { model.go(model.resume) }
        }
        icon("magnifyingglass", "搜索") { model.library.show(.search) }
        icon("person.crop.circle", "登录与个人中心") { model.go(ReaderModel.account) }
      }
      more
    }
    .font(.system(size: 18, weight: .medium)).padding(.horizontal, 8).frame(height: 50)
    .foregroundStyle(model.reading ? ink : Color.primary)
    .tint(model.reading ? accent : Color.primary)
    .buttonStyle(.plain)
  }
  var body: some View {
    GeometryReader { window in
      let safe = window.safeAreaInsets
      let side = max(safe.leading, safe.trailing)
      // Duo reserves a vertical strip at the camera. Only use it for controls
      // when the status bar is hidden and the strip is tall enough.
      let paged = model.reading && model.chapter?.pictures.isEmpty == true
      let rail =
        paged && safe.trailing >= 64 && safe.top == 0
        && window.size.height > window.size.width + side && window.size.height > side + 430
      let innerPortrait = window.size.width >= 560 && window.size.height > window.size.width
      let landscapeCorner =
        paged && side >= 76 && safe.top == 0 && window.size.width > window.size.height
        && window.size.height + safe.bottom >= 440
      ZStack {
        (model.reading ? paper : Color(uiColor: .systemBackground)).ignoresSafeArea()
        VStack(spacing: 0) {
          if !rail {
            navigation
              .padding(.vertical, landscapeCorner ? max(0, (side - 60) / 2) : 0)
            Rectangle().fill(model.loading && !model.reading ? accent : .secondary.opacity(0.16))
              .frame(height: 1)
          }
          if model.qqLogin {
            VStack(alignment: .leading, spacing: 6) {
              HStack(spacing: 12) {
                Button("SF 密码登录", systemImage: "key") { model.go(ReaderModel.login) }
                  .buttonStyle(.borderedProminent)
                Button("发送二维码", systemImage: "square.and.arrow.up", action: model.shareCode)
                  .buttonStyle(.bordered)
              }.font(.subheadline.bold()).tint(accent)
              Text("二维码需显示在另一块屏幕上，再用手机 QQ 扫一扫。提示有风险时请改用 SF 密码登录")
                .font(.footnote).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
              .padding(.horizontal, 16).padding(.vertical, 10).background(.thinMaterial)
          } else if model.awaitingLogin || model.loginStatus != nil {
            HStack {
              Text(model.loginStatus ?? "登录成功后将自动返回").font(
                .footnote
              ).lineLimit(2)
              Spacer()
              if model.awaitingLogin {
                if model.current?.path.lowercased() == "/login" {
                  Button("设置或找回密码") { model.go(ReaderModel.resetPassword) }
                    .font(.footnote.bold()).frame(minHeight: 40)
                }
                Button("检查登录") { model.verifyLogin() }.font(.footnote.bold()).frame(minHeight: 40)
              }
            }.padding(.horizontal, 16).frame(minHeight: 40).background(.thinMaterial)
          }
          ZStack {
            ReaderWebView(model: model)
              .opacity(model.reading ? 0 : 1)
              .accessibilityHidden(model.reading).allowsHitTesting(!model.reading)
            if model.reading, let chapter = model.chapter, !chapter.pictures.isEmpty {
              PicturePages(
                chapter: chapter, font: innerPortrait ? portraitSize : font, dark: dark,
                paper: paper, go: model.go
              )
              .overlay(alignment: .bottom) {
                if model.converting {
                  HStack(spacing: 8) {
                    ProgressView()
                    Text("正在转成文字").font(.footnote)
                  }.padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule()).padding(.bottom, 20)
                }
              }
              .task { await model.readPictures() }
              .id(chapter.url).foregroundStyle(ink).tint(accent)
            } else if model.reading, let chapter = model.chapter {
              Pages(
                chapter: chapter, font: innerPortrait ? portraitSize : font, face: typefaces.active,
                mode: mode, tone: tone, side: landscapeCorner ? safe : EdgeInsets(), rail: rail ? safe.trailing : 0,
                bottom: safe.bottom,
                actions: AnyView(
                  VStack(spacing: 6) {
                    icon("chevron.left", "返回", action: model.back)
                    if let toc = chapter.catalog {
                      icon("list.bullet", "目录") { model.go(toc) }
                    }
                    if let target = downloadTarget {
                      icon("arrow.down.circle", "下载后面的章节") { download = target }
                    }
                    icon("textformat.size", "排版") { settings = true }
                    more
                  }.font(.system(size: 19, weight: .medium)).buttonStyle(.plain)),
                go: model.go
              )
              .foregroundStyle(ink).tint(accent)
            }
            if let error = model.error {
              VStack(spacing: 16) {
                Text("暂时无法载入").font(.headline)
                Text(error).font(.footnote)
                Button("重试", action: model.reload).buttonStyle(.borderedProminent)
                Button("发现小说") { model.library.show(.home) }
              }.padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
                .padding()
            }
          }
        }
      }
    }
    .onDisappear { model.loginAttempt?.cancel() }
    .statusBarHidden(model.reading)
    .alert("没有找到有效的二维码", isPresented: $model.missingCode) {
      Button("好", role: .cancel) {}
    } message: {
      Text("请切换到扫码登录。二维码失效时点它刷新。")
    }
    .sheet(item: $model.sharedCode) { ShareSheet(image: $0.image) }
    .sheet(isPresented: $settings) {
      ReadingPreferences()
    }
    .sheet(item: $download) { target in
      DownloadPanel(target: target) { url in
        download = nil
        model.go(url)
      }.tint(.teal)
    }
    .sheet(isPresented: $offline) {
      CachePanel { url in
        offline = false
        model.go(url)
      }.tint(.teal)
    }
  }
}

enum PageMotion: String, CaseIterable {
  static let setting = "reader.motion"
  // How long a turn takes, in seconds.
  static let timeSetting = "reader.motionTime"
  static let usualTime = 0.9
  static let times = 0.3...2.0
  // How far the curling paper may lean, in degrees.
  static let angleSetting = "reader.motionAngle"
  static let usualAngle = 45.0
  static let angles = 15.0...80.0
  case curl, cover, slide, none
  var name: String {
    switch self {
    case .curl: "仿真"
    case .cover: "覆盖"
    case .slide: "平移"
    case .none: "无"
    }
  }
}

// The colors of a page.
enum PageTone: String, CaseIterable {
  // Holds the daytime choice. Night is kept apart, so that the day's color comes back.
  static let setting = "reader.paper"
  case white, cream, sepia, green, night
  var name: String {
    switch self {
    case .white: "白色"
    case .cream: "米白"
    case .sepia: "浅黄"
    case .green: "浅绿"
    case .night: "夜间"
    }
  }
  var paper: Color {
    switch self {
    case .white: Color(red: 1, green: 1, blue: 1)
    case .cream: Color(red: 0.976, green: 0.965, blue: 0.926)
    case .sepia: Color(red: 0.965, green: 0.906, blue: 0.780)
    case .green: Color(red: 0.808, green: 0.914, blue: 0.827)
    case .night: Color(red: 0.075, green: 0.09, blue: 0.095)
    }
  }
  var ink: UIColor {
    switch self {
    case .white: UIColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1)
    case .cream: UIColor(red: 0.16, green: 0.16, blue: 0.14, alpha: 1)
    case .sepia: UIColor(red: 0.25, green: 0.18, blue: 0.10, alpha: 1)
    case .green: UIColor(red: 0.11, green: 0.20, blue: 0.14, alpha: 1)
    case .night: UIColor(white: 0.86, alpha: 1)
    }
  }
}

// The Chinese fonts of this iPhone: those it has, those iOS fetches from Apple when they are first
// used, and font files the reader brought along.
@MainActor final class Typefaces: ObservableObject {
  static let shared = Typefaces()
  static let setting = "reader.typeface"
  struct Family: Identifiable, Sendable {
    let id: String
    let name: String
    // The PostScript name of the family's regular font.
    let face: String
    var bytes = 0
    var isHere = false
    var file: URL?
  }
  private final class Job: @unchecked Sendable { var isStopped = false }
  @Published private(set) var families: [Family] = []
  @Published private(set) var imported: [Family] = []
  // How far each download is, from 0 to 1.
  @Published private(set) var progress: [String: Double] = [:]
  @Published var problem: String?
  // The font pages are set in now, empty for the system's own.
  @Published private(set) var active = ""
  private var jobs: [String: Job] = [:]
  nonisolated private static let folder = URL.applicationSupportDirectory.appending(path: "Fonts")
  private var wanted: String {
    get { UserDefaults.standard.string(forKey: Self.setting) ?? "" }
    set { UserDefaults.standard.set(newValue, forKey: Self.setting) }
  }
  var activeName: String {
    if active.isEmpty { return "系统默认" }
    if let family = (imported + families).first(where: { $0.face == active }) { return family.name }
    return UIFont(name: active, size: 17).map { Self.name(CTFontCopyFontDescriptor($0)) } ?? active
  }
  private init() {
    let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
    imported = files.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap(Self.register)
    let face = wanted
    guard !face.isEmpty else { return }
    if Self.isUsable(face) {
      active = face
    } else {
      // A downloaded font has to be asked for again after each start. Do not fetch it anew here:
      // if iOS removed it, pages use the system's font until it is chosen again.
      Self.match(face, mayDownload: false) { _ in true } done: { [weak self] isReady, _ in
        if isReady, self?.wanted == face { self?.active = face }
      }
    }
  }
  nonisolated private static func isUsable(_ face: String) -> Bool {
    UIFont(name: face, size: 17)?.fontName == face
  }
  func choose(_ family: Family?) {
    problem = nil
    guard let family else {
      (wanted, active) = ("", "")
      return
    }
    if Self.isUsable(family.face) {
      (wanted, active) = (family.face, family.face)
      return
    }
    guard jobs[family.id] == nil else { return }
    let job = Job()
    jobs[family.id] = job
    progress[family.id] = 0
    Self.match(family.face, mayDownload: true) { part in
      Task { @MainActor in
        if self.jobs[family.id] === job { self.progress[family.id] = part }
      }
      return !job.isStopped
    } done: { [weak self] isReady, message in
      guard let self, self.jobs[family.id] === job else { return }
      self.jobs[family.id] = nil
      self.progress[family.id] = nil
      if isReady {
        if let place = self.families.firstIndex(where: { $0.id == family.id }) {
          self.families[place].isHere = true
        }
        (self.wanted, self.active) = (family.face, family.face)
      } else if !job.isStopped {
        self.problem = "“\(family.name)”没有下载成功。" + (message ?? "请检查网络后再试。")
      }
    }
  }
  func stop(_ family: Family) {
    jobs[family.id]?.isStopped = true
    jobs[family.id] = nil
    progress[family.id] = nil
  }
  // Asks iOS for one of its own fonts. The answers come on another thread.
  nonisolated private static func match(
    _ face: String, mayDownload: Bool, step: @escaping @Sendable (Double) -> Bool,
    done: @escaping @MainActor @Sendable (Bool, String?) -> Void
  ) {
    let wish = CTFontDescriptorCreateWithAttributes([kCTFontNameAttribute: face] as CFDictionary)
    CTFontDescriptorMatchFontDescriptorsWithProgressHandler([wish] as CFArray, nil) { state, info in
      let info = info as NSDictionary
      switch state {
      case .willBeginDownloading: return mayDownload && step(0)
      case .downloading:
        return step(((info[kCTFontDescriptorMatchingPercentage] as? Double) ?? 0) / 100)
      case .didFailWithError:
        let message = (info[kCTFontDescriptorMatchingError] as? NSError)?.localizedDescription
        Task { @MainActor in done(false, message) }
        return false
      case .didFinish:
        let isReady = isUsable(face)
        Task { @MainActor in done(isReady, nil) }
        return true
      default: return true
      }
    }
  }
  // Reads the list from iOS, so that it always is what this iPhone offers.
  func load() async {
    let found = await Task.detached { Self.read() }.value
    families = found
  }
  nonisolated private static func read() -> [Family] {
    func value(_ font: CTFontDescriptor, _ key: CFString) -> Any? { CTFontDescriptorCopyAttribute(font, key) }
    let here = CTFontCollectionCreateMatchingFontDescriptors(
      CTFontCollectionCreateFromAvailableFonts(nil)) as? [CTFontDescriptor] ?? []
    let offered = CTFontDescriptorCreateMatchingFontDescriptors(
      CTFontDescriptorCreateWithAttributes([kCTFontDownloadableAttribute: true] as CFDictionary),
      NSSet(object: kCTFontDownloadableAttribute)) as? [CTFontDescriptor] ?? []
    var groups: [String: [(font: CTFontDescriptor, isHere: Bool)]] = [:]
    func add(_ font: CTFontDescriptor, isHere: Bool) {
      guard let family = value(font, kCTFontFamilyNameAttribute) as? String,
        // The system's own font is always the first choice.
        !family.hasPrefix("."), !family.hasPrefix("PingFang")
      else { return }
      groups[family, default: []].append((font, isHere))
    }
    for font in here
    where value(font, kCTFontURLAttribute).flatMap({ ($0 as? URL)?.path.hasPrefix(folder.path) }) != true
      && (value(font, kCTFontLanguagesAttribute) as? [String])?.contains("zh-Hans") == true
    {
      add(font, isHere: true)
    }
    for font in offered
    where (value(font, "NSCTFontDesignLanguagesAttribute" as CFString) as? [String])?.contains("zh-Hans") == true
    {
      add(font, isHere: value(font, kCTFontDownloadedAttribute) as? Bool == true)
    }
    return groups.compactMap { family, fonts -> Family? in
      guard let best = fonts.min(by: { rank($0.font) < rank($1.font) }),
        let face = value(best.font, kCTFontNameAttribute) as? String
      else { return nil }
      return Family(
        id: family, name: name(best.font), face: face,
        bytes: value(best.font, "_DownloadSize" as CFString) as? Int ?? 0,
        isHere: fonts.contains { $0.isHere && value($0.font, kCTFontNameAttribute) as? String == face })
    }.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
  }
  // The family's Chinese name, whatever language the iPhone is set to.
  nonisolated private static func name(_ font: CTFontDescriptor) -> String {
    let names = CTFontDescriptorCopyAttribute(
      font, "NSCTFontLocalizedNamesForNonNormalizedAttribute" as CFString) as? [String: [String: String]]
    return names?["NSFontFamilyAttribute"]?["zh-Hans"]
      ?? CTFontDescriptorCopyLocalizedAttribute(font, kCTFontFamilyNameAttribute, nil) as? String
      ?? CTFontDescriptorCopyAttribute(font, kCTFontFamilyNameAttribute) as? String ?? "未命名字体"
  }
  // The plain cut of a family comes first, and simplified Chinese before traditional.
  nonisolated private static func rank(_ font: CTFontDescriptor) -> Int {
    let styles = ["Regular", "W3", "W5", "Medium", "Light"]
    let style = CTFontDescriptorCopyAttribute(font, kCTFontStyleNameAttribute) as? String ?? ""
    let family = CTFontDescriptorCopyAttribute(font, kCTFontFamilyNameAttribute) as? String ?? ""
    let isTraditional = [" TC", " HK", " MO"].contains { family.hasSuffix($0) }
    return (styles.firstIndex(of: style) ?? styles.count) + (isTraditional ? 10 : 0)
  }
  nonisolated private static func register(_ file: URL) -> Family? {
    CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil)
    guard
      let font = (CTFontManagerCreateFontDescriptorsFromURL(file as CFURL) as? [CTFontDescriptor])?
        .min(by: { rank($0) < rank($1) }),
      let face = CTFontDescriptorCopyAttribute(font, kCTFontNameAttribute) as? String, isUsable(face)
    else { return nil }
    return Family(id: "file:" + file.lastPathComponent, name: name(font), face: face, isHere: true, file: file)
  }
  func add(_ picked: Result<URL, Error>) {
    problem = nil
    guard case .success(let url) = picked else { return }
    let isOpen = url.startAccessingSecurityScopedResource()
    defer { if isOpen { url.stopAccessingSecurityScopedResource() } }
    let file = Self.folder.appending(path: url.lastPathComponent)
    guard !imported.contains(where: { $0.file?.lastPathComponent == file.lastPathComponent }) else {
      problem = "“\(url.lastPathComponent)”已经导入过了。"
      return
    }
    do {
      try FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
      try FileManager.default.copyItem(at: url, to: file)
    } catch {
      problem = "没有导入成功。" + error.localizedDescription
      return
    }
    guard let family = Self.register(file), Self.hasChinese(family.face) else {
      CTFontManagerUnregisterFontsForURL(file as CFURL, .process, nil)
      try? FileManager.default.removeItem(at: file)
      problem = "“\(url.lastPathComponent)”里没有可用的中文字。"
      return
    }
    imported.append(family)
    choose(family)
  }
  nonisolated private static func hasChinese(_ face: String) -> Bool {
    var text = Array("的一是了".utf16)
    var glyphs = [CGGlyph](repeating: 0, count: text.count)
    return CTFontGetGlyphsForCharacters(
      CTFontCreateWithName(face as CFString, 17, nil), &text, &glyphs, text.count)
  }
  func remove(_ family: Family) {
    guard let file = family.file else { return }
    if active == family.face || wanted == family.face { choose(nil) }
    CTFontManagerUnregisterFontsForURL(file as CFURL, .process, nil)
    try? FileManager.default.removeItem(at: file)
    imported.removeAll { $0.id == family.id }
  }
}

private struct TypefacePanel: View {
  @ObservedObject private var fonts = Typefaces.shared
  @Environment(\.dismiss) private var dismiss
  @State private var importing = false
  private func row(_ family: Typefaces.Family?) -> some View {
    let isChosen = fonts.active == (family?.face ?? "")
    let progress = family.flatMap { fonts.progress[$0.id] }
    return Button {
      if let family, progress != nil { fonts.stop(family) } else { fonts.choose(family) }
    } label: {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 3) {
          let sample = family.flatMap { $0.isHere ? UIFont(name: $0.face, size: 19) : nil }
          Text(family?.name ?? "系统默认").font(sample.map { Font($0) } ?? .system(size: 19))
          if let family, !family.isHere {
            Text(
              progress.map { "正在下载 \(Int($0 * 100))%，点一下取消" }
                ?? (family.bytes > 0
                  ? "点一下下载，" + Int64(family.bytes).formatted(.byteCount(style: .file)) : "点一下下载")
            ).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
          }
        }
        Spacer(minLength: 0)
        if isChosen {
          Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.teal)
        } else if progress != nil {
          ProgressView()
        } else if family?.isHere == false {
          Image(systemName: "icloud.and.arrow.down").foregroundStyle(.secondary)
        }
      }.contentShape(Rectangle())
    }.buttonStyle(.plain).accessibilityAddTraits(isChosen ? .isSelected : [])
  }
  var body: some View {
    NavigationStack {
      List {
        if let problem = fonts.problem { Text(problem).font(.footnote).foregroundStyle(.red) }
        Section("这台 iPhone 上的字体") {
          row(nil)
          ForEach(fonts.families.filter(\.isHere)) { row($0) }
          ForEach(fonts.imported) { family in
            row(family).swipeActions { Button("删除") { fonts.remove(family) }.tint(.red) }
          }
          Button("导入字体文件", systemImage: "plus") { importing = true }
        }
        Section {
          ForEach(fonts.families.filter { font in !font.isHere && !fonts.imported.contains { $0.face == font.face } }) { row($0) }
        } header: {
          Text("iOS 提供的更多中文字体")
        } footer: {
          Text("这些字体由 iOS 从苹果下载，每种只需下载一次。")
        }
      }
      .navigationTitle("字体").navigationBarTitleDisplayMode(.inline)
      .toolbar { Button("完成") { dismiss() } }
      .task { await fonts.load() }
      .fileImporter(isPresented: $importing, allowedContentTypes: [.font]) { fonts.add($0) }
    }
  }
}

struct ReadingPreferences: View {
  @AppStorage(PageMotion.setting) private var motion = PageMotion.curl
  @AppStorage(PageMotion.timeSetting) private var motionTime = PageMotion.usualTime
  @AppStorage(PageMotion.angleSetting) private var motionAngle = PageMotion.usualAngle
  @AppStorage("reader.font") private var font = 19
  @AppStorage("reader.portraitFont") private var portraitFont = 0
  private var portraitSize: Int { portraitFont == 0 ? max(font, 24) : portraitFont }
  @AppStorage("reader.mode") private var mode = "auto"
  @AppStorage("reader.dark") private var dark =
    (UITraitCollection.current.userInterfaceStyle == .dark)
  @AppStorage(PageTone.setting) private var light = PageTone.cream
  @ObservedObject private var typefaces = Typefaces.shared
  @State private var choosing = false
  @Environment(\.dismiss) private var dismiss
  // Slow on the left, fast on the right.
  private var speed: Binding<Double> {
    let ends = PageMotion.times.lowerBound + PageMotion.times.upperBound
    return Binding(get: { ends - motionTime }, set: { motionTime = ends - $0 })
  }
  var body: some View {
    ScrollView {
    VStack(spacing: 16) {
      HStack {
        Text("阅读设置").font(.headline)
        Spacer()
        Button("完成") { dismiss() }
      }
      HStack(spacing: 14) {
        Text("背景")
        Spacer(minLength: 0)
        ForEach(PageTone.allCases, id: \.self) { tone in
          let isChosen = tone == (dark ? .night : light)
          Button {
            dark = tone == .night
            if tone != .night { light = tone }
          } label: {
            Text("文").font(.system(size: 15, weight: .medium)).foregroundStyle(Color(uiColor: tone.ink))
              .frame(width: 34, height: 34).background(tone.paper, in: Circle())
              .overlay(Circle().strokeBorder(.secondary.opacity(0.35), lineWidth: 1))
              .padding(3)
              .overlay(Circle().strokeBorder(.teal, lineWidth: isChosen ? 2 : 0))
              .contentShape(Circle())
          }.buttonStyle(.plain).accessibilityLabel(tone.name)
            .accessibilityAddTraits(isChosen ? .isSelected : [])
        }
      }
      Button {
        choosing = true
      } label: {
        HStack {
          Text("字体")
          Spacer()
          Text(typefaces.activeName).foregroundStyle(.secondary).lineLimit(1)
          Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }.frame(minHeight: 32).contentShape(Rectangle())
      }.buttonStyle(.plain)
      Stepper("常规字号  \(font)", value: $font, in: 15...28)
      Stepper(
        "展开竖屏字号  \(portraitSize)",
        value: Binding(get: { portraitSize }, set: { portraitFont = $0 }), in: 15...32)
      Picker("布局", selection: $mode) {
        Text("自动").tag("auto")
        Text("单页").tag("single")
        Text("双页").tag("double")
      }.pickerStyle(.segmented)
      HStack {
        Text("翻页动画")
        Spacer(minLength: 20)
        Picker("翻页动画", selection: $motion) {
          ForEach(PageMotion.allCases, id: \.self) { Text($0.name).tag($0) }
        }.pickerStyle(.segmented).frame(maxWidth: 250)
      }
      VStack(spacing: 4) {
        HStack {
          Text("翻页速度")
          Spacer()
          Text("\(motionTime, specifier: "%.1f") 秒").monospacedDigit().foregroundStyle(.secondary)
        }
        Slider(value: speed, in: PageMotion.times, step: 0.1) {
          Text("翻页速度")
        } minimumValueLabel: {
          Text("慢").font(.footnote)
        } maximumValueLabel: {
          Text("快").font(.footnote)
        }.accessibilityValue("\(motionTime, specifier: "%.1f") 秒")
      }.disabled(motion == .none).opacity(motion == .none ? 0.4 : 1)
      VStack(spacing: 4) {
        HStack {
          Text("最大翻页角度")
          Spacer()
          Text("\(Int(motionAngle))°").monospacedDigit().foregroundStyle(.secondary)
        }
        Slider(value: $motionAngle, in: PageMotion.angles, step: 5) {
          Text("最大翻页角度")
        } minimumValueLabel: {
          Text("小").font(.footnote)
        } maximumValueLabel: {
          Text("大").font(.footnote)
        }.accessibilityValue("\(Int(motionAngle)) 度")
      }.disabled(motion != .curl).opacity(motion != .curl ? 0.4 : 1)
      Text("外屏保持单页。展开竖屏可独立调整字号。").font(.footnote).foregroundStyle(.secondary)
    }.padding(24)
    }.scrollBounceBehavior(.basedOnSize).tint(.teal).presentationDetents([.height(540), .large])
      .preferredColorScheme(dark ? .dark : .light)
      .sheet(isPresented: $choosing) {
        TypefacePanel().tint(.teal).preferredColorScheme(dark ? .dark : .light)
      }
  }
}

private struct Layout: Equatable {
  let size: CGSize
  let font: Int
  // The name of the chosen font, empty for the system's own.
  let face: String
  let mode: String
  let tone: PageTone
  var dark: Bool { tone == .night }
  var ink: UIColor { tone.ink }
  var count: Int { mode != "single" && size.width >= 560 && size.height >= 390 ? 2 : 1 }
  var margin: CGFloat {
    count == 2 ? (size.width < 740 ? 20 : 28) : min(28, max(16, size.width * 0.047))
  }
  var gap: CGFloat { count == 2 ? (size.width < 740 ? 32 : 44) : 0 }
  var width: CGFloat { floor((size.width - 2 * margin - gap) / CGFloat(count)) }
}

@MainActor
private final class Pagination: ObservableObject {
  @Published var index = 0
  @Published var frames: [CTFrame] = []
  var anchor: Int?
  var lines: [String] = []
  private(set) var layout: Layout?
  // Tells drawn pages apart after the chapter is laid out again.
  private(set) var version = 0
  var count: Int { layout?.count ?? 1 }
  var total: Int { max(1, (frames.count + count - 1) / count) }
  func turn(_ delta: Int, chapter: Chapter) {
    let newIndex = min(total - 1, max(0, index + delta))
    guard newIndex != index, frames.indices.contains(newIndex * count) else { return }
    index = newIndex
    let location = CTFrameGetVisibleStringRange(frames[index * count]).location
    anchor = location
    UserDefaults.standard.set(location, forKey: chapter.progressKey)
  }
  nonisolated static func layOut(_ text: String, _ spec: Layout) -> [CTFrame] {
    guard spec.width > 60, spec.size.height > 70 else { return [] }
    let content = styled(text, spec)
    let setter = CTFramesetterCreateWithAttributedString(content)
    let path = CGPath(
      rect: CGRect(x: 0, y: 0, width: spec.width, height: floor(spec.size.height) - 4),
      transform: nil)
    var start = 0
    var pages: [CTFrame] = []
    while start < content.length {
      let frame = CTFramesetterCreateFrame(setter, CFRange(location: start, length: 0), path, nil)
      let range = CTFrameGetVisibleStringRange(frame)
      guard range.length > 0 else { return [] }
      pages.append(frame)
      start += range.length
    }
    return pages
  }
  private nonisolated static func styled(_ text: String, _ spec: Layout) -> NSAttributedString {
    let style = NSMutableParagraphStyle()
    style.firstLineHeadIndent = CGFloat(spec.font * 2)
    style.lineSpacing = CGFloat(spec.font) * 0.54
    style.paragraphSpacing = CGFloat(spec.font) * 0.66
    style.alignment = .justified
    style.lineBreakMode = .byWordWrapping
    let usual = UIFont.systemFont(ofSize: CGFloat(spec.font))
    let chosen = spec.face.isEmpty ? nil : UIFont(name: spec.face, size: CGFloat(spec.font))
    if chosen != nil {
      // Fonts differ in height. Keep the lines as far apart as in the system's font.
      style.minimumLineHeight = usual.lineHeight
      style.maximumLineHeight = usual.lineHeight
    }
    return NSAttributedString(
      string: text,
      attributes: [
        .font: chosen ?? usual,
        .foregroundColor: spec.ink,
        .paragraphStyle: style,
      ])
  }
  func paginate(_ chapter: Chapter, _ spec: Layout) {
    let pages = Self.layOut(chapter.text, spec)
    guard !pages.isEmpty else { return }
    let fullText = chapter.text as NSString
    let labels = pages.map {
      let range = CTFrameGetVisibleStringRange($0)
      return fullText.substring(with: NSRange(location: range.location, length: range.length))
    }
    let saved = UserDefaults.standard.object(forKey: chapter.progressKey) as? Int
    let position = min(
      fullText.length - 1,
      max(0, anchor ?? saved ?? Int(Double(fullText.length - 1) * chapter.fraction)))
    anchor = position
    let page = pages.lastIndex { CTFrameGetVisibleStringRange($0).location <= position } ?? 0
    layout = spec
    version += 1
    lines = labels
    frames = pages
    index = page / spec.count
  }
}

// One screen of text on its own paper, so that it can move over the next one.
private struct PageSheet: View, Equatable {
  let version, start: Int
  let layout: Layout
  let paper: Color
  let frames: [CTFrame]
  // Dragging moves pages many times a second. Only draw again when the content changes.
  nonisolated static func == (a: PageSheet, b: PageSheet) -> Bool {
    a.version == b.version && a.start == b.start && a.layout == b.layout && a.paper == b.paper
  }
  var body: some View {
    Canvas { context, size in
      if layout.count == 2 {
        context.fill(
          Path(CGRect(x: size.width / 2, y: 0, width: 0.6, height: size.height)),
          with: .color(.secondary.opacity(0.3)))
      }
      context.withCGContext { cg in
        cg.textMatrix = .identity
        cg.translateBy(x: layout.margin, y: floor(layout.size.height) - 2)
        cg.scaleBy(x: 1, y: -1)
        for frame in frames.dropFirst(start).prefix(layout.count) {
          CTFrameDraw(frame, cg)
          cg.translateBy(x: layout.width + layout.gap, y: 0)
        }
      }
    }
    .background(paper.padding(.vertical, -PageWindow.margin))
  }
}

// Pages may move sideways within the text area and the space right above and below it.
private struct PageWindow: Shape {
  static let margin: CGFloat = 12
  func path(in rect: CGRect) -> Path { Path(rect.insetBy(dx: 0, dy: -Self.margin)) }
}

private struct PagePlace: ViewModifier, Animatable {
  var x: CGFloat
  let width: CGFloat
  let shadow: Double
  var animatableData: CGFloat {
    get { x }
    set { x = newValue }
  }
  func body(content: Content) -> some View {
    content
      .overlay(alignment: .trailing) {
        LinearGradient(colors: [.black.opacity(shadow), .clear], startPoint: .leading, endPoint: .trailing)
          .frame(width: 16).padding(.vertical, -PageWindow.margin).offset(x: 16)
          // Nothing shows at the edge while the page rests out of sight.
          .opacity(min(1, max(0, (width + x) / 40)))
      }
      .offset(x: x)
  }
}

// The pages beside a chapter: the end of the one before or the start of the one after.
private struct CurlEdge {
  let id = UUID()
  var title = ""
  var frames: [CTFrame] = []
  var count = 1
  var total: Int { (frames.count + count - 1) / count }
}

// Turns pages like paper. The corner that lifts stays under the finger, and with two columns the
// sheet turns around the middle, as in a book. The system's own page curl limits how far the paper
// may lean and has no setting for it, so the sheet is drawn here.
private struct CurlBook: UIViewRepresentable {
  struct Look: Equatable {
    let version, count, total: Int
    let layout: Layout
    let paper: Color
    // Where the text sits on the sheet.
    let text: CGRect
    // Shown at the top of each sheet when there is no bar above it.
    let heading: String?
  }
  let look: Look
  let frames: [CTFrame]
  // Missing where there is no other chapter.
  let before, after: CurlEdge?
  let index: Int
  let size: CGSize
  let time: Double
  // How far the paper may lean, in degrees.
  let angle: Double
  let turn: (Int) -> Void

  func makeUIView(context: Context) -> CurlView {
    CurlView(self, scale: max(1, context.environment.displayScale))
  }
  func updateUIView(_ view: CurlView, context: Context) { view.update(self) }
}

private final class CurlView: UIView, UIGestureRecognizerDelegate {
  private struct Turn {
    enum Phase {
      case finger(since: CFTimeInterval)
      case moving(from: CGPoint, to: CGPoint, since: CFTimeInterval, time: Double, rise: CGFloat, isEven: Bool)
    }
    let from, to: Int
    // The point on the free edge of the sheet that is held, measured from the spine.
    let grab: CGPoint
    // Going back in a book turns the left sheet: the same movement, mirrored.
    let mirror: CGFloat
    let begin, end: CGPoint
    let front, under: MTLTexture
    let back, other: MTLTexture?
    var point: CGPoint
    var phase: Phase
    var isKept = true
  }
  private var parent: CurlBook
  private let scale: CGFloat
  // Whole pixels, so that text looks the same moving and still.
  private let spine: CGFloat
  private let width: CGFloat
  private let pixels: (width: Int, height: Int)
  private var papers: [CurlPaper] = []
  private let sheet = CAMetalLayer()
  private var shown: Int
  private var turning: Turn?
  private var link: CADisplayLink?
  private var finger = CGPoint.zero
  private var dragStart: CGFloat = 0
  private var cache: [Int: MTLTexture] = [:]
  private let drawing = DispatchQueue(label: "reader.pages", qos: .userInitiated)
  // Past the end of the chapter: the sheet stays turned until the other chapter opens.
  private var isLeaving = false
  private var wanted: Int?
  private var isDouble: Bool { parent.look.count == 2 }
  private func isPage(_ index: Int) -> Bool { (0..<parent.look.total).contains(index) }
  private func canShow(_ index: Int) -> Bool {
    isPage(index) || index == -1 && parent.before != nil || index == parent.look.total && parent.after != nil
  }
  private var height: CGFloat { parent.size.height }

  init(_ parent: CurlBook, scale: CGFloat) {
    self.parent = parent
    self.scale = scale
    shown = parent.index
    let size = parent.size
    spine = parent.look.count == 2 ? (size.width / 2 * scale).rounded() / scale : 0
    pixels = (Int(ceil((size.width - spine) * scale - 0.01)), Int(ceil(size.height * scale - 0.01)))
    width = CGFloat(pixels.width) / scale
    super.init(frame: CGRect(origin: .zero, size: size))
    clipsToBounds = true
    backgroundColor = UIColor(parent.look.paper)
    rest()
    sheet.pixelFormat = .bgra8Unorm
    sheet.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
    sheet.isOpaque = true
    sheet.isHidden = true
    sheet.contentsScale = scale
    sheet.contentsGravity = .topLeft
    sheet.frame = CGRect(
      x: 0, y: 0, width: ceil(size.width * scale) / scale, height: CGFloat(pixels.height) / scale)
    sheet.drawableSize = CGSize(width: ceil(size.width * scale), height: CGFloat(pixels.height))
    layer.addSublayer(sheet)
    addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
    let pan = UIPanGestureRecognizer(target: self, action: #selector(drag))
    pan.maximumNumberOfTouches = 1
    pan.delegate = self
    addGestureRecognizer(pan)
    NotificationCenter.default.addObserver(
      self, selector: #selector(pause), name: UIApplication.willResignActiveNotification, object: nil)
    prepare()
  }
  required init?(coder: NSCoder) { nil }
  override func willMove(toWindow window: UIWindow?) {
    super.willMove(toWindow: window)
    if window == nil { pause() }
  }

  func update(_ new: CurlBook) {
    if isLeaving { return }
    let isNew = new.look != parent.look
    let isBeside = new.before?.id != parent.before?.id || new.after?.id != parent.after?.id
    parent = new
    if isBeside, !isNew {
      cache = cache.filter { isPage($0.key / parent.look.count) && $0.key >= 0 }
      if turning == nil { prepare() }
    }
    if isNew {
      cache = [:]
      turning = nil
      settle(at: new.index)
    } else if let turning {
      // Another tap: finish this turn at once, then go on from there.
      if new.index != (turning.isKept ? turning.to : turning.from), case .moving = turning.phase {
        move(to: turning.isKept ? turning.end : turning.begin, time: 0.14)
      }
    } else if new.index != shown {
      play(to: new.index, time: new.time)
    }
  }

  // MARK: Still pages

  private func rest() {
    let sides = isDouble ? [shown * 2, shown * 2 + 1] : [shown]
    papers.forEach { $0.removeFromSuperview() }
    papers = sides.enumerated().map { place, side in
      let paper = CurlPaper(side: side, book: parent)
      paper.frame = CGRect(
        x: place == 0 ? 0 : spine, y: 0, width: isDouble && place == 0 ? spine : bounds.width - spine,
        height: bounds.height)
      paper.contentScaleFactor = scale
      insertSubview(paper, at: 0)
      return paper
    }
  }
  private func settle(at index: Int) {
    link?.invalidate()
    link = nil
    turning = nil
    shown = index
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    rest()
    sheet.isHidden = true
    CATransaction.commit()
    prepare()
  }
  @objc private func pause() {
    wanted = nil
    if isLeaving {
      // The other chapter did not open.
      isLeaving = false
      settle(at: shown)
    }
    guard let turning else { return }
    settle(at: turning.isKept && isPage(turning.to) ? turning.to : turning.from)
    if parent.index != shown { settle(at: parent.index) }
  }

  // MARK: Pictures of the pages

  private func sides(_ index: Int) -> [Int] { isDouble ? [index * 2, index * 2 + 1] : [index] }
  // The neighbours are drawn ahead, so a turn starts at once.
  private func prepare() {
    let near = [shown, shown + 1, shown - 1].filter(canShow).flatMap(sides)
    cache = cache.filter { near.contains($0.key) }
    let book = parent
    for side in near where cache[side] == nil {
      drawing.async { [weak self] in
        guard let self, let texture = self.picture(side, book) else { return }
        DispatchQueue.main.async {
          guard self.parent.look == book.look, self.parent.before?.id == book.before?.id,
            self.parent.after?.id == book.after?.id, self.cache[side] == nil
          else { return }
          self.cache[side] = texture
        }
      }
    }
  }
  private func texture(_ side: Int) -> MTLTexture? {
    if let ready = cache[side] { return ready }
    cache[side] = picture(side, parent)
    return cache[side]
  }
  private nonisolated func picture(_ side: Int, _ book: CurlBook) -> MTLTexture? {
    guard let engine = CurlEngine.shared,
      let context = CGContext(
        data: nil, width: pixels.width, height: pixels.height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else { return nil }
    context.translateBy(x: 0, y: CGFloat(pixels.height))
    context.scaleBy(x: scale, y: -scale)
    // Left pages end at the spine.
    let isLeft = book.look.count == 2 && side % 2 == 0
    if isLeft { context.translateBy(x: width - spine, y: 0) }
    UIGraphicsPushContext(context)
    CurlPaper.draw(side, book, CGSize(width: isLeft ? spine : width, height: CGFloat(pixels.height) / scale), context)
    UIGraphicsPopContext()
    let kind = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: pixels.width, height: pixels.height, mipmapped: false)
    kind.usage = .shaderRead
    guard let data = context.data, let texture = engine.device.makeTexture(descriptor: kind) else { return nil }
    texture.replace(
      region: MTLRegionMake2D(0, 0, pixels.width, pixels.height), mipmapLevel: 0, withBytes: data,
      bytesPerRow: context.bytesPerRow)
    return texture
  }

  // MARK: Turning

  private let thickness: CGFloat = 24
  private func start(to target: Int, from place: CGFloat, phase: Turn.Phase) -> Bool {
    guard canShow(target), target != shown else { return false }
    let isForward = target > shown
    let mirror: CGFloat = isDouble && !isForward ? -1 : 1
    // Near a corner the corner itself lifts. In the middle, the edge beside the finger does.
    let grab = CGPoint(x: width, y: min(height, max(0, height / 2 + (place - height / 2) * 3)))
    let turned = CGPoint(x: isDouble ? -width : width - 2 * (width + 3 * thickness) + .pi * thickness, y: grab.y)
    let isPeeled = isForward || isDouble
    let front, under: MTLTexture?
    var back, other: MTLTexture?
    if !isDouble {
      front = texture(isForward ? shown : target)
      under = texture(isForward ? target : shown)
    } else if isForward {
      (front, back) = (texture(shown * 2 + 1), texture(target * 2))
      (under, other) = (texture(target * 2 + 1), texture(shown * 2))
    } else {
      (front, back) = (texture(shown * 2), texture(target * 2 + 1))
      (under, other) = (texture(target * 2), texture(shown * 2 + 1))
    }
    guard let front, let under, !isDouble || back != nil && other != nil else { return false }
    let begin = isPeeled ? grab : turned
    turning = Turn(
      from: shown, to: target, grab: grab, mirror: mirror, begin: begin, end: isPeeled ? turned : grab,
      front: front, under: under, back: back, other: other, point: begin, phase: phase)
    render(isFirst: true)
    let link = CADisplayLink(target: self, selector: #selector(tick))
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    link.add(to: .main, forMode: .common)
    self.link = link
    return true
  }
  private func play(to target: Int, time: Double) {
    // The corner rises a little on its way across.
    let rise = min(height * 0.4, width * tan(parent.angle * 0.4 * .pi / 180))
    let now = CACurrentMediaTime()
    guard start(to: target, from: height, phase: .finger(since: now)), let turn = turning else {
      if isPage(target) { settle(at: target) } else { parent.turn(target - shown) }
      return
    }
    turning?.phase = .moving(from: turn.begin, to: turn.end, since: now, time: time, rise: rise, isEven: true)
  }
  private func move(to end: CGPoint, time: Double) {
    guard let turn = turning else { return }
    turning?.phase = .moving(
      from: turn.point, to: end, since: CACurrentMediaTime(), time: time, rise: 0, isEven: false)
  }
  @objc private func tick(_ link: CADisplayLink) {
    guard let turn = turning else { return }
    let now = link.targetTimestamp
    switch turn.phase {
    case .finger(let since):
      // The corner comes to the finger first, then stays there.
      let near = 1 - pow(1 - min(1, max(0, (now - since) / 0.16)), 3)
      turning?.point = CGPoint(
        x: turn.begin.x + (finger.x - turn.begin.x) * near, y: turn.begin.y + (finger.y - turn.begin.y) * near)
    case .moving(let from, let to, let since, let time, let rise, let isEven):
      let part = min(1, max(0, (now - since) / time))
      let near = isEven ? part * part * (3 - 2 * part) : 1 - pow(1 - part, 2.2)
      turning?.point = CGPoint(
        x: from.x + (to.x - from.x) * near, y: from.y + (to.y - from.y) * near - rise * sin(.pi * near))
      if part >= 1 {
        if turn.isKept, !isPage(turn.to), parent.index == turn.from {
          link.invalidate()
          self.link = nil
          turning = nil
          isLeaving = true
          parent.turn(turn.to - turn.from)
          return
        }
        settle(at: turn.isKept && isPage(turn.to) ? turn.to : turn.from)
        if let target = wanted, parent.index == shown {
          wanted = nil
          play(to: target, time: min(parent.time, 0.45))
          return
        }
        if parent.index != shown { play(to: parent.index, time: min(parent.time, 0.45)) }
        return
      }
    }
    render(isFirst: false)
  }

  // MARK: Touches

  // A touch while a sheet turns into another chapter only makes it arrive sooner.
  private func hurry() -> Bool {
    guard let turning, turning.isKept, !isPage(turning.to), case .moving = turning.phase else { return false }
    move(to: turning.end, time: 0.14)
    return true
  }
  @objc private func tap(_ gesture: UITapGestureRecognizer) {
    let place = gesture.location(in: self)
    // Taps between the buttons below the text do nothing.
    guard parent.look.heading != nil || place.y < parent.look.text.maxY + PageWindow.margin else { return }
    let delta = place.x < parent.look.layout.size.width * 0.36 ? -1 : 1
    if hurry() { return }
    if isLeaving { pause() }
    let target = parent.index + delta
    if isPage(target) {
      wanted = nil
      parent.turn(delta)
    } else if canShow(target) {
      if let turning, case .moving = turning.phase {
        wanted = target
        move(to: turning.isKept ? turning.end : turning.begin, time: 0.14)
      } else if turning == nil {
        play(to: target, time: parent.time)
      }
    }
  }
  override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
    guard let pan = gesture as? UIPanGestureRecognizer else { return true }
    let speed = pan.velocity(in: self)
    return abs(speed.x) > abs(speed.y) * 0.5
  }
  @objc private func drag(_ pan: UIPanGestureRecognizer) {
    let place = pan.location(in: self)
    let moved = pan.translation(in: self)
    switch pan.state {
    case .began:
      if hurry() { return }
      pause()
      let isForward = moved.x == 0 ? pan.velocity(in: self).x < 0 : moved.x < 0
      dragStart = place.x - moved.x
      finger = sheetPoint(place, isForward: isForward)
      _ = start(
        to: shown + (isForward ? 1 : -1), from: place.y - moved.y, phase: .finger(since: CACurrentMediaTime()))
    case .changed:
      guard let turning, case .finger = turning.phase else { return }
      finger = sheetPoint(place, isForward: turning.to > turning.from)
    case .ended, .cancelled, .failed:
      guard let turn = turning, case .finger = turn.phase else { return }
      let whole = turn.end.x - turn.begin.x
      let done = (turn.point.x - turn.begin.x) / whole
      let speed = pan.velocity(in: self).x * turn.mirror * (whole < 0 ? -1 : 1)
      let isKept = pan.state == .ended && (speed > 120 || speed > -120 && done > 0.3)
      turning?.isKept = isKept
      move(to: isKept ? turn.end : turn.begin, time: max(0.18, parent.time * (isKept ? 1 - done : done)))
      if isKept, isPage(turn.to) { parent.turn(turn.to - turn.from) }
    default: break
    }
  }
  // Where the held point of the sheet belongs for a finger at this place.
  private func sheetPoint(_ place: CGPoint, isForward: Bool) -> CGPoint {
    guard !isDouble, !isForward else {
      return CGPoint(x: (place.x - spine) * (isDouble && !isForward ? -1 : 1), y: place.y)
    }
    // A single page comes back from beside the screen. Its roll is what the finger pushes, not the
    // far corner, which would cover half the page at the first touch. The roll starts out of
    // sight and catches up with the finger over a short way.
    let moved = max(0, place.x - dragStart)
    let way = max(40, min(110, (width - dragStart) * 0.6))
    let roll = dragStart + moved - (dragStart + 3 * thickness) * max(0, 1 - moved / way)
    return CGPoint(x: 2 * roll - width + .pi * thickness, y: place.y)
  }

  // MARK: Drawing the sheet

  // The paper leaves the page along a line, goes around a cylinder and lies over the page again.
  // Finds the line for which the held point of the sheet is under the finger. The sheet is bound:
  // where it cannot reach the finger, the held point stays at the nearest place it can reach.
  private func fold(_ turn: Turn) -> (normal: CGVector, lift: CGFloat, radius: CGFloat) {
    let across = max(0, turn.grab.x - turn.point.x)
    let up = turn.grab.y - turn.point.y
    // A single page has its spine beside the screen, so it has a little more room.
    let play = isDouble ? 0 : width * 0.3
    func reach(_ lean: CGFloat) -> CGFloat {
      // How far the line may be from the held point before it would cross the spine.
      let room = width * cos(lean) + min(turn.grab.y * sin(lean), (turn.grab.y - height) * sin(lean)) + play
      if room <= 0 { return 0 }
      if room < .pi * thickness { return room - thickness * sin(room / thickness) }
      let far = 2 * room - .pi * thickness
      if !isDouble || 2 * width - far * cos(lean) >= 4 * thickness { return far }
      // Close to lying flat on the other side the roll gets thinner.
      return max(0, (2 * room - .pi * width / 2) / (1 - .pi * cos(lean) / 4))
    }
    func distance(_ lean: CGFloat) -> CGFloat {
      min(max(0, across * cos(lean) + up * sin(lean)), reach(lean))
    }
    func miss(_ lean: CGFloat) -> CGFloat {
      let distance = distance(lean)
      return hypot(across - distance * cos(lean), up - distance * sin(lean))
    }
    let limit = parent.angle * .pi / 180 * (up < 0 ? -1 : 1)
    let steps = 32
    let best = (0...steps).min { miss(limit * CGFloat($0) / CGFloat(steps)) < miss(limit * CGFloat($1) / CGFloat(steps)) } ?? 0
    var (low, high) = (CGFloat(max(0, best - 1)) / CGFloat(steps), CGFloat(min(steps, best + 1)) / CGFloat(steps))
    for _ in 0..<24 {
      let (a, b) = (low + (high - low) / 3, high - (high - low) / 3)
      if miss(limit * a) <= miss(limit * b) { high = b } else { low = a }
    }
    let lean = limit * (low + high) / 2
    let far = distance(lean)
    let radius = isDouble ? min(thickness, max(0, 2 * width - far * cos(lean)) / 4) : thickness
    return (CGVector(dx: cos(lean), dy: sin(lean)), lift(far, radius), radius)
  }
  // How far the line is from the held point when that has moved this far.
  private func lift(_ distance: CGFloat, _ radius: CGFloat) -> CGFloat {
    if radius < 0.01 { return distance / 2 }
    if distance >= .pi * radius { return (distance + .pi * radius) / 2 }
    var (low, high) = (CGFloat(0), .pi * radius)
    for _ in 0..<24 {
      let middle = (low + high) / 2
      if middle - radius * sin(middle / radius) < distance { low = middle } else { high = middle }
    }
    return low
  }
  private func render(isFirst: Bool) {
    guard let turn = turning, let engine = CurlEngine.shared else { return }
    let (normal, lift, radius) = fold(turn)
    sheet.device = engine.device
    guard let drawable = sheet.nextDrawable(), let commands = engine.queue.makeCommandBuffer() else { return }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = drawable.texture
    pass.colorAttachments[0].loadAction = .dontCare
    pass.colorAttachments[0].storeAction = .store
    guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
    var (red, green, blue) = (CGFloat(0), CGFloat(0), CGFloat(0))
    UIColor(parent.look.paper).getRed(&red, green: &green, blue: &blue, alpha: nil)
    var shape = CurlShape(
      size: SIMD2(Float(width), Float(height)), grab: SIMD2(Float(turn.grab.x), Float(turn.grab.y)),
      normal: SIMD2(Float(normal.dx), Float(normal.dy)),
      pixels: SIMD2(Float(pixels.width), Float(pixels.height)),
      paper: SIMD4(Float(red), Float(green), Float(blue), 1), spine: Float(spine), scale: Float(scale),
      mirror: Float(turn.mirror), lift: Float(lift), radius: Float(max(radius, 0.01)),
      isDouble: isDouble ? 1 : 0, isDark: parent.look.layout.dark ? 1 : 0)
    encoder.setRenderPipelineState(engine.pipeline)
    encoder.setFragmentBytes(&shape, length: MemoryLayout<CurlShape>.stride, index: 0)
    for (place, texture) in [turn.front, turn.under, turn.back ?? turn.front, turn.other ?? turn.under].enumerated() {
      encoder.setFragmentTexture(texture, index: place)
    }
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    encoder.endEncoding()
    // The first picture must appear together with the layer, or the page would blink.
    sheet.presentsWithTransaction = isFirst
    if isFirst {
      commands.commit()
      commands.waitUntilScheduled()
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      drawable.present()
      sheet.isHidden = false
      CATransaction.commit()
    } else {
      commands.present(drawable)
      commands.commit()
    }
  }
}

// The same order and sizes as Shape in the shader below.
private struct CurlShape {
  var size, grab, normal, pixels: SIMD2<Float>
  var paper: SIMD4<Float>
  var spine, scale, mirror, lift, radius, isDouble, isDark: Float
}

private final class CurlEngine {
  static let shared = CurlEngine()
  let device: MTLDevice
  let queue: MTLCommandQueue
  let pipeline: MTLRenderPipelineState
  private init?() {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
      let library = try? device.makeLibrary(source: Self.shader, options: nil)
    else { return nil }
    let kind = MTLRenderPipelineDescriptor()
    kind.vertexFunction = library.makeFunction(name: "corner")
    kind.fragmentFunction = library.makeFunction(name: "curl")
    kind.colorAttachments[0].pixelFormat = .bgra8Unorm
    guard let pipeline = try? device.makeRenderPipelineState(descriptor: kind) else { return nil }
    (self.device, self.queue, self.pipeline) = (device, queue, pipeline)
  }
  private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Shape {
      float2 size, grab, normal, pixels;
      float4 paper;
      float spine, scale, mirror, lift, radius, isDouble, isDark;
    };
    struct Corner { float4 position [[position]]; };
    vertex Corner corner(uint id [[vertex_id]]) {
      float2 p = float2((id << 1) & 2, id & 2);
      return { float4(p * 2 - 1, 0, 1) };
    }
    constexpr sampler smooth_sampler(coord::pixel, address::clamp_to_edge, filter::linear);
    // A place is measured from the spine. Left pages end there, right pages begin there.
    static float3 page(texture2d<float> picture, float2 place, bool isRight, constant Shape &s) {
      float x = isRight ? place.x * s.scale : s.pixels.x - place.x * s.scale;
      return picture.sample(smooth_sampler, float2(x, place.y * s.scale)).rgb;
    }
    // How far outside the sheet a place is. Less than zero is inside.
    static float outside(float2 place, constant Shape &s) {
      float left = s.isDouble > 0 ? 0 : -4 * s.size.x;
      float2 low = float2(left, 0);
      float2 d = abs(place - (low + s.size) / 2) - (s.size - low) / 2;
      return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0);
    }
    fragment float4 curl(Corner in [[stage_in]], constant Shape &s [[buffer(0)]],
                         texture2d<float> front [[texture(0)]], texture2d<float> under [[texture(1)]],
                         texture2d<float> back [[texture(2)]], texture2d<float> other [[texture(3)]]) {
      float2 p = float2((in.position.x / s.scale - s.spine) * s.mirror, in.position.y / s.scale);
      bool isRight = s.mirror > 0;
      float r = s.radius;
      float2 n = s.normal;
      // Distance from the line where the paper leaves the page.
      float d = dot(p - s.grab, n) + s.lift;
      float strength = s.isDark > 0 ? 0.6 : 0.34;
      float3 color;
      if (p.x < 0) {
        color = page(other, float2(-p.x, p.y), !isRight, s);
      } else if (d <= 0) {
        color = page(front, p, isRight, s);
      } else {
        color = page(under, p, isRight, s);
        // The roll throws a shadow ahead of it, where there is a roll.
        float roll = outside(p + n * (r * M_PI_2_F - d), s);
        color *= 1 - strength * 1.15 * exp(-max(d - r * 0.8, 0.0) / (r * 1.1 + 1)) * smoothstep(r, -r, roll);
        if (d < r) {
          float2 low = p + n * (r * asin(d / r) - d);
          float cover = saturate(0.5 - outside(low, s) * s.scale);
          color = mix(color, page(front, low, isRight, s) * (1 - 0.3 * (d / r) * (d / r)), cover);
        }
      }
      if (d < r) {
        float2 high = d > 0 ? p + n * (r * (M_PI_F - asin(d / r)) - d) : p + n * (M_PI_F * r - 2 * d);
        float edge = outside(high, s);
        // Shadow of the part that lies over the page.
        color *= 1 - strength * exp(-max(edge, 0.0) / (r * 0.5 + 1)) * min(1.0, r / 12);
        float3 paper = s.isDouble > 0
          ? page(back, high, !isRight, s) : mix(s.paper.rgb, page(front, high, isRight, s), 0.13);
        float flat = d > 0 ? sqrt(max(0.0, 1 - (d / r) * (d / r))) : 1;
        float bend = exp(-max(-d, 0.0) / (r * 1.4)) * min(1.0, r / 8);
        if (s.isDark > 0) {
          paper += (0.05 * bend + 0.02 * min(1.0, r / 12)) * flat;
          paper *= mix(0.55, 1.0, flat);
        } else {
          paper *= mix(0.66, 1.0, flat) * (1 - 0.07 * bend);
        }
        color = mix(color, paper, saturate(0.5 - edge * s.scale));
      }
      return float4(color, 1);
    }
    """
}

private final class CurlPaper: UIView {
  private let side: Int
  private let book: CurlBook
  init(side: Int, book: CurlBook) {
    (self.side, self.book) = (side, book)
    super.init(frame: .zero)
    backgroundColor = UIColor(book.look.paper)
    isOpaque = true
    contentMode = .redraw
  }
  required init?(coder: NSCoder) { nil }
  override func draw(_ rect: CGRect) {
    guard let context = UIGraphicsGetCurrentContext() else { return }
    Self.draw(side, book, bounds.size, context)
  }
  // Also draws the pictures for the moving sheet, away from the main thread.
  nonisolated static func draw(_ side: Int, _ book: CurlBook, _ size: CGSize, _ cg: CGContext) {
    let look = book.look
    UIColor(look.paper).setFill()
    // A page can end within a pixel. Fill that one too, or it shows as a dark line.
    cg.fill(CGRect(origin: .zero, size: size).insetBy(dx: -2, dy: -2))
    let isLeft = side % 2 == 0
    if look.count == 2 {
      look.layout.ink.withAlphaComponent(0.2).setFill()
      cg.fill(
        CGRect(x: isLeft ? size.width - 0.3 : 0, y: look.text.minY, width: 0.3, height: look.text.height))
    }
    // Which chapter the side is in, and which column of it.
    let edge = side < 0 ? book.before : side >= look.total * look.count ? book.after : nil
    var frames = book.frames
    var column = side
    var (heading, total) = (look.heading, look.total)
    if let edge {
      frames = edge.frames
      column = side < 0 ? edge.total * look.count + side : side - look.total * look.count
      if heading != nil { heading = edge.title }
      total = edge.total
      if frames.isEmpty {
        // Seen first under the sheet that lifts.
        if look.count == 1 || isLeft == (side < 0) {
          let words = NSAttributedString(
            string: side < 0 ? "上一章" : "下一章",
            attributes: [
              .font: UIFont.systemFont(ofSize: 17, weight: .medium),
              .foregroundColor: look.layout.ink.withAlphaComponent(0.4),
            ])
          let space = words.size()
          words.draw(at: CGPoint(x: (size.width - space.width) / 2, y: (size.height - space.height) / 2))
        }
        return
      }
    }
    if look.count == 1, let heading {
      let style = NSMutableParagraphStyle()
      style.lineBreakMode = .byTruncatingTail
      let attributes: [NSAttributedString.Key: Any] = [
        .font: UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium),
        .foregroundColor: look.layout.ink.withAlphaComponent(0.5), .paragraphStyle: style,
      ]
      let number = NSAttributedString(string: "\(column + 1) / \(total)", attributes: attributes)
      let right = look.text.maxX - 18 - ceil(number.size().width)
      number.draw(at: CGPoint(x: right, y: 15))
      NSAttributedString(string: heading, attributes: attributes)
        .draw(in: CGRect(x: look.text.minX + 18, y: 15, width: right - look.text.minX - 26, height: 18))
    }
    guard frames.indices.contains(column) else { return }
    let x = look.count == 1 || isLeft ? look.text.minX + look.layout.margin : look.layout.gap / 2
    cg.saveGState()
    cg.textMatrix = .identity
    cg.translateBy(x: x, y: look.text.minY + floor(look.layout.size.height) - 2)
    cg.scaleBy(x: 1, y: -1)
    CTFrameDraw(frames[column], cg)
    cg.restoreGState()
  }
}

private struct Pages: View {
  private struct Source: Equatable {
    let url: URL
    let text: String
  }
  let chapter: Chapter
  let font: Int
  let face: String
  let mode: String
  let tone: PageTone
  private var dark: Bool { tone == .night }
  private var paper: Color { tone.paper }
  let side: EdgeInsets
  let rail: CGFloat
  // Space below the page that paper may cover.
  let bottom: CGFloat
  let actions: AnyView
  let go: (URL) -> Void
  @StateObject private var paging = Pagination()
  @AppStorage(PageMotion.setting) private var chosen = PageMotion.curl
  @AppStorage(PageMotion.timeSetting) private var time = PageMotion.usualTime
  @AppStorage(PageMotion.angleSetting) private var angle = PageMotion.usualAngle
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var drag: CGFloat = 0
  @GestureState private var touching = false
  @State private var text = CGRect.zero
  private var motion: PageMotion { reduceMotion ? .none : chosen }
  // The chapters before and after this one, for turning past its ends.
  @State private var before: CurlEdge?
  @State private var after: CurlEdge?
  private func edge(_ delta: Int) -> URL? {
    let index = paging.index + delta
    return index < 0 ? chapter.prev : index >= paging.total ? chapter.next : nil
  }
  private func canTurn(_ delta: Int) -> Bool {
    (0..<paging.total).contains(paging.index + delta) || edge(delta) != nil
  }
  private func turn(_ delta: Int) {
    if let url = edge(delta) {
      Chapter.setPlace(url, atEnd: delta < 0)
      go(url)
      return
    }
    guard motion == .cover || motion == .slide else {
      paging.turn(delta, chapter: chapter)
      return
    }
    withAnimation(.smooth(duration: time)) {
      paging.turn(delta, chapter: chapter)
      drag = 0
    }
  }
  // The neighbours are ready before a turn starts. More stay behind for quick taps, as they may
  // still be on their way out.
  private var nearby: [Int] {
    guard !paging.frames.isEmpty else { return [] }
    guard motion != .curl else { return [] }
    guard motion != .none else { return [paging.index] }
    return Array(max(0, paging.index - (time > 0.6 ? 4 : 2))...min(paging.total - 1, paging.index + 1))
  }
  private func place(_ page: Int, _ width: CGFloat) -> CGFloat {
    let index = paging.index
    let isEnd = drag < 0 ? index + 1 >= paging.total : index == 0
    let pulled = isEnd ? drag * 0.15 : drag
    if motion == .slide { return CGFloat(page - index) * width + pulled }
    // Covering: earlier pages lie on top and leave to the left.
    if page < index { return page == index - 1 && drag > 0 ? min(0, drag - width) : -width }
    return page == index && (drag < 0 || isEnd) ? pulled : 0
  }
  var body: some View {
    HStack(spacing: 0) {
      VStack(spacing: 0) {
        if rail > 0 {
          HStack {
            Text(chapter.heading).lineLimit(1)
            Spacer(minLength: 8)
            Text("\(paging.index+1) / \(paging.total)").monospacedDigit().animation(nil, value: paging.index)
          }.font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 18).padding(.top, 15).padding(.bottom, 3)
            .opacity(motion == .curl ? 0 : 1)
        }
        GeometryReader { geo in
          let spec = Layout(size: geo.size, font: font, face: face, mode: mode, tone: tone)
          let start = paging.index * paging.count
          let end = min(start + paging.count, paging.frames.count)
          ZStack {
            if let layout = paging.layout {
              ForEach(nearby, id: \.self) { page in
                PageSheet(
                  version: paging.version, start: page * paging.count, layout: layout, paper: paper,
                  frames: paging.frames
                )
                .equatable()
                .modifier(
                  PagePlace(
                    x: place(page, geo.size.width), width: geo.size.width,
                    shadow: motion == .cover ? (dark ? 0.5 : 0.18) : 0)
                )
                .zIndex(Double(-page)).transition(.identity)
              }
            }
          }
          .frame(width: geo.size.width, height: geo.size.height)
          .clipShape(PageWindow())
          .contentShape(Rectangle())
          .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("pages")) } action: { text = $0 }
          .allowsHitTesting(motion != .curl)
          .gesture(
            DragGesture(minimumDistance: 0)
              .updating($touching) { _, touching, _ in touching = true }
              .onChanged { value in
                let dx = value.translation.width
                guard motion == .cover || motion == .slide,
                  drag != 0 || abs(dx) > 8 && abs(dx) > abs(value.translation.height)
                else { return }
                drag = dx
              }
              .onEnded { value in
                let dx = value.translation.width
                let isFlungBack = value.velocity.width * dx < 0 && abs(value.velocity.width) > 150
                if abs(dx) > 32 && (drag != 0 || abs(dx) > abs(value.translation.height)) && !isFlungBack {
                  turn(dx < 0 ? 1 : -1)
                } else if abs(dx) < 8 && abs(value.translation.height) < 8 {
                  turn(value.location.x < geo.size.width * 0.36 ? -1 : 1)
                }
                if drag != 0 { withAnimation(.smooth(duration: time * 0.8)) { drag = 0 } }
              }
          )
          // The system can take a touch away without ending it.
          .onChange(of: touching) { _, touching in
            if !touching && drag != 0 { withAnimation(.smooth(duration: time * 0.8)) { drag = 0 } }
          }
          .accessibilityRepresentation {
            HStack {
              ForEach(start..<max(start, end), id: \.self) { page in
                VStack {
                  let chunks = paging.lines[page].accessibilityChunks
                  ForEach(chunks.indices, id: \.self) { part in
                    Text(chunks[part]).accessibilityIdentifier("reader-column-\(page)-\(part)")
                  }
                }
              }
            }
          }
          .onChange(of: spec, initial: true) { _, new in paging.paginate(chapter, new) }
          .onChange(of: Source(url: chapter.url, text: chapter.text)) { old, new in
            if old.url != new.url {
              paging.anchor = nil
              drag = 0
            }
            paging.paginate(chapter, spec)
          }
        }
        .padding(.leading, -side.leading)
        .padding(.trailing, -side.trailing)
        .padding(.vertical, 12)
        if rail == 0 {
          HStack(spacing: 0) {
            Button("上一章") { if let url = chapter.prev { go(url) } }.disabled(chapter.prev == nil)
            Spacer(minLength: 0)
            Button {
              turn(-1)
            } label: {
              Image(systemName: "chevron.left").frame(width: 44, height: 44)
            }
            .disabled(!canTurn(-1)).accessibilityLabel("上一页")
            Text("\(paging.index+1) / \(paging.total)").monospacedDigit().animation(nil, value: paging.index)
              .foregroundStyle(.secondary).frame(minWidth: 68)
            Button {
              turn(1)
            } label: {
              Image(systemName: "chevron.right").frame(width: 44, height: 44)
            }
            .disabled(!canTurn(1)).accessibilityLabel("下一页")
            Spacer(minLength: 0)
            Button("下一章") { if let url = chapter.next { go(url) } }.disabled(chapter.next == nil)
          }
          .lineLimit(1).minimumScaleFactor(0.75).font(.system(size: 14, weight: .medium))
          .buttonStyle(.borderless).padding(.horizontal, 22).frame(height: 44)
        }
      }
      if rail > 0 {
        VStack(spacing: 4) {
          actions
          Spacer(minLength: 6)
          Group {
            Button {
              if let url = chapter.prev { go(url) }
            } label: {
              Image(systemName: "backward.end").frame(width: 44, height: 44)
            }.disabled(chapter.prev == nil).accessibilityLabel("上一章")
            Button {
              turn(-1)
            } label: {
              Image(systemName: "chevron.up").frame(width: 44, height: 44)
            }
            .disabled(!canTurn(-1)).accessibilityLabel("上一页")
            Button {
              turn(1)
            } label: {
              Image(systemName: "chevron.down").frame(width: 44, height: 44)
            }
            .disabled(!canTurn(1)).accessibilityLabel("下一页")
            Button {
              if let url = chapter.next { go(url) }
            } label: {
              Image(systemName: "forward.end").frame(width: 44, height: 44)
            }.disabled(chapter.next == nil).accessibilityLabel("下一章")
          }.font(.system(size: 18, weight: .medium)).buttonStyle(.plain)
        }
        .padding(.vertical, 12)
        .frame(width: min(rail, 60))
        .background(.secondary.opacity(0.075), in: Capsule())
        .padding(.top, rail + 8).padding(.bottom, 12)
        .frame(width: rail)
      }
    }
    .background(alignment: .topLeading) { book }
    .task(id: motion == .curl ? paging.version : 0) {
      (before, after) = (nil, nil)
      guard motion == .curl, let layout = paging.layout else { return }
      let (prev, next) = (chapter.prev, chapter.next)
      @MainActor func neighbour(_ url: URL?) async -> CurlEdge? {
        guard let url else { return nil }
        // Pages show at once if the chapter is saved on this phone.
        guard let saved = ChapterCache.shared.chapter(url), saved.pictures.isEmpty else { return CurlEdge() }
        return await Task.detached {
          CurlEdge(title: saved.heading, frames: Pagination.layOut(saved.text, layout), count: layout.count)
        }.value
      }
      let (first, second) = (await neighbour(next), await neighbour(prev))
      if !Task.isCancelled { (after, before) = (first, second) }
    }
    .coordinateSpace(.named("pages"))
    .padding(.trailing, -rail)
  }
  // Beside the camera strip the whole screen is one sheet. Otherwise it begins below the bar.
  private var book: some View {
    GeometryReader { geo in
      if motion == .curl, let layout = paging.layout, !paging.frames.isEmpty, text.width > 0,
        layout.size == text.size
      {
        let area =
          rail > 0
          ? CGRect(x: 0, y: 0, width: geo.size.width, height: geo.size.height + bottom)
          : CGRect(
            x: text.minX, y: text.minY - PageWindow.margin, width: text.width,
            height: geo.size.height + bottom - text.minY + PageWindow.margin)
        CurlBook(
          look: CurlBook.Look(
            version: paging.version, count: paging.count, total: paging.total, layout: layout, paper: paper,
            text: text.offsetBy(dx: -area.minX, dy: -area.minY), heading: rail > 0 ? chapter.heading : nil),
          frames: paging.frames, before: before, after: after, index: paging.index, size: area.size,
          time: time, angle: angle, turn: turn
        )
        // Every layout gets a new book, so no page from the old one can stay on screen.
        .id(paging.version).transition(.identity)
        .frame(width: area.width, height: area.height).offset(x: area.minX, y: area.minY)
        // A new book appears in place. Otherwise it grows from the corner while the screen turns.
        .transaction { $0.animation = nil }
        .accessibilityHidden(true)
      }
    }
  }
}

// A chapter SF shows as pictures. Tapping moves by a screen, like turning a page.
private struct PicturePages: View {
  let chapter: Chapter
  let font: Int
  let dark: Bool
  let paper: Color
  let go: (URL) -> Void
  private struct Place: Equatable {
    var top, page, height: CGFloat
    var end: CGFloat { max(0, height - page) }
  }
  @State private var position = ScrollPosition()
  @State private var place = Place(top: 0, page: 0, height: 0)
  @State private var restored = false
  private func turn(_ delta: CGFloat) {
    if let url = delta < 0 ? chapter.prev : chapter.next, place.page > 0,
      delta < 0 ? place.top < 4 : place.top > place.end - 4
    {
      Chapter.setPlace(url, atEnd: delta < 0)
      go(url)
      return
    }
    withAnimation(.easeInOut(duration: 0.25)) {
      position.scrollTo(y: min(place.end, max(0, place.top + delta * place.page * 0.88)))
    }
  }
  var body: some View {
    GeometryReader { geo in
      let width = min(geo.size.width - 24, 480 * CGFloat(font) / 19)
      ScrollView {
        VStack(spacing: 0) {
          Text(chapter.title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            .padding(.vertical, 20)
          ForEach(chapter.pictures, id: \.file) { picture in
            PictureStrip(picture: picture, dark: dark, paper: paper)
              .frame(
                width: width,
                height: width * CGFloat(picture.height) / CGFloat(max(1, picture.width)))
          }
          HStack {
            Button("上一章") { if let url = chapter.prev { go(url) } }.disabled(chapter.prev == nil)
            Spacer()
            Button("下一章") { if let url = chapter.next { go(url) } }.disabled(chapter.next == nil)
          }.font(.system(size: 16, weight: .medium)).buttonStyle(.bordered)
            .padding(.vertical, 28)
        }
        .frame(width: width).frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture(coordinateSpace: .local) { point in
          turn(point.x < geo.size.width * 0.36 ? -1 : 1)
        }
      }
      .scrollPosition($position)
      .onScrollGeometryChange(for: Place.self) {
        Place(top: $0.contentOffset.y, page: $0.containerSize.height, height: $0.contentSize.height)
      } action: { old, new in
        place = new
        guard new.page > 0, new.end > 0 else { return }
        // Come back to the same place after reopening, folding or changing the size.
        if !restored || abs(new.height - old.height) > 1 || abs(new.page - old.page) > 1 {
          let saved = UserDefaults.standard.double(forKey: chapter.scrollKey)
          restored = true
          position.scrollTo(y: saved * new.end)
        } else {
          UserDefaults.standard.set(
            min(1, max(0, new.top / new.end)), forKey: chapter.scrollKey)
        }
      }
    }
  }
}

private struct PictureStrip: View {
  let picture: ChapterPicture
  let dark: Bool
  let paper: Color
  @State private var image: UIImage?
  var body: some View {
    ZStack {
      if let image {
        if picture.ink {
          paper
          let page = ZStack {
            Color.white
            Image(uiImage: image).resizable()
          }
          if dark {
            page.colorInvert().opacity(0.86).blendMode(.screen)
          } else {
            page.blendMode(.multiply)
          }
        } else {
          Image(uiImage: image).resizable()
        }
      }
    }
    .compositingGroup()
    .accessibilityElement().accessibilityLabel("章节图片")
    .task(id: picture.file) { image = UIImage(contentsOfFile: picture.url.path) }
  }
}

struct ReaderWebView: UIViewRepresentable {
  @ObservedObject var model: ReaderModel
  static let world = WKContentWorld.world(name: "SFDuoReader")
  // Open Tencent's desktop sign-in on its QR tab, unless the person starts typing.
  static let showCode = """
    (() => {
      if (location.protocol !== 'https:' || location.hostname !== 'xui.ptlogin2.qq.com') return;
      const shown = id => document.getElementById(id)?.getClientRects().length > 0;
      let tries = 0;
      const timer = setInterval(() => {
        const typing = document.activeElement?.tagName === 'INPUT' && document.activeElement.value;
        if (shown('qrlogin_img') || typing || ++tries > 20) return clearInterval(timer);
        if (shown('switcher_qlogin')) document.getElementById('switcher_qlogin').click();
      }, 250);
    })();
    """
  func makeCoordinator() -> Coordinator { Coordinator(model: model) }
  func makeUIView(context: Context) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .default()
    config.defaultWebpagePreferences.preferredContentMode = .mobile
    if let path = Bundle.main.url(forResource: "Reader", withExtension: "js"),
      let script = try? String(contentsOf: path, encoding: .utf8)
    {
      config.userContentController.add(
        context.coordinator, contentWorld: Self.world, name: "chapter")
      config.userContentController.addUserScript(
        WKUserScript(
          source: script, injectionTime: .atDocumentEnd,
          forMainFrameOnly: true, in: Self.world))
    }
    config.userContentController.addUserScript(
      WKUserScript(
        source: Self.showCode, injectionTime: .atDocumentEnd, forMainFrameOnly: false,
        in: Self.world))
    let web = WKWebView(frame: .zero, configuration: config)
    web.navigationDelegate = context.coordinator
    web.uiDelegate = context.coordinator
    web.allowsBackForwardNavigationGestures = true
    web.scrollView.contentInsetAdjustmentBehavior = .never
    web.scrollView.backgroundColor = .systemBackground
    model.web = web
    web.load(URLRequest(url: model.start))
    return web
  }
  func updateUIView(_ web: WKWebView, context: Context) {}
  static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
    web.configuration.userContentController.removeScriptMessageHandler(
      forName: "chapter", contentWorld: world)
  }
  @MainActor
  final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let model: ReaderModel
    init(model: ReaderModel) { self.model = model }
    func userContentController(
      _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
      guard message.frameInfo.isMainFrame, let url = message.webView?.url,
        ReaderModel.isChapter(url),
        message.frameInfo.securityOrigin.host == url.host,
        let body = message.body as? [String: Any], let path = body["path"] as? String,
        URL(string: path)?.path == url.path
      else { return }
      model.receive(
        body["data"] as? [String: Any], denied: body["denied"] as? Bool ?? false, url: url)
      if let about = body["about"] as? [String: Any] { model.receivePictures(about, url: url) }
    }
    func webView(
      _ web: WKWebView, decidePolicyFor action: WKNavigationAction,
      preferences: WKWebpagePreferences,
      decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
      let host = action.request.url?.host?.lowercased() ?? ""
      // Tencent offers QR sign-in on its desktop authorization page.
      if model.qqLogin && ReaderModel.tencentHosts.contains(host) {
        preferences.preferredContentMode = .desktop
      }
      decisionHandler(policy(web, action), preferences)
    }
    private func policy(_ web: WKWebView, _ action: WKNavigationAction) -> WKNavigationActionPolicy {
      guard let url = action.request.url else { return .cancel }
      // Keep SF's existing OAuth request and callback in its persistent WK session.
      let host = url.host?.lowercased() ?? ""
      let isQQ =
        url.scheme == "https" && ReaderModel.tencentHosts.contains(host) && url.user == nil
        && url.password == nil
      if action.targetFrame?.isMainFrame == false { return .allow }
      if isQQ && host == "graph.qq.com" && url.path == "/oauth2.0/authorize"
        && action.sourceFrame.securityOrigin.host.lowercased() == "m.sfacg.com"
        && action.navigationType == .linkActivated, let page = ReaderModel.qrAuthorization(url)
      {
        model.qqLogin = true
        model.awaitingLogin = true
        model.loginStatus = nil
        web.load(URLRequest(url: page))
        return .cancel
      }
      // A finished password reset leads to the desktop sign-in. Use the mobile one.
      if model.awaitingLogin && host == "passport.sfacg.com"
        && url.path.lowercased() == "/login.aspx"
      {
        web.load(URLRequest(url: ReaderModel.login))
        return .cancel
      }
      // SF still names HTTP return URLs. Never navigate over cleartext.
      if url.scheme == "http", action.request.httpMethod == "GET",
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
      {
        parts.scheme = "https"
        if let secure = parts.url, ReaderModel.supported(secure) {
          web.load(URLRequest(url: secure))
          return .cancel
        }
      }
      if ReaderModel.supported(url) || (model.qqLogin && isQQ) {
        if action.targetFrame != nil {
          model.navigating(to: url)
          return .allow
        }
        web.load(action.request)
        return .cancel
      }
      if action.navigationType == .linkActivated, url.scheme == "https" {
        UIApplication.shared.open(url)
      }
      return .cancel
    }
    func webView(_ web: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
      model.error = nil
      model.loading = true
    }
    func webView(_ web: WKWebView, didCommit navigation: WKNavigation!) {
      if let u = web.url, ReaderModel.supported(u) {
        model.qqLogin = false
        model.trackLogin(u)
      }
      model.current = web.url
      model.committed(web.url)
    }
    func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
      model.current = web.url
      model.loading = false
      if let url = web.url, ReaderModel.isChapter(url), model.chapter?.cached != false {
        web.evaluateJavaScript(
          "globalThis.recheckChapter?.()", in: nil, in: ReaderWebView.world, completionHandler: nil)
      }
    }
    func webView(_ web: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
      failed(error)
    }
    func webView(
      _ web: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
      withError error: Error
    ) { failed(error) }
    private func failed(_ error: Error) {
      guard (error as NSError).code != NSURLErrorCancelled else { return }
      model.failed(error.localizedDescription)
    }
    func webViewWebContentProcessDidTerminate(_ web: WKWebView) {
      model.loading = false
      model.error = "网页进程已停止，请重试。"
    }
  }
}

// Native navigation and metadata. Chapter content stays in ReaderModel only.
struct Book: Identifiable, Codable, Equatable {
  let title: String
  let url: URL
  var cover: URL?
  var detail: String = ""
  var chapter: URL?
  var id: String { (url.host ?? "") + url.path }
  var catalog: URL? {
    guard url.host == "m.sfacg.com", url.path.hasPrefix("/b/") else { return nil }
    return URL(string: "https://m.sfacg.com/i/\(url.lastPathComponent)/")
  }
  // SF names the same work /b/<n>, /i/<n> or /Novel/<n>/.
  static func number(_ url: URL) -> String? {
    let parts = url.pathComponents
    guard parts.count >= 3, ["b", "i", "novel"].contains(parts[1].lowercased()),
      !parts[2].isEmpty, parts[2].allSatisfy(\.isNumber)
    else { return nil }
    return parts[2]
  }
}

struct ShelfGroup: Codable, Equatable, Identifiable {
  let name: String
  let url: URL
  var id: String { url.absoluteString }
  static let all = ShelfGroup(
    name: "全部", url: URL(string: "https://m.sfacg.com/sheets/")!)
}

// A read-only copy of the signed-in shelf, kept so it also shows offline.
struct OfficialShelf: Codable {
  var groups = [ShelfGroup.all]
  var books: [String: [Book]] = [:]
  private static let key = "library.official"
  static var saved: OfficialShelf {
    UserDefaults.standard.data(forKey: key).flatMap {
      try? JSONDecoder().decode(OfficialShelf.self, from: $0)
    } ?? OfficialShelf()
  }
  func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key) }
}

enum ShelfState { case idle, loading, ready, guest, failed }

enum SectionTab: String, CaseIterable {
  case home = "首页"
  case shelf = "书架"
  case search = "搜索"
  case mine = "我的"
  var symbol: String {
    switch self {
    case .home: "house"
    case .shelf: "books.vertical"
    case .search: "magnifyingglass"
    case .mine: "person.crop.circle"
    }
  }
}

struct Visit: Identifiable {
  let id = UUID()
  let url: URL
}

@MainActor final class Library: ObservableObject {
  @Published var tab: SectionTab = .home
  @Published var visit: Visit?
  @Published var recent = Library.load("library.recent")
  @Published var favorites = Library.load("library.favorites")
  @Published var recommended: [Book] = []
  @Published var results: [Book] = []
  @Published var query = ""
  @Published var submitted = ""
  @Published var refresh = UUID()
  @Published var selectedBook: Book?
  @Published var preferences = false
  @Published var cachePanel = false

  @Published private(set) var shelf = OfficialShelf.saved
  @Published private(set) var shelfState = ShelfState.idle
  @Published var shelfGroup = ShelfGroup.all
  private var shelfLoader: ShelfLoader?
  private var shelfLoaded: [String: Date] = [:]
  func loadShelf(force: Bool = false) {
    let group = shelfGroup
    if !force, let last = shelfLoaded[group.id], last.timeIntervalSinceNow > -600 {
      shelfState = .ready
      return
    }
    shelfLoader?.cancel()
    shelfState = .loading
    let loader = ShelfLoader()
    shelfLoader = loader
    loader.start(group.url) { [weak self] result in
      guard let self else { return }
      self.shelfLoader = nil
      switch result {
      case .guest:
        self.forgetShelf()
        self.shelfState = .guest
      case .failed: self.shelfState = .failed
      case .page(let groups, let books):
        var known = [ShelfGroup.all]
        for item in groups + [group] where !known.contains(where: { $0.id == item.id || $0.name == item.name }) {
          known.append(item)
        }
        self.shelf.groups = known
        self.shelf.books[group.id] = books
        self.shelf.save()
        self.shelfLoaded[group.id] = Date()
        self.shelfState = .ready
        self.fillCovers(books)
      }
    }
  }
  private func forgetShelf() {
    shelfLoader?.cancel()
    shelfLoader = nil
    shelfLoaded = [:]
    shelfGroup = .all
    shelf = OfficialShelf()
    shelf.save()
  }
  private func fillCovers(_ books: [Book]) {
    func filled(_ list: [Book]) -> [Book] {
      list.map { item in
        guard item.cover == nil, let number = Book.number(item.url),
          let cover = books.first(where: { Book.number($0.url) == number })?.cover
        else { return item }
        var item = item
        item.cover = cover
        return item
      }
    }
    let newRecent = filled(recent)
    let newFavorites = filled(favorites)
    if newRecent != recent {
      recent = newRecent
      UserDefaults.standard.set(try? JSONEncoder().encode(recent), forKey: "library.recent")
    }
    if newFavorites != favorites {
      favorites = newFavorites
      UserDefaults.standard.set(try? JSONEncoder().encode(favorites), forKey: "library.favorites")
    }
  }
  private var known: [Book] {
    recent + favorites + shelf.books.values.flatMap { $0 } + recommended + results
  }
  func lastRead(_ number: String) -> Book? {
    recent.first { Book.number($0.url) == number && $0.chapter != nil }
  }
  func title(_ number: String) -> String {
    known.first { Book.number($0.url) == number }?.title ?? "这本书"
  }
  func target(_ number: String) -> DownloadTarget {
    let last = lastRead(number)
    return DownloadTarget(
      title: title(number), number: number, after: last?.chapter, afterTitle: last?.detail ?? "")
  }

  @Published private(set) var profile = Profile.saved
  @Published private(set) var avatar = Profile.savedAvatar
  private var profileLoader: ProfileLoader?
  private func updateProfile(force: Bool) {
    guard profileLoader == nil else { return }
    if !force, let profile, avatar != nil, profile.updated.timeIntervalSinceNow > -3600 { return }
    let loader = ProfileLoader()
    profileLoader = loader
    loader.start { [weak self] found in
      guard let self else { return }
      self.profileLoader = nil
      guard let found, self.session == .member else { return }
      let known = self.profile
      let profile = Profile(
        name: found.name.isEmpty ? (known?.name ?? "") : found.name,
        avatar: found.avatar ?? known?.avatar, updated: Date())
      self.profile = profile
      Profile.save(profile)
      guard let url = profile.avatar, url != known?.avatar || self.avatar == nil else { return }
      Task { [weak self] in
        guard let (data, _) = try? await URLSession.shared.data(from: url),
          let image = UIImage(data: data), let self, self.profile?.avatar == url
        else { return }
        self.avatar = image
        Profile.saveAvatar(data)
      }
    }
  }
  private func forgetProfile() {
    profileLoader?.cancel()
    profileLoader = nil
    profile = nil
    avatar = nil
    Profile.save(nil)
    Profile.saveAvatar(nil)
  }

  @Published var session: SessionState = .unknown
  @Published var signedInNotice = false
  private var check: SessionCheck?
  private var checkingTask: Task<Void, Never>?
  func refreshSession(
    afterLogin: Bool = false, reloadProfile: Bool = false,
    completion: ((SessionState) -> Void)? = nil
  ) {
    checkingTask?.cancel()
    check?.cancel()
    session = .checking
    checkingTask = Task { [weak self] in
      if afterLogin { try? await Task.sleep(for: .milliseconds(650)) }
      guard let self, !Task.isCancelled else { return }
      let check = SessionCheck()
      self.check = check
      check.start { [weak self] state in
        guard let self else { return }
        self.session = state
        self.check = nil
        if state == .member { self.updateProfile(force: afterLogin || reloadProfile) }
        if state == .guest {
          self.forgetProfile()
          self.forgetShelf()
        }
        if state == .member && self.shelfState == .guest { self.shelfState = .idle }
        completion?(state)
      }
    }
  }
  func accountConfirmed() {
    visit = nil
    tab = .mine
    signedInNotice = true
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(5))
      self?.signedInNotice = false
    }
  }

  var resume: URL {
    if let raw = UserDefaults.standard.string(forKey: "lastChapter"), let url = URL(string: raw),
      ReaderModel.isChapter(url), let clean = ReaderModel.clean(url)
    {
      return clean
    }
    return ReaderModel.initial
  }
  var searchURL: URL? {
    guard !submitted.isEmpty else { return nil }
    var parts = URLComponents(url: ReaderModel.search, resolvingAgainstBaseURL: false)
    parts?.queryItems = [URLQueryItem(name: "keyword", value: submitted)]
    return parts?.url
  }
  static func load(_ key: String) -> [Book] {
    guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
    return (try? JSONDecoder().decode([Book].self, from: data)) ?? []
  }
  func open(_ url: URL) {
    guard ReaderModel.supported(url) else { return }
    visit = Visit(url: url)
  }
  func show(_ destination: SectionTab) {
    tab = destination
    visit = nil
  }
  func submit(_ text: String) {
    query = text.trimmingCharacters(in: .whitespacesAndNewlines)
    submitted = query
    results = []
    refresh = UUID()
  }
  func pin(_ book: Book) {
    if let index = favorites.firstIndex(where: { $0.id == book.id }) {
      favorites.remove(at: index)
    } else {
      favorites.insert(book, at: 0)
    }
    UserDefaults.standard.set(try? JSONEncoder().encode(favorites), forKey: "library.favorites")
  }
  func remember(_ chapter: Chapter, title: String) {
    let url = chapter.book ?? chapter.catalog ?? chapter.url
    let number = Book.number(url)
    let known = known.first {
      $0.url.path == url.path || (number != nil && Book.number($0.url) == number && $0.cover != nil)
    }
    let book = Book(
      title: title.isEmpty ? (known?.title ?? chapter.title) : title, url: url,
      cover: known?.cover, detail: chapter.title, chapter: chapter.url)
    if recent.first == book { return }
    recent.removeAll { $0.url.path == url.path }
    recent.insert(book, at: 0)
    recent = Array(recent.prefix(40))
    UserDefaults.standard.set(try? JSONEncoder().encode(recent), forKey: "library.recent")
  }
}

// Pull only public book links and cover metadata from the rendered SF recommendation
// or search page. Keep verification and sign-in pages in the visible browser.
struct BookFeed: UIViewRepresentable {
  let url: URL
  let complete: ([Book], Bool) -> Void
  func makeCoordinator() -> FeedDelegate { FeedDelegate(self) }
  func makeUIView(context: Context) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .default()
    config.defaultWebpagePreferences.preferredContentMode = .mobile
    let web = WKWebView(frame: .zero, configuration: config)
    web.navigationDelegate = context.coordinator
    web.load(URLRequest(url: url))
    return web
  }
  func updateUIView(_ web: WKWebView, context: Context) {}
  static func dismantleUIView(_ web: WKWebView, coordinator: FeedDelegate) {
    coordinator.task?.cancel()
    web.navigationDelegate = nil
    web.stopLoading()
  }
  @MainActor final class FeedDelegate: NSObject, WKNavigationDelegate {
    let owner: BookFeed
    var task: Task<Void, Never>?
    init(_ owner: BookFeed) { self.owner = owner }
    func webView(
      _ web: WKWebView, decidePolicyFor action: WKNavigationAction,
      decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
      if action.targetFrame?.isMainFrame == false {
        decisionHandler(.allow)
        return
      }
      guard let u = action.request.url, u.scheme == "https", u.host == "m.sfacg.com",
        u.path == owner.url.path
      else {
        decisionHandler(.cancel)
        owner.complete([], true)
        return
      }
      decisionHandler(.allow)
    }
    func webView(
      _ web: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
      withError error: Error
    ) { owner.complete([], true) }
    func webView(_ web: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
      owner.complete([], true)
    }
    func webView(_ web: WKWebView, didCommit navigation: WKNavigation!) {
      task?.cancel()
      task = Task { [weak web] in
        let script = """
          (() => {
            const root = document.querySelector('#SearchMain') || document;
            const books = [];
            for (const a of root.querySelectorAll('a[href]')) {
              if (!/^\\/b\\/\\d+\\/?$/.test(a.pathname) || !a.getClientRects().length || a.hostname !== 'm.sfacg.com') continue;
              const title = (a.querySelector('p,span')?.innerText || a.innerText || '').trim().split('\\n')[0];
              if (!title) continue;
              const detail = a.innerText.trim().split('\\n').at(-1).trim();
              books.push({title, detail:detail===title?'':detail, url:a.origin+a.pathname, cover:a.querySelector('img')?.src || ''});
            }
            return {books, empty:!!root.innerText?.includes('没有找到')};
          })()
          """
        for _ in 0..<36 {
          try? await Task.sleep(for: .milliseconds(350))
          guard let web, !Task.isCancelled else { return }
          guard
            let response = try? await web.evaluateJavaScript(
              script, in: nil, contentWorld: .defaultClient)
              as? [String: Any],
            let items = response["books"] as? [[String: String]], !Task.isCancelled
          else { continue }
          var books: [Book] = []
          for row in items {
            guard let name = row["title"], let url = URL(string: row["url"] ?? ""),
              ReaderModel.supported(url),
              !books.contains(where: { $0.url.path == url.path })
            else { continue }
            let cover = URL(string: row["cover"] ?? "").flatMap {
              ReaderModel.supported($0) ? $0 : nil
            }
            books.append(Book(title: name, url: url, cover: cover, detail: row["detail"] ?? ""))
          }
          if !books.isEmpty || response["empty"] as? Bool == true {
            owner.complete(books, false)
            return
          }
        }
        if !Task.isCancelled { owner.complete([], true) }
      }
    }
  }
}

private struct Cover: View {
  let book: Book
  var body: some View {
    Color.teal.opacity(0.11).aspectRatio(0.72, contentMode: .fit)
      .overlay {
        AsyncImage(url: book.cover) { phase in
          if let image = phase.image {
            image.resizable().scaledToFill()
          } else {
            Image(systemName: "book.closed").font(.title).foregroundStyle(.teal)
          }
        }
      }.clipShape(RoundedRectangle(cornerRadius: 9)).accessibilityHidden(true)
  }
}

private struct BookGrid: View {
  @ObservedObject var library: Library
  let items: [Book]
  var body: some View {
    LazyVGrid(
      columns: [GridItem(.adaptive(minimum: 96, maximum: 155), spacing: 16, alignment: .top)],
      alignment: .leading, spacing: 22
    ) {
      ForEach(items) { book in
        Button {
          library.selectedBook = book
        } label: {
          VStack(alignment: .leading, spacing: 8) {
            Cover(book: book)
            Text(book.title).font(.subheadline.weight(.medium)).lineLimit(2)
              .multilineTextAlignment(.leading)
            if !book.detail.isEmpty {
              Text(book.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
        }.buttonStyle(.plain).contextMenu {
          Button("打开目录", systemImage: "list.bullet") { library.open(book.catalog ?? book.url) }
          Button(
            library.favorites.contains { $0.id == book.id } ? "移出本地书架" : "加入本地书架",
            systemImage: "bookmark"
          ) { library.pin(book) }
        }
      }
    }
  }
}

private struct OfficialShelfView: View {
  @ObservedObject var library: Library
  let tint: Color
  private var books: [Book]? { library.shelf.books[library.shelfGroup.id] }
  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      if library.shelf.groups.count > 1 {
        ScrollView(.horizontal) {
          HStack(spacing: 10) {
            ForEach(library.shelf.groups) { group in
              let selected = group.id == library.shelfGroup.id
              Button(group.name) { library.shelfGroup = group }
                .font(.subheadline.weight(.medium)).padding(.horizontal, 16).frame(minHeight: 44)
                .foregroundStyle(selected ? tint : Color.secondary)
                .overlay { Capsule().stroke(selected ? tint : Color.secondary.opacity(0.35)) }
                .contentShape(Capsule()).buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
          }.padding(1)
        }.scrollIndicators(.hidden)
      }
      if library.shelfState == .guest {
        Text("登录后可以查看官方书架").foregroundStyle(.secondary)
        Button("登录 SF 账号") { library.open(ReaderModel.account) }.buttonStyle(.borderedProminent)
      } else if let books, !books.isEmpty {
        if library.shelfState == .failed {
          Text("暂时无法更新，显示的是上次的书架").font(.footnote).foregroundStyle(.secondary)
        }
        BookGrid(library: library, items: books)
      } else if library.shelfState == .ready {
        Text("这个分类里没有读到书").foregroundStyle(.secondary)
      } else if library.shelfState == .failed {
        Text("暂时无法载入官方书架").foregroundStyle(.secondary)
        Button("重新载入") { library.loadShelf(force: true) }
      } else {
        ProgressView("正在载入官方书架").frame(maxWidth: .infinity, minHeight: 135)
      }
    }
    .task(id: library.shelfGroup.id) { library.loadShelf() }
  }
}

private struct FeedGrid: View {
  @ObservedObject var library: Library
  let url: URL
  let isSearch: Bool
  @State private var done = false
  @State private var failure = false
  var items: [Book] { isSearch ? library.results : library.recommended }
  var body: some View {
    VStack(spacing: 14) {
      if items.isEmpty {
        if !done {
          ProgressView("正在载入").frame(maxWidth: .infinity, minHeight: 135)
        } else {
          Text(failure ? "暂时无法加载书目" : "没有找到相关作品").foregroundStyle(.secondary)
          Button("在 SF 官网查看") { library.open(url) }
          Button("重新加载") { library.refresh = UUID() }
        }
      } else {
        BookGrid(library: library, items: items)
      }
    }.background {
      if !done && items.isEmpty {
        BookFeed(url: url) { books, failed in
          if isSearch { library.results = books } else { library.recommended = books }
          failure = failed
          done = true
        }.frame(height: 480).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
      }
    }
  }
}

struct LibraryScreen: View {
  @Environment(\.scenePhase) private var phase
  @StateObject private var library = Library()
  @FocusState private var searchActive: Bool
  @Environment(\.colorScheme) private var scheme
  @AppStorage("library.shelfMode") private var shelfMode = 0
  @ObservedObject private var downloads = Downloader.shared
  @State private var download: DownloadTarget?
  @ObservedObject private var cache = ChapterCache.shared
  @AppStorage(ChapterCache.setting) private var cacheOn = true
  var tint: Color { scheme == .dark ? Color.mint : Color(red: 0.08, green: 0.35, blue: 0.33) }
  var current: Book? { library.recent.first }
  var body: some View {
    TabView(selection: $library.tab) {
      Tab("首页", systemImage: "house", value: SectionTab.home) { page(.home) }
      Tab("书架", systemImage: "books.vertical", value: SectionTab.shelf) { page(.shelf) }
      Tab("搜索", systemImage: "magnifyingglass", value: SectionTab.search) { page(.search) }
      Tab("我的", systemImage: "person.crop.circle", value: SectionTab.mine) { page(.mine) }
    }
    .tint(tint)
    .onChange(of: library.tab) { _, tab in
      if tab != .search { searchActive = false }
      if tab == .mine && library.visit == nil && !library.signedInNotice {
        library.refreshSession()
      }
    }
    .onChange(of: phase) { _, p in
      if p == .active && library.tab == .mine && library.visit == nil { library.refreshSession() }
    }
    .onChange(of: library.visit?.id) { _, id in
      if id == nil && library.tab == .mine && !library.signedInNotice { library.refreshSession() }
      if id == nil && library.tab == .shelf && shelfMode == 2 && library.shelfState == .guest {
        library.loadShelf(force: true)
      }
    }
    .fullScreenCover(item: $library.visit) { visit in
      ReaderScreen(library: library, start: visit.url)
    }
    .sheet(item: $library.selectedBook) { book in
      let pinned = library.favorites.contains { $0.id == book.id }
      VStack(alignment: .leading, spacing: 18) {
        HStack(spacing: 16) {
          Cover(book: book).frame(width: 80)
          VStack(alignment: .leading, spacing: 6) {
            Text(book.title).font(.headline).lineLimit(3)
            if !book.detail.isEmpty {
              Text(book.detail).font(.footnote).foregroundStyle(.secondary)
            }
          }
        }
        let number = Book.number(book.url)
        let last = number.flatMap { library.lastRead($0) }
        if let last, let chapter = last.chapter {
          Button {
            library.selectedBook = nil
            library.open(chapter)
          } label: {
            Label("继续阅读  \(last.detail)", systemImage: "book").lineLimit(1)
              .frame(maxWidth: .infinity)
          }.buttonStyle(.borderedProminent).controlSize(.large)
        }
        HStack(spacing: 12) {
          Button {
            library.selectedBook = nil
            library.open(book.catalog ?? book.url)
          } label: {
            Label("选择章节", systemImage: "list.bullet").frame(maxWidth: .infinity)
          }
          if let number {
            Button {
              library.selectedBook = nil
              download = library.target(number)
            } label: {
              Label("下载章节", systemImage: "arrow.down.circle").frame(maxWidth: .infinity)
            }
          }
        }.buttonStyle(.bordered).controlSize(.large).lineLimit(1)
        HStack {
          Button("作品详情", systemImage: "book.closed") {
            library.selectedBook = nil
            library.open(book.url)
          }
          Spacer()
          Button(pinned ? "移出本地书架" : "加入本地书架", systemImage: pinned ? "bookmark.fill" : "bookmark") {
            library.pin(book)
            library.selectedBook = nil
          }
        }.font(.subheadline.weight(.medium)).frame(minHeight: 44)
      }.padding(24).tint(tint).presentationDetents([.height(380), .large])
        .presentationDragIndicator(.visible)
    }
    .sheet(item: $download) { target in
      DownloadPanel(target: target) { url in
        download = nil
        library.open(url)
      }.tint(tint)
    }
    .sheet(isPresented: $library.preferences) { ReadingPreferences() }
    .sheet(isPresented: $library.cachePanel) {
      CachePanel { url in
        library.cachePanel = false
        library.open(url)
      }.tint(tint)
    }
  }
  @ViewBuilder func page(_ tab: SectionTab) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 22) {
        HStack {
          Text(tab == .home ? "SF Duo" : tab.rawValue).font(.largeTitle.bold())
          Spacer()
          if tab == .home {
            Button {
              library.tab = .search
            } label: {
              Image(systemName: "magnifyingglass").frame(width: 44, height: 44)
            }
            .accessibilityLabel("搜索小说")
          }
        }
        switch tab {
        case .home:
          resumeCard
          Text("人气推荐").font(.title3.bold())
          FeedGrid(library: library, url: ReaderModel.home, isSearch: false).id(library.refresh)
        case .shelf:
          Picker("本机书架", selection: $shelfMode) {
            Text("最近阅读").tag(0)
            Text("本地收藏").tag(1)
            Text("官方书架").tag(2)
          }.pickerStyle(.segmented)
          if shelfMode == 2 {
            OfficialShelfView(library: library, tint: tint)
            row("在官网管理书架", "safari") { library.open(ReaderModel.shelf) }
          } else {
            shelfList
          }
          row(offlineTitle, "arrow.down.circle") { library.cachePanel = true }
        case .search:
          HStack {
            HStack {
              Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
              TextField("输入书名或作者", text: $library.query)
                .focused($searchActive).submitLabel(.search).onSubmit { search() }
              if !library.query.isEmpty {
                Button {
                  library.submit("")
                } label: {
                  Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.accessibilityLabel("清空")
              }
            }.padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
            Button("搜索") { search() }.disabled(
              library.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          }
          if let url = library.searchURL {
            Text("搜索结果").font(.title3.bold())
            FeedGrid(library: library, url: url, isSearch: true).id(library.refresh)
            Button("在官网查看全部结果") { library.open(url) }
          } else {
            Text("试试这些书").font(.title3.bold())
            ForEach(Array(library.recommended.prefix(5))) { book in
              row(book.title, "arrow.up.left") {
                library.query = book.title
                search()
              }
            }
            if library.recommended.isEmpty { Button("浏览人气推荐") { library.tab = .home } }
          }
        case .mine:
          HStack(spacing: 16) {
            Group {
              if let avatar = library.avatar {
                Image(uiImage: avatar).resizable().scaledToFill().accessibilityLabel("头像")
              } else {
                Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(tint)
              }
            }.frame(width: 56, height: 56).clipShape(Circle())
            VStack(alignment: .leading, spacing: 6) {
              Text(library.profile?.name.isEmpty == false ? library.profile!.name : "SF 菠萝包")
                .font(.title3.bold()).lineLimit(2)
              Text(library.session.rawValue).font(.footnote).foregroundStyle(
                library.session == .member ? tint : Color.secondary)
            }
          }
          if library.signedInNotice {
            Label("登录成功", systemImage: "checkmark.circle.fill").font(.headline).foregroundStyle(
              tint)
          }
          row(library.session == .member ? "官方个人中心" : "登录与个人中心", "person.crop.circle") {
            library.open(ReaderModel.account)
          }
          row("SF 官方书架", "books.vertical") {
            shelfMode = 2
            library.tab = .shelf
          }
          row(cacheTitle, "arrow.down.circle") { library.cachePanel = true }
          row("刷新登录状态", "arrow.clockwise") { library.refreshSession(reloadProfile: true) }
          row("阅读设置", "textformat.size") { library.preferences = true }
          row("继续阅读", "book") { library.open(library.resume) }
          Text(
            "SF Duo  ·  \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")"
          )
          .font(.caption).foregroundStyle(.secondary)
        }
      }.padding(.horizontal, 20).padding(.vertical, 18).frame(maxWidth: 950, alignment: .leading)
    }
    .scrollDismissesKeyboard(.interactively)
    .refreshable {
      if tab == .home {
        library.recommended = []
        library.refresh = UUID()
      }
      if tab == .search { library.submit(library.query) }
      if tab == .shelf && shelfMode == 2 { library.loadShelf(force: true) }
      if tab == .mine { library.refreshSession(reloadProfile: true) }
    }
  }
  var offlineTitle: String {
    if let progress = downloads.progress { return "离线章节  ·  " + progress }
    return cache.items.isEmpty ? "离线章节" : "离线章节  ·  \(cache.items.count) 章"
  }
  var cacheTitle: String {
    guard cacheOn else { return "缓存模式  ·  关" }
    return cache.items.isEmpty ? "缓存模式  ·  开" : "缓存模式  ·  \(cache.items.count) 章"
  }
  func search() {
    searchActive = false
    library.submit(library.query)
  }
  var resumeCard: some View {
    Button {
      library.open(library.resume)
    } label: {
      HStack(spacing: 16) {
        VStack(alignment: .leading, spacing: 10) {
          Label("继续阅读", systemImage: "bookmark.fill").font(.caption.bold()).foregroundStyle(
            Color(red: 0.92, green: 0.8, blue: 0.55))
          Text(
            current?.title
              ?? (library.resume == ReaderModel.initial ? "不好好当反派，只能和黄毛贴贴！" : "上次阅读的章节")
          )
          .font(.title3.bold()).multilineTextAlignment(.leading).lineLimit(2)
          Text(
            current?.detail ?? (library.resume == ReaderModel.initial ? "第二十一章 和我回家" : "接着上次的位置读")
          )
          .font(.subheadline).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
        }
        Spacer(minLength: 0)
        Image(systemName: "book.pages").font(.system(size: 38, weight: .light)).foregroundStyle(
          .white.opacity(0.9))
      }.padding(22).foregroundStyle(.white).background(
        LinearGradient(
          colors: [
            Color(red: 0.07, green: 0.22, blue: 0.24), Color(red: 0.13, green: 0.38, blue: 0.35),
          ], startPoint: .topLeading, endPoint: .bottomTrailing),
        in: RoundedRectangle(cornerRadius: 22))
    }.buttonStyle(.plain)
  }
  @ViewBuilder var shelfList: some View {
    let items = shelfMode == 0 ? library.recent : library.favorites
    if items.isEmpty {
      if shelfMode == 0 {
        resumeCard
      } else {
        ContentUnavailableView(
          "尚未收藏", systemImage: "bookmark", description: Text("在首页或搜索中点开作品，加入本地书架。"))
      }
    } else {
      ForEach(items) { book in
        HStack(spacing: 14) {
          Button {
            library.open(book.chapter ?? book.catalog ?? book.url)
          } label: {
            HStack(spacing: 14) {
              Cover(book: book).frame(width: 58)
              VStack(alignment: .leading, spacing: 6) {
                Text(book.title).font(.headline).lineLimit(2)
                Text(book.detail.isEmpty ? "选择章节" : book.detail).font(.subheadline).foregroundStyle(
                  .secondary
                ).lineLimit(1)
              }.multilineTextAlignment(.leading)
              Spacer(minLength: 0)
            }.contentShape(Rectangle())
          }.buttonStyle(.plain)
          Button {
            library.selectedBook = book
          } label: {
            Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
          }.accessibilityLabel("作品选项")
        }
      }
    }
  }
  func row(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 14) {
        Image(systemName: icon).foregroundStyle(tint).frame(width: 24)
        Text(title).lineLimit(2).multilineTextAlignment(.leading)
        Spacer()
        Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
      }.padding(.horizontal, 14).frame(minHeight: 54).background(
        .quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
    }.buttonStyle(.plain)
  }
}

extension String {
  fileprivate var accessibilityChunks: [String] {
    var parts: [String] = []
    var rest = self[...]
    while !rest.isEmpty {
      let block = rest.prefix(340)
      let end = block.lastIndex(of: "\n").map { rest.index(after: $0) } ?? block.endIndex
      let text = String(rest[..<end])
      if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(text) }
      rest = rest[end...]
    }
    return parts
  }
}

// The protected personal center redirects guests to /login. Inspect only its
// HTTPS response status and destination, before rendering any account content.
enum SessionState: String {
  case unknown = "登录状态待确认"
  case checking = "正在确认登录状态…"
  case guest = "未登录"
  case member = "已登录 SF 菠萝包"
}
@MainActor final class SessionCheck: NSObject, WKNavigationDelegate {
  private var web: WKWebView?
  private var timeout: Task<Void, Never>?
  private var completion: ((SessionState) -> Void)?
  func start(_ completion: @escaping (SessionState) -> Void) {
    self.completion = completion
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .default()
    configuration.defaultWebpagePreferences.preferredContentMode = .mobile
    configuration.defaultWebpagePreferences.allowsContentJavaScript = false
    let view = WKWebView(frame: .zero, configuration: configuration)
    web = view
    view.navigationDelegate = self
    view.load(
      URLRequest(
        url: ReaderModel.account, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10))
    timeout = Task { [weak self] in
      try? await Task.sleep(for: .seconds(12))
      if !Task.isCancelled { self?.finish(.unknown) }
    }
  }
  private func finish(_ state: SessionState) {
    let done = completion
    cancel()
    done?(state)
  }
  func cancel() {
    completion = nil
    timeout?.cancel()
    timeout = nil
    web?.navigationDelegate = nil
    web?.stopLoading()
    web = nil
  }
  func webView(
    _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    guard let u = action.request.url, u.scheme == "https", u.host == "m.sfacg.com",
      u.path.lowercased() == "/my"
    else {
      let guest =
        action.request.url?.host == "m.sfacg.com"
        && action.request.url?.path.lowercased() == "/login"
      decisionHandler(.cancel)
      finish(guest ? .guest : .unknown)
      return
    }
    decisionHandler(.allow)
  }
  func webView(
    _ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
    decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
  ) {
    let http = response.response as? HTTPURLResponse
    let member =
      http?.url?.host == "m.sfacg.com" && http?.url?.path.lowercased() == "/my"
      && http?.statusCode == 200 && http?.mimeType == "text/html"
    let guest = http?.url?.path.lowercased() == "/login"
    decisionHandler(.cancel)
    finish(member ? .member : guest ? .guest : .unknown)
  }
  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) { finish(.unknown) }
}

// The name and avatar shown on SF's own personal center, kept for display only.
struct Profile: Codable, Equatable {
  var name: String
  var avatar: URL?
  var updated: Date
  private static let key = "account.profile"
  private static let image = URL.applicationSupportDirectory.appending(path: "avatar")
  static var saved: Profile? {
    UserDefaults.standard.data(forKey: key).flatMap {
      try? JSONDecoder().decode(Profile.self, from: $0)
    }
  }
  static func save(_ profile: Profile?) {
    UserDefaults.standard.set(profile.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
  }
  static var savedAvatar: UIImage? { (try? Data(contentsOf: image)).flatMap(UIImage.init) }
  static func saveAvatar(_ data: Data?) {
    guard let data else {
      try? FileManager.default.removeItem(at: image)
      return
    }
    try? FileManager.default.createDirectory(
      at: .applicationSupportDirectory, withIntermediateDirectories: true)
    try? data.write(to: image, options: .atomic)
  }
}

@MainActor final class ProfileLoader: NSObject, WKNavigationDelegate {
  private var web: WKWebView?
  private var timeout: Task<Void, Never>?
  private var completion: (((name: String, avatar: URL?)?) -> Void)?
  // Ask the same sign-in endpoint SF's pages use, then find the avatar on the page.
  private static let script = """
    const info = await new Promise(done => {
      const name = 'sfDuoProfile' + Date.now();
      const end = value => { window[name] = () => {}; done(value); };
      window[name] = value => end(Array.isArray(value) ? value[0] : value);
      const tag = document.createElement('script');
      tag.src = 'https://passport.sfacg.com/Ajax/GetLoginInfo.ashx?callback=' + name;
      tag.onerror = () => end(null);
      setTimeout(() => end(null), 6000);
      document.head.append(tag);
    });
    const plain = text => { const t = document.createElement('textarea'); t.innerHTML = text; return t.value.trim(); };
    const official = text => {
      try {
        const url = new URL(text, location.href);
        url.protocol = 'https:';
        return /(^|\\.)sfacg\\.com$/.test(url.hostname) ? url.href : '';
      } catch { return ''; }
    };
    const images = Array.from(document.images, i => i.dataset.original || i.dataset.src || i.src);
    for (const node of document.querySelectorAll('[style*="background"]')) {
      const found = /url\\(["']?([^"')]+)/.exec(node.style.backgroundImage);
      if (found) images.push(found[1]);
    }
    const avatar = images.filter(Boolean).map(official)
      .find(url => /avatar|\\/face|userface|headpic|usericon|userpic/i.test(url));
    return {
      name: info && info.login !== 'false' ? plain(String(info.nickname || '')) : '',
      avatar: avatar || ''
    };
    """
  func start(_ completion: @escaping ((name: String, avatar: URL?)?) -> Void) {
    self.completion = completion
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .default()
    configuration.defaultWebpagePreferences.preferredContentMode = .mobile
    let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 800), configuration: configuration)
    web = view
    view.navigationDelegate = self
    view.load(URLRequest(url: ReaderModel.account, timeoutInterval: 12))
    timeout = Task { [weak self] in
      try? await Task.sleep(for: .seconds(20))
      if !Task.isCancelled { self?.finish(nil) }
    }
  }
  private func finish(_ found: (name: String, avatar: URL?)?) {
    let done = completion
    cancel()
    done?(found)
  }
  func cancel() {
    completion = nil
    timeout?.cancel()
    web?.navigationDelegate = nil
    web?.stopLoading()
    web = nil
  }
  func webView(
    _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    if action.targetFrame?.isMainFrame == false {
      decisionHandler(.allow)
      return
    }
    let url = action.request.url
    let mine =
      url?.scheme == "https" && url?.host == "m.sfacg.com" && url?.path.lowercased() == "/my"
    decisionHandler(mine ? .allow : .cancel)
    if !mine { finish(nil) }
  }
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    Task { [weak self] in
      let result =
        try? await webView.callAsyncJavaScript(Self.script, contentWorld: .page) as? [String: Any]
      let avatar = (result?["avatar"] as? String).flatMap { URL(string: $0) }
      self?.finish(
        result.map {
          ($0["name"] as? String ?? "", avatar.flatMap { ReaderModel.supported($0) ? $0 : nil })
        })
    }
  }
  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) { finish(nil) }
  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    finish(nil)
  }
}

// Text of chapters the reader has opened, for offline reading. Nothing is fetched
// ahead: SF checks each chapter visit, and saved copies follow what it displayed.
struct SavedChapter: Codable, Identifiable {
  let url: URL
  let title, bookTitle: String
  let prev, next, catalog, book: URL?
  let bytes: Int
  let id: String
  var pictures: [ChapterPicture]?
  // Whether the pictures could be read as text. Not tried yet when empty.
  var written: Bool?
  // The version of the text reader that decided it.
  var reader: Int?
  var isRead: Bool { written != nil && reader == PictureText.version }
  var group: String { book?.path ?? catalog?.path ?? url.path }
  var order: Int { Int(url.lastPathComponent) ?? 0 }
}

@MainActor final class ChapterCache: ObservableObject {
  static let shared = ChapterCache()
  static let setting = "reader.cache"
  static var enabled: Bool { UserDefaults.standard.object(forKey: setting) as? Bool ?? true }
  static func key(_ url: URL) -> String {
    ((url.host ?? "") + url.path).lowercased().replacingOccurrences(of: "/", with: "_")
  }
  @Published private(set) var items: [SavedChapter] = []
  static let folder = URL.applicationSupportDirectory.appending(path: "Chapters")
  private var folder: URL { Self.folder }
  private var index: URL { folder.appending(path: "index.json") }
  private func file(_ id: String) -> URL { folder.appending(path: id + ".txt") }
  var bytes: Int { items.reduce(0) { $0 + $1.bytes } }

  init() {
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var folder = folder
    try? folder.setResourceValues(values)
    if let data = try? Data(contentsOf: index) {
      items = (try? JSONDecoder().decode([SavedChapter].self, from: data)) ?? []
    }
  }
  func has(_ url: URL) -> Bool { items.contains { $0.id == Self.key(url) } }
  func bookTitle(_ url: URL) -> String { items.first { $0.id == Self.key(url) }?.bookTitle ?? "" }
  func chapter(_ url: URL) -> Chapter? {
    guard Self.enabled, ReaderModel.isChapter(url),
      let item = items.first(where: { $0.id == Self.key(url) })
    else { return nil }
    let written = item.written == true && item.isRead ? try? String(contentsOf: file(item.id), encoding: .utf8) : nil
    if let pictures = item.pictures, written?.isEmpty ?? true {
      guard pictures.allSatisfy({ FileManager.default.fileExists(atPath: $0.url.path) })
      else { return nil }
      return Chapter(
        url: item.url, title: item.title, text: "", prev: item.prev, next: item.next,
        catalog: item.catalog, book: item.book, fraction: 0, cached: true, pictures: pictures)
    }
    guard let text = try? String(contentsOf: file(item.id), encoding: .utf8), !text.isEmpty
    else { return nil }
    return Chapter(
      url: item.url, title: item.title, text: text, prev: item.prev, next: item.next,
      catalog: item.catalog, book: item.book, fraction: 0, cached: true, scans: item.pictures ?? [])
  }
  // Reads a picture chapter as text, on this phone. The pictures stay for comparison.
  func readPictures(_ url: URL) async -> String? {
    guard let item = items.first(where: { $0.id == Self.key(url) }), let pictures = item.pictures,
      !item.isRead, pictures.allSatisfy(\.ink)
    else { return nil }
    let files = pictures.map(\.url)
    let started = Date()
    let read = await Task.detached(priority: .userInitiated) {
      Result {
        let images = files.compactMap { UIImage(contentsOfFile: $0.path)?.cgImage }
        guard images.count == files.count else { throw CocoaError(.fileReadNoSuchFile) }
        return try PictureText.read(images)
      }
    }.value
    guard let place = items.firstIndex(where: { $0.id == item.id && $0.pictures == pictures })
    else { return nil }
    let result: PictureText.Result
    do {
      result = try read.get()
    } catch is PictureText.Unreadable {
      items[place].written = false
      items[place].reader = PictureText.version
      store()
      return "图片排版认不出来，按图片显示"
    } catch {
      // The system may refuse in the background. The next visit tries again.
      return "这次没有转成文字（\(error.localizedDescription)），打开时再试"
    }
    let seconds = String(format: "%.1f", -started.timeIntervalSinceNow)
    let count = "认出 \(result.expected - result.missing)/\(result.expected) 字，\(result.note)，用时 \(seconds) 秒"
    // Keep the pictures on screen rather than show text with gaps.
    var good = result.expected >= 20 && result.missing * 50 <= result.expected
    if good {
      let data = Data(result.paragraphs.joined(separator: "\n").utf8)
      good = (try? data.write(to: file(item.id), options: .atomic)) != nil
    }
    items[place].written = good
    items[place].reader = PictureText.version
    store()
    return (good ? "已转成文字，" : "文字不完整，仍按图片显示，") + count
  }
  func save(_ chapter: Chapter, bookTitle: String) {
    guard Self.enabled, ReaderModel.isChapter(chapter.url) else { return }
    let id = Self.key(chapter.url)
    let data = Data(chapter.text.utf8)
    guard (try? data.write(to: file(id), options: .atomic)) != nil else { return }
    erasePictures([id])
    items.removeAll { $0.id == id }
    items.append(
      SavedChapter(
        url: chapter.url, title: chapter.title, bookTitle: bookTitle, prev: chapter.prev,
        next: chapter.next, catalog: chapter.catalog, book: chapter.book, bytes: data.count, id: id))
    store()
  }
  func save(_ chapter: Chapter, strips: [PictureGrabber.Strip], bookTitle: String) -> Bool {
    guard Self.enabled, ReaderModel.isChapter(chapter.url), !strips.isEmpty else { return false }
    let id = Self.key(chapter.url)
    erasePictures([id])
    var pictures: [ChapterPicture] = []
    for (number, strip) in strips.enumerated() {
      let picture = ChapterPicture(
        file: "\(id)-\(number).img", width: strip.width, height: strip.height, ink: strip.ink)
      pictures.append(picture)
      guard (try? strip.data.write(to: picture.url, options: .atomic)) != nil else {
        for picture in pictures { try? FileManager.default.removeItem(at: picture.url) }
        remove([id])
        return false
      }
    }
    try? FileManager.default.removeItem(at: file(id))
    items.removeAll { $0.id == id }
    items.append(
      SavedChapter(
        url: chapter.url, title: chapter.title, bookTitle: bookTitle, prev: chapter.prev,
        next: chapter.next, catalog: chapter.catalog, book: chapter.book,
        bytes: strips.reduce(0) { $0 + $1.data.count }, id: id, pictures: pictures))
    store()
    return true
  }
  private func erasePictures(_ ids: [String]) {
    for picture in items.filter({ ids.contains($0.id) }).flatMap({ $0.pictures ?? [] }) {
      try? FileManager.default.removeItem(at: picture.url)
    }
  }
  func remove(_ ids: [String]) {
    guard items.contains(where: { ids.contains($0.id) }) else { return }
    erasePictures(ids)
    for id in ids { try? FileManager.default.removeItem(at: file(id)) }
    items.removeAll { ids.contains($0.id) }
    store()
  }
  private func store() {
    try? JSONEncoder().encode(items).write(to: index, options: .atomic)
  }
}

struct CachePanel: View {
  let open: (URL) -> Void
  @ObservedObject private var cache = ChapterCache.shared
  @ObservedObject private var downloads = Downloader.shared
  @AppStorage(ChapterCache.setting) private var enabled = true
  @Environment(\.dismiss) private var dismiss
  @State private var clearing = false
  @State private var erasing: String?
  private var books: [(id: String, title: String, chapters: [SavedChapter])] {
    var order: [String] = []
    for item in cache.items.reversed() where !order.contains(item.group) { order.append(item.group) }
    return order.map { group in
      let chapters = cache.items.filter { $0.group == group }.sorted { $0.order < $1.order }
      let title = chapters.last { !$0.bookTitle.isEmpty }?.bookTitle ?? "未命名作品"
      return (group, title, chapters)
    }
  }
  var body: some View {
    NavigationStack {
      List {
        if downloads.job != nil || downloads.message != nil {
          Section("下载") { DownloadStatus(open: open) }
        }
        Section { NavigationLink("下载记录") { DownloadLogPanel() } }
        Section {
          Toggle("缓存模式", isOn: $enabled)
        } footer: {
          Text("打开过的章节会自动保存在本机，没有网络时也能阅读。要提前下载，在阅读页或作品选项里点下载图标。付费章节在 SF 网页上是图片，会在本机转成文字，原图也会保留。关闭后不再保存，也不使用已有缓存。")
        }
        if cache.items.isEmpty {
          Text("还没有缓存的章节").foregroundStyle(.secondary)
        }
        ForEach(books, id: \.id) { book in
          DisclosureGroup {
            ForEach(book.chapters) { item in
              Button(item.title) { open(item.url) }.foregroundStyle(.primary).disabled(!enabled)
                .swipeActions {
                  Button("删除", role: .destructive) { cache.remove([item.id]) }.tint(.red)
                }
            }
          } label: {
            VStack(alignment: .leading, spacing: 4) {
              Text(book.title).font(.headline).lineLimit(2)
              Text("\(book.chapters.count) 章").font(.footnote).foregroundStyle(.secondary)
            }
            // On the group itself this would also appear on every chapter.
            .swipeActions { Button("删除本书") { erasing = book.id }.tint(.red) }
          }
        }
        if !cache.items.isEmpty {
          Button(
            "清空缓存（\(Int64(cache.bytes).formatted(.byteCount(style: .file)))）", role: .destructive
          ) { clearing = true }
            .confirmationDialog("清空全部缓存章节？", isPresented: $clearing, titleVisibility: .visible) {
              Button("清空", role: .destructive) { cache.remove(cache.items.map(\.id)) }
            } message: {
              Text("阅读进度和书架不受影响。")
            }
        }
      }
      .confirmationDialog(
        "删除《\(books.first { $0.id == erasing }?.title ?? "")》下载的全部章节？",
        isPresented: Binding(get: { erasing != nil }, set: { if !$0 { erasing = nil } }),
        titleVisibility: .visible, presenting: books.first { $0.id == erasing }
      ) { book in
        Button("删除 \(book.chapters.count) 章", role: .destructive) {
          cache.remove(book.chapters.map(\.id))
        }
      } message: { _ in
        Text("阅读进度和书架不受影响。")
      }
      .navigationTitle("离线章节").navigationBarTitleDisplayMode(.inline)
      .toolbar { Button("完成") { dismiss() } }
    }
  }
}

@MainActor final class ShelfLoader: NSObject, WKNavigationDelegate {
  enum Result {
    case page([ShelfGroup], [Book])
    case guest, failed
  }
  private var web: WKWebView?
  private var timeout: Task<Void, Never>?
  private var completion: ((Result) -> Void)?
  private static let script = """
    (() => {
      const text = node => (node ? node.innerText || node.textContent || '' : '')
        .split('\\n').map(line => line.trim()).filter(Boolean)[0] || '';
      const image = node => {
        const raw = node && (node.dataset.original || node.dataset.src || node.getAttribute('src'));
        if (!raw) return '';
        const url = new URL(raw, location.href);
        url.protocol = 'https:';
        return url.href;
      };
      const groups = [], books = new Map();
      for (const a of document.querySelectorAll('a[href]')) {
        if (a.hostname !== 'm.sfacg.com') continue;
        if (/^\\/sheets(\\/|$)/i.test(a.pathname)) {
          const name = text(a);
          if (name && name.length <= 20 && !['返回','书架'].includes(name))
            groups.push({name, url: 'https://m.sfacg.com' + a.pathname + a.search});
          continue;
        }
        const match = /^\\/[bi]\\/(\\d+)\\/?$/.exec(a.pathname);
        if (!match) continue;
        const box = a.closest('li') || a;
        const book = books.get(match[1]) || {id: match[1], title: '', cover: ''};
        const picture = a.querySelector('img') || box.querySelector('img');
        book.title ||= text(a) || text(box) || picture?.alt || '';
        book.cover ||= image(picture);
        books.set(match[1], book);
      }
      return {groups, books: Array.from(books.values())};
    })()
    """
  func start(_ url: URL, _ completion: @escaping (Result) -> Void) {
    self.completion = completion
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .default()
    configuration.defaultWebpagePreferences.preferredContentMode = .mobile
    let view = WKWebView(
      frame: CGRect(x: 0, y: 0, width: 390, height: 800), configuration: configuration)
    web = view
    view.navigationDelegate = self
    #if DEBUG
      // Simulator check of the layout with a local page: -debug.shelf <file>.
      if let path = UserDefaults.standard.string(forKey: "debug.shelf"),
        let html = try? String(contentsOfFile: path, encoding: .utf8)
      {
        view.loadHTMLString(html, baseURL: url)
        return
      }
    #endif
    view.load(
      URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15))
    timeout = Task { [weak self] in
      try? await Task.sleep(for: .seconds(20))
      if !Task.isCancelled { self?.finish(.failed) }
    }
  }
  private func finish(_ result: Result) {
    let done = completion
    cancel()
    done?(result)
  }
  func cancel() {
    completion = nil
    timeout?.cancel()
    web?.navigationDelegate = nil
    web?.stopLoading()
    web = nil
  }
  func webView(
    _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    if action.targetFrame?.isMainFrame == false {
      decisionHandler(.allow)
      return
    }
    let url = action.request.url
    let path = url?.path.lowercased() ?? ""
    let official = url?.scheme == "https" && url?.host == "m.sfacg.com"
    let shelf = official && (path == "/sheets" || path.hasPrefix("/sheets/"))
    decisionHandler(shelf ? .allow : .cancel)
    if !shelf { finish(official && path == "/login" ? .guest : .failed) }
  }
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    Task { [weak self, weak webView] in
      for attempt in 0..<8 {
        if attempt > 0 { try? await Task.sleep(for: .milliseconds(400)) }
        guard let webView, self?.completion != nil else { return }
        let found =
          try? await webView.evaluateJavaScript(Self.script, in: nil, contentWorld: .defaultClient)
          as? [String: Any]
        let rows = found?["books"] as? [[String: String]] ?? []
        if rows.isEmpty && attempt < 7 { continue }
        guard found != nil else { break }
        let groups = (found?["groups"] as? [[String: String]] ?? []).compactMap {
          row -> ShelfGroup? in
          guard let name = row["name"], let url = URL(string: row["url"] ?? ""),
            ReaderModel.supported(url)
          else { return nil }
          return ShelfGroup(name: name, url: url)
        }
        let books = rows.compactMap { row -> Book? in
          guard let title = row["title"], !title.isEmpty, let id = row["id"],
            let url = URL(string: "https://m.sfacg.com/b/\(id)/")
          else { return nil }
          let cover = URL(string: row["cover"] ?? "").flatMap {
            ReaderModel.supported($0) ? $0 : nil
          }
          return Book(title: title, url: url, cover: cover)
        }
        self?.finish(.page(groups, books))
        return
      }
      self?.finish(.failed)
    }
  }
  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) { finish(.failed) }
  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    finish(.failed)
  }
}

// What happened to each chapter, kept on this device so that a failed download can be explained.
@MainActor final class DownloadLog: ObservableObject {
  static let shared = DownloadLog()
  @Published private(set) var lines: [String]
  private let file = URL.applicationSupportDirectory.appending(path: "downloads.log")
  private init() {
    let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    lines = text.split(separator: "\n").map(String.init)
  }
  static func add(_ text: String) {
    let time = Date().formatted(
      .verbatim(
        "\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
        timeZone: .current, calendar: .current))
    shared.lines = (shared.lines + [time + "  " + text.replacingOccurrences(of: "\n", with: " ")])
      .suffix(400)
    try? Data(shared.lines.joined(separator: "\n").utf8).write(to: shared.file, options: .atomic)
  }
  func clear() {
    lines = []
    try? FileManager.default.removeItem(at: file)
  }
}

struct DownloadLogPanel: View {
  @ObservedObject private var log = DownloadLog.shared
  var body: some View {
    List {
      if log.lines.isEmpty { Text("还没有记录").foregroundStyle(.secondary) }
      ForEach(Array(log.lines.enumerated().reversed()), id: \.offset) { _, line in
        Text(line).font(.footnote.monospacedDigit()).textSelection(.enabled)
      }
    }
    .navigationTitle("下载记录").navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if !log.lines.isEmpty {
        ShareLink(item: log.lines.joined(separator: "\n"))
        Button("清空", role: .destructive) { log.clear() }
      }
    }
  }
}

struct DownloadTarget: Identifiable {
  let title, number: String
  let after: URL?
  let afterTitle: String
  var id: String { number }
  var catalog: URL { URL(string: "https://m.sfacg.com/i/\(number)/")! }
}

// Books whose locked chapters the person says they have bought. SF's table of contents shows the
// same lock either way. This covers the chapters listed at that moment, by their number, so that
// newer ones are not opened, and perhaps charged, by accident.
enum Bought {
  private static let key = "download.bought"
  static func last(_ number: String) -> Int {
    UserDefaults.standard.dictionary(forKey: key)?[number] as? Int ?? 0
  }
  static func set(_ number: String, last: Int?) {
    var books = UserDefaults.standard.dictionary(forKey: key) ?? [:]
    books[number] = last
    UserDefaults.standard.set(books, forKey: key)
  }
}

// One line of a book's official table of contents.
struct CatalogRow: Identifiable, Equatable {
  let item: DownloadJob.Item
  let volume: String
  let locked: Bool
  var id: URL { item.url }
  var order: Int { Int(id.lastPathComponent) ?? .max }
  // Locked, and not covered by what the person said they bought.
  func closed(_ bought: Int) -> Bool { locked && order > bought }

  private static let script = """
    (() => {
      const text = node => (node.innerText || node.textContent || '').trim();
      const volumes = new Map();
      const volume = list => {
        if (volumes.has(list)) return volumes.get(list);
        let name = '';
        for (let node = list; node && node !== document.body && !name; node = node.parentElement)
          for (let near = node.previousElementSibling; near && !name; near = near.previousElementSibling)
            if (!near.matches('a[href]') && !near.querySelector('a[href]'))
              name = text(near).split('\\n')[0].trim();
        volumes.set(list, name);
        return name;
      };
      return Array.from(document.querySelectorAll('a[href]'))
        .filter(a => a.hostname === 'm.sfacg.com' && /^\\/(vip\\/)?c\\/\\d+\\/?$/i.test(a.pathname))
        .map(a => ({
          url: 'https://m.sfacg.com' + a.pathname.replace(/\\/$/, ''),
          title: text(a),
          volume: volume(a.closest('ul, ol') || a.parentElement),
          locked: !!a.querySelector('[class*="lock" i]:not([class*="unlock" i])') || /^\\/vip\\//i.test(a.pathname)
        }));
    })()
    """
  @MainActor static func read(_ web: WKWebView?) async -> [CatalogRow] {
    let found =
      try? await web?.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
      as? [[String: Any]]
    // A "latest chapter" link may repeat one from the list. Keep the later one.
    var rows: [CatalogRow] = []
    var seen = Set<URL>()
    for row in (found ?? []).reversed() {
      guard let url = URL(string: row["url"] as? String ?? ""), ReaderModel.isChapter(url),
        seen.insert(url).inserted
      else { continue }
      rows.append(
        CatalogRow(
          item: .init(url: url, title: row["title"] as? String ?? ""),
          volume: row["volume"] as? String ?? "", locked: row["locked"] as? Bool ?? true))
    }
    return rows.reversed()
  }
}

// Opens the official table of contents so that the person can pick chapters from it.
@MainActor final class CatalogLoader: NSObject, ObservableObject, WKNavigationDelegate {
  enum State: Equatable {
    case loading, failed(String)
    case ready([CatalogRow])
  }
  @Published private(set) var state = State.loading
  private var web: WKWebView?
  private var timeout: Task<Void, Never>?

  func start(_ url: URL) {
    close()
    state = .loading
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .default()
    configuration.defaultWebpagePreferences.preferredContentMode = .mobile
    let view = WKWebView(
      frame: CGRect(x: 0, y: 0, width: 390, height: 800), configuration: configuration)
    web = view
    view.navigationDelegate = self
    timeout = Task { [weak self] in
      try? await Task.sleep(for: .seconds(25))
      if !Task.isCancelled { self?.finish(.failed("目录没有打开，请稍后再试。")) }
    }
    #if DEBUG
      // Simulator check of long or locked lists with a local page: -debug.catalog <file>.
      if let path = UserDefaults.standard.string(forKey: "debug.catalog"),
        let html = try? String(contentsOfFile: path, encoding: .utf8)
      {
        view.loadHTMLString(html, baseURL: url)
        return
      }
    #endif
    // Buying a chapter changes its lock, so never show a remembered copy.
    view.load(
      URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
  }
  func close() {
    timeout?.cancel()
    web?.navigationDelegate = nil
    web?.stopLoading()
    web = nil
  }
  private func finish(_ state: State) {
    guard web != nil else { return }
    close()
    self.state = state
  }
  func webView(
    _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    if action.targetFrame?.isMainFrame == false {
      decisionHandler(.allow)
      return
    }
    let url = action.request.url
    let official = url?.scheme == "https" && url?.host == "m.sfacg.com"
    let catalog = official && url?.path.hasPrefix("/i/") == true
    decisionHandler(catalog ? .allow : .cancel)
    if !catalog {
      let login = official && url?.path.lowercased() == "/login"
      finish(.failed(login ? "SF 要求登录后才能看目录。" : "SF 打开了其他页面，没有读到目录。"))
    }
  }
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    Task { [weak self, weak webView] in
      for attempt in 0..<8 {
        if attempt > 0 { try? await Task.sleep(for: .milliseconds(400)) }
        guard let webView, self?.web === webView else { return }
        let rows = await CatalogRow.read(webView)
        if !rows.isEmpty {
          self?.finish(.ready(rows))
          return
        }
      }
      self?.finish(.failed("没有读到这本书的目录，请稍后再试。"))
    }
  }
  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) { failed(error) }
  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    failed(error)
  }
  private func failed(_ error: Error) {
    guard (error as NSError).code != NSURLErrorCancelled else { return }
    finish(.failed(error.localizedDescription))
  }
  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    finish(.failed("网页进程已停止，请重试。"))
  }
}

struct DownloadJob: Codable {
  struct Item: Codable, Equatable {
    let url: URL
    let title: String
  }
  let title: String
  let total, restMinutes: Int
  var queue: [Item]
  var pictures = 0
  var locked = 0
  var sinceRest = 0
  var done: Int { total - queue.count }
}

// Lets a download go on for a while after the person leaves the app. iOS 26 and later show it
// as a Live Activity that the person can cancel, and may end it at any time.
@MainActor final class BackgroundPass {
  private(set) var active = false
  private(set) var requested = false
  var ended: (() -> Void)?
  private var identifier: String?
  private var task: BGTask?
  private var title = ""
  private var subtitle = ""

  // Signing the app for a phone can change its bundle ID, so look up the matching entry.
  private static let prefix: String? = {
    guard #available(iOS 26, *), let bundle = Bundle.main.bundleIdentifier,
      let allowed = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers")
        as? [String], allowed.contains(bundle + ".download.*")
    else { return nil }
    return bundle + ".download."
  }()
  static var available: Bool { prefix != nil }

  // Only works while the app is in front.
  func begin(title: String, subtitle: String) {
    guard !requested else { return }
    requested = true
    self.title = title
    self.subtitle = subtitle
    #if DEBUG
      if UserDefaults.standard.bool(forKey: "debug.background") {
        simulate()
        return
      }
    #endif
    guard #available(iOS 26, *), let prefix = Self.prefix else { return }
    let id = prefix + UUID().uuidString
    guard
      BGTaskScheduler.shared.register(
        forTaskWithIdentifier: id, using: .main,
        launchHandler: { [weak self] task in
          MainActor.assumeIsolated {
            guard let self else { return task.setTaskCompleted(success: true) }
            self.launched(task, id)
          }
        })
    else { return }
    identifier = id
    let request = BGContinuedProcessingTaskRequest(identifier: id, title: title, subtitle: subtitle)
    Task {
      do {
        if #available(iOS 27, *) {
          try await BGTaskScheduler.shared.submitTaskRequest(request)
        } else {
          try BGTaskScheduler.shared.submit(request)
        }
      } catch {
        #if DEBUG
          NSLog("SFDL no background time: %@", String(describing: error))
        #endif
        if identifier == id { identifier = nil }
      }
    }
  }
  private func launched(_ task: BGTask, _ id: String) {
    guard identifier == id else {
      task.setTaskCompleted(success: true)
      return
    }
    self.task = task
    active = true
    task.expirationHandler = { [weak self] in
      DispatchQueue.main.async { self?.expired(id) }
    }
  }
  private func expired(_ id: String) {
    guard identifier == id else { return }
    finish("已暂停", success: false)
    // Do not ask for another one until the person starts or resumes a download.
    requested = true
    ended?()
  }

  // The system ends a task whose progress stands still, so this counts time, rests included.
  func update(_ completed: Double, of total: Double, subtitle: String) {
    #if DEBUG
      if Int(completed) != logged { NSLog("SFDU %d/%d %@", Int(completed), Int(total), subtitle) }
      logged = Int(completed)
    #endif
    guard active, #available(iOS 26, *), let task = task as? BGContinuedProcessingTask else {
      return
    }
    let progress = task.progress
    if progress.totalUnitCount != Int64(total) { progress.totalUnitCount = Int64(total) }
    progress.completedUnitCount = max(
      progress.completedUnitCount, min(Int64(completed), Int64(total) - 1))
    if subtitle != self.subtitle {
      self.subtitle = subtitle
      task.updateTitle(title, subtitle: subtitle)
    }
  }
  func finish(_ text: String, success: Bool) {
    if let identifier, task == nil {
      BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    }
    if #available(iOS 26, *), let task = task as? BGContinuedProcessingTask {
      if success { task.progress.completedUnitCount = task.progress.totalUnitCount }
      task.updateTitle(title, subtitle: text)
    }
    task?.setTaskCompleted(success: success)
    task = nil
    identifier = nil
    active = false
    requested = false
    #if DEBUG
      if stand != .invalid { UIApplication.shared.endBackgroundTask(stand) }
      stand = .invalid
    #endif
  }

  #if DEBUG
    // The simulator has no continued tasks. -debug.background YES stands in with the short time
    // any app gets, which is enough to see whether pages load behind other apps.
    private var stand = UIBackgroundTaskIdentifier.invalid
    private var logged = -1
    private func simulate() {
      let id = "debug"
      identifier = id
      active = true
      stand = UIApplication.shared.beginBackgroundTask { [weak self] in
        MainActor.assumeIsolated { self?.expired(id) }
      }
    }
  #endif
}

// Saves chapters the person asked for, one official page at a time. It rests after every
// batch, opens locked chapters only if the person said they bought them (a book may be set to
// buy on opening), and stops at
// SF's slider, sign-in or purchase prompts for the person to handle.
@MainActor final class Downloader: NSObject, ObservableObject, WKNavigationDelegate,
  WKScriptMessageHandler
{
  static let shared = Downloader()
  static let gap = 8.0
  static let pageTime = 3.0
  static let most = 100
  static func minutes(_ count: Int, rest: Int) -> Int {
    let pages = Double(count) * (gap + pageTime) / 60
    return max(1, Int((pages + Double(max(0, count - 1) / 10 * rest)).rounded(.up)))
  }
  #if DEBUG
    // Simulator check of a page that never loads: -debug.limit 10.
    static var pageLimit: Double {
      let seconds = UserDefaults.standard.double(forKey: "debug.limit")
      return seconds > 0 ? seconds : 25
    }
    // Simulator check of the rests: -debug.batch 2 -debug.rest 10.
    static var batch: Int {
      let size = UserDefaults.standard.integer(forKey: "debug.batch")
      return size > 0 ? size : 10
    }
    static func rest(_ minutes: Int) -> Double {
      let seconds = UserDefaults.standard.double(forKey: "debug.rest")
      return seconds > 0 ? seconds : Double(minutes) * 60
    }
  #else
    static let pageLimit = 25.0
    static let batch = 10
    static func rest(_ minutes: Int) -> Double { Double(minutes) * 60 }
  #endif
  enum Activity: Equatable {
    case stopped, catalog, loading(String)
    case resting(Date)
  }
  private enum Outcome { case saved(String), picture(String), denied, verify, failed(String), stopped }

  @Published private(set) var job: DownloadJob? = {
    UserDefaults.standard.data(forKey: "download.job").flatMap {
      try? JSONDecoder().decode(DownloadJob.self, from: $0)
    }
  }()
  // A locked screen freezes web pages, so keep the phone from locking itself meanwhile.
  @Published private(set) var activity = Activity.stopped {
    didSet { UIApplication.shared.isIdleTimerDisabled = running }
  }
  @Published private(set) var message: String?
  // The chapter page where SF asked for a check.
  @Published private(set) var check: URL?
  var running: Bool { activity != .stopped }
  var progress: String? {
    guard let job else { return activity == .catalog ? "正在读取目录" : nil }
    return (running ? "正在下载 " : "已暂停 ") + "\(job.done)/\(job.total)"
  }

  private var web: WKWebView?
  private var work: Task<Void, Never>?
  private var page: [String: Any]?
  private var loaded = false
  private var loadError: String?
  private let pass = BackgroundPass()
  private var total = 0.0
  private var left = false
  private var lastPictures = ""
  private var inFront: Bool { UIApplication.shared.applicationState == .active }

  private override init() {
    super.init()
    pass.ended = { [weak self] in self?.interrupted() }
    NotificationCenter.default.addObserver(
      self, selector: #selector(leaving), name: UIApplication.didEnterBackgroundNotification,
      object: nil)
  }
  @objc private func leaving() {
    left = true
    if running { DownloadLog.add("离开了 SF Duo，\(pass.active ? "系统给了后台时间" : "系统没有给后台时间")") }
    #if DEBUG
      NSLog("SFDL left the app")
    #endif
  }
  // The system does not say whether the person cancelled or it needed the resources. Do not go
  // on by itself in case it was the person.
  private func interrupted() {
    #if DEBUG
      NSLog("SFDL background time ended")
    #endif
    guard running, !inFront else { return }
    DownloadLog.add("后台任务被取消或被系统中止")
    stop()
    message = "后台下载被停止了，可能是你取消的，也可能是系统中止的。点「继续下载」接着下。"
  }

  // Seconds of work left, counting the longest time a page may take.
  private func remaining(_ job: DownloadJob) -> Double {
    let rests = max(0, (job.sinceRest + job.queue.count - 1) / Self.batch)
    return Double(job.queue.count) * (Self.pageLimit + Self.gap)
      + Double(rests) * Self.rest(job.restMinutes)
  }
  private func report(_ spent: Double) {
    guard let job else { return }
    var text = "已处理 \(job.done)/\(job.total) 章"
    if case .resting = activity { text += "，休息中" }
    pass.update(total - remaining(job) + spent, of: total, subtitle: text)
  }
  // Waits in short steps so that the progress keeps moving.
  private func wait(_ seconds: Double, from spent: Double) async {
    let start = Date()
    while -start.timeIntervalSinceNow < seconds {
      report(spent - start.timeIntervalSinceNow)
      try? await Task.sleep(for: .seconds(1))
      if Task.isCancelled { return }
    }
  }

  func start(_ target: DownloadTarget, count: Int, restMinutes: Int) {
    stop()
    job = nil
    store()
    message = nil
    check = nil
    activity = .catalog
    pass.begin(title: target.title, subtitle: "正在读取目录")
    DownloadLog.add("开始《\(target.title)》：往后 \(count) 章")
    UserDefaults.standard.set(true, forKey: ChapterCache.setting)
    work = Task { [weak self] in
      guard let self else { return }
      await self.plan(target, count: count, restMinutes: restMinutes)
      if self.job != nil && !Task.isCancelled { await self.run() }
    }
  }
  // Chapters picked by hand.
  func start(_ target: DownloadTarget, chapters: [CatalogRow], restMinutes: Int) {
    let bought = Bought.last(target.number)
    let queue = chapters.filter { !$0.closed(bought) && !ChapterCache.shared.has($0.id) }
      .map(\.item)
    guard !queue.isEmpty else { return }
    stop()
    UserDefaults.standard.set(true, forKey: ChapterCache.setting)
    job = DownloadJob(
      title: target.title, total: queue.count, restMinutes: restMinutes, queue: queue)
    DownloadLog.add("开始《\(target.title)》：自己选的 \(queue.count) 章")
    store()
    resume()
  }
  func resume() {
    guard job != nil, !running else { return }
    message = nil
    check = nil
    activity = .loading("")
    work = Task { [weak self] in await self?.run() }
  }
  func stop() {
    if running { DownloadLog.add("停下") }
    work?.cancel()
    work = nil
    activity = .stopped
    pass.finish("已暂停", success: true)
    close()
  }
  func discard() {
    stop()
    job = nil
    message = nil
    check = nil
    store()
  }
  private func store() {
    #if DEBUG
      NSLog(
        "SFDL done=%d/%d front=%d pass=%d awake=%d", job?.done ?? -1, job?.total ?? -1, inFront ? 1 : 0,
        pass.active ? 1 : 0, UIApplication.shared.isIdleTimerDisabled ? 1 : 0)
    #endif
    UserDefaults.standard.set(job.flatMap { try? JSONEncoder().encode($0) }, forKey: "download.job")
  }
  private func pause(_ text: String, note: String = "已停下，请打开 SF Duo 查看", finished: Bool = false) {
    message = text
    DownloadLog.add(text)
    activity = .stopped
    pass.finish(note, success: finished)
    close()
  }

  private func plan(_ target: DownloadTarget, count: Int, restMinutes: Int) async {
    await foreground()
    open(target.catalog)
    let start = Date()
    while !loaded && loadError == nil && start.timeIntervalSinceNow > -25 {
      try? await Task.sleep(for: .milliseconds(300))
      if Task.isCancelled { return }
    }
    let rows = await CatalogRow.read(web)
    if Task.isCancelled { return }
    guard !rows.isEmpty else {
      pause(loadError ?? "没有读到这本书的目录，请稍后再试。")
      return
    }
    var first = 0
    if let after = target.after {
      guard
        let index = rows.firstIndex(where: {
          $0.item.url.lastPathComponent == after.lastPathComponent
        })
      else {
        pause("目录里没有找到当前章节。")
        return
      }
      first = index + 1
    }
    let next = rows[first...].prefix(count)
    guard !next.isEmpty else {
      pause("后面没有新的章节了。")
      return
    }
    let missing = next.filter { !ChapterCache.shared.has($0.item.url) }
    let bought = Bought.last(target.number)
    let queue = missing.filter { !$0.closed(bought) }.map(\.item)
    let locked = missing.count - queue.count
    guard !queue.isEmpty else {
      pause(
        locked == 0
          ? "后面 \(next.count) 章都已经在本机了。"
          : "后面 \(next.count) 章里有 \(locked) 章带锁，没有自动打开，避免扣费。买过的话，在「自己选章节」里说明。")
      return
    }
    job = DownloadJob(
      title: target.title, total: queue.count, restMinutes: restMinutes, queue: queue,
      locked: locked)
    store()
  }

  private func run() async {
    if let job { total = Double(job.done) * (Self.pageLimit + Self.gap) + remaining(job) }
    while let current = job, let item = current.queue.first, !Task.isCancelled {
      if inFront {
        pass.begin(title: current.title, subtitle: "已处理 \(current.done)/\(current.total) 章")
      }
      if ChapterCache.shared.has(item.url) {
        job?.queue.removeFirst()
        store()
        continue
      }
      if current.sinceRest >= Self.batch {
        let until = Date().addingTimeInterval(Self.rest(current.restMinutes))
        activity = .resting(until)
        close()
        await wait(until.timeIntervalSinceNow, from: 0)
        if Task.isCancelled { return }
        job?.sinceRest = 0
      }
      activity = .loading(item.title)
      let outcome = await fetch(item.url)
      if Task.isCancelled { return }
      let place = inFront ? "" : "（在后台）"
      switch outcome {
      case .stopped: return
      case .saved(let note): DownloadLog.add("已保存「\(item.title)」\(place) \(note)")
      case .picture(let note):
        DownloadLog.add("没有保存「\(item.title)」\(place) \(note)")
        job?.pictures += 1
        // Do not keep asking SF for pages that cannot be kept.
        if (job?.pictures ?? 0) >= 3 {
          pause("有 3 章是图片，没能保存下来，先停下了。原因在「下载记录」里。")
          return
        }
      case .denied:
        pause("「\(item.title)」需要登录或购买，已停下。")
        return
      case .verify:
        check = item.url
        pause("SF 要求滑块验证，已停下。完成验证后点继续。")
        return
      case .failed(let reason):
        // Leaving the app or locking the phone can interrupt a page. Try it again on return.
        if !inFront { pass.finish("已暂停，打开 SF Duo 后继续", success: false) }
        if left || !inFront {
          DownloadLog.add("「\(item.title)」\(place) 被打断：\(reason) 稍后重试")
          continue
        }
        pause(reason)
        return
      }
      job?.queue.removeFirst()
      job?.sinceRest += 1
      store()
      if job?.queue.isEmpty == false { await wait(Self.gap, from: -Self.gap) }
    }
    guard !Task.isCancelled, let finished = job else { return }
    var text = "《\(finished.title)》下载完成，保存了 \(finished.total - finished.pictures) 章。"
    if finished.pictures > 0 { text += "\(finished.pictures) 章是图片，没能保存，原因在「下载记录」里。" }
    if finished.locked > 0 { text += "\(finished.locked) 章带锁，没有自动打开。" }
    job = nil
    store()
    pause(text, note: "下载完成", finished: true)
  }

  private func foreground() async {
    while !inFront && !pass.active && !Task.isCancelled {
      try? await Task.sleep(for: .seconds(1))
    }
  }
  private func fetch(_ url: URL) async -> Outcome {
    await foreground()
    if Task.isCancelled { return .stopped }
    left = !inFront
    open(url)
    let start = Date()
    var state = ""
    var since = Date()
    while start.timeIntervalSinceNow > -Self.pageLimit {
      try? await Task.sleep(for: .milliseconds(300))
      if Task.isCancelled { return .stopped }
      report(-start.timeIntervalSinceNow)
      if let loadError { return .failed(loadError) }
      let chapter = ReaderModel.parse(page?["data"] as? [String: Any], url: url)
      let flag = { (name: String) in self.page?[name] as? Bool ?? false }
      let now =
        chapter != nil
        ? "text" : flag("denied") ? "denied" : flag("verify") ? "verify" : flag("image") ? "image" : ""
      if now != state {
        state = now
        since = Date()
      }
      // Wait until the page settles before acting on what it shows.
      let settled = -since.timeIntervalSinceNow
      if let chapter, settled > 1 {
        let title = (page?["data"] as? [String: Any])?["bookTitle"] as? String ?? ""
        ChapterCache.shared.save(chapter, bookTitle: title)
        return ChapterCache.shared.has(url)
          ? .saved("文字 \(chapter.text.count) 字") : .failed("无法保存到本机。")
      }
      if state == "denied" && settled > 2 { return .denied }
      if state == "verify" && settled > 4 { return .verify }
      if state == "image" && loaded && settled > 3 { return await keepPictures(url) }
    }
    return .failed("没有读到「\(job?.queue.first?.title ?? "")」的正文，已停下。")
  }

  private func keepPictures(_ url: URL) async -> Outcome {
    guard let web, let about = page?["about"] as? [String: Any],
      let chapter = ReaderModel.chapter(about, text: "", url: url)
    else { return .picture("没有读到章节信息") }
    let result = await PictureGrabber.grab(web)
    if Task.isCancelled { return .stopped }
    guard !result.strips.isEmpty else { return .picture(result.note) }
    // The same picture twice means a notice from SF rather than the chapter.
    guard result.digest != lastPictures else { return .picture("和上一章的图片相同，可能是 SF 的提示图") }
    lastPictures = result.digest
    let size = result.strips.reduce(0) { $0 + $1.data.count } / 1024
    guard
      ChapterCache.shared.save(
        chapter, strips: result.strips, bookTitle: about["bookTitle"] as? String ?? "")
    else { return .failed("无法保存到本机。") }
    let read = await ChapterCache.shared.readPictures(url).map { $0 + "；" } ?? ""
    return .saved("\(read)图片 \(result.strips.count) 段 \(size) KB，\(result.note)")
  }

  private func open(_ url: URL) {
    page = nil
    loaded = false
    loadError = nil
    if web == nil {
      let configuration = WKWebViewConfiguration()
      configuration.websiteDataStore = .default()
      configuration.defaultWebpagePreferences.preferredContentMode = .mobile
      if let file = Bundle.main.url(forResource: "Reader", withExtension: "js"),
        let script = try? String(contentsOf: file, encoding: .utf8)
      {
        configuration.userContentController.add(
          self, contentWorld: ReaderWebView.world, name: "chapter")
        configuration.userContentController.addUserScript(
          WKUserScript(
            source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true,
            in: ReaderWebView.world))
      }
      let view = WKWebView(
        frame: CGRect(x: 0, y: 0, width: 390, height: 800), configuration: configuration)
      view.navigationDelegate = self
      view.isUserInteractionEnabled = false
      view.accessibilityElementsHidden = true
      // The page only renders inside a window. It sits behind the app's own views.
      let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        .flatMap(\.windows)
      (windows.first { $0.isKeyWindow } ?? windows.first)?.insertSubview(view, at: 0)
      web = view
    }
    #if DEBUG
      // Simulator check of a picture chapter with a local page: -debug.page <file>.
      if ReaderModel.isChapter(url), let path = UserDefaults.standard.string(forKey: "debug.page"),
        let html = try? String(contentsOfFile: path, encoding: .utf8)
      {
        web?.loadHTMLString(html, baseURL: url)
        return
      }
    #endif
    web?.load(
      URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
  }
  private func close() {
    web?.navigationDelegate = nil
    web?.stopLoading()
    web?.configuration.userContentController.removeScriptMessageHandler(
      forName: "chapter", contentWorld: ReaderWebView.world)
    web?.removeFromSuperview()
    web = nil
  }

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    guard message.frameInfo.isMainFrame, message.webView === web, let url = web?.url,
      message.frameInfo.securityOrigin.host == url.host,
      let body = message.body as? [String: Any], let path = body["path"] as? String,
      URL(string: path)?.path == url.path
    else { return }
    page = body
  }
  func webView(
    _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
    decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
  ) {
    if action.targetFrame?.isMainFrame == false {
      decisionHandler(.allow)
      return
    }
    guard let url = action.request.url, url.scheme == "https", url.host == "m.sfacg.com",
      ReaderModel.isChapter(url) || url.path.hasPrefix("/i/")
    else {
      decisionHandler(.cancel)
      let login = action.request.url?.path.lowercased() == "/login"
      loadError = login ? "SF 要求登录，已停下。" : "SF 打开了其他页面，已停下。"
      return
    }
    decisionHandler(.allow)
  }
  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded = true }
  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) { failed(error) }
  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    failed(error)
  }
  private func failed(_ error: Error) {
    guard (error as NSError).code != NSURLErrorCancelled else { return }
    if loadError == nil { loadError = error.localizedDescription }
  }
  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { loadError = "网页进程已停止。" }
}

private struct DownloadStatus: View {
  let open: (URL) -> Void
  @ObservedObject private var downloads = Downloader.shared
  var body: some View {
    if let job = downloads.job {
      VStack(alignment: .leading, spacing: 8) {
        Text(job.title).font(.headline).lineLimit(2)
        ProgressView(value: Double(job.done), total: Double(max(1, job.total)))
        switch downloads.activity {
        case .resting(let until):
          HStack(spacing: 4) {
            Text("已处理 \(job.done)/\(job.total) 章，休息中")
            Text(timerInterval: Date()...max(Date(), until), countsDown: true).monospacedDigit()
          }.font(.footnote).foregroundStyle(.secondary)
        case .loading(let title):
          Text("已处理 \(job.done)/\(job.total) 章  \(title)").font(.footnote)
            .foregroundStyle(.secondary).lineLimit(1)
        default:
          Text("已处理 \(job.done)/\(job.total) 章，已暂停").font(.footnote).foregroundStyle(.secondary)
        }
      }.padding(.vertical, 4)
    } else if downloads.activity == .catalog {
      ProgressView("正在读取目录")
    }
    if let message = downloads.message { Text(message).font(.subheadline) }
    if let check = downloads.check { Button("去完成验证") { open(check) } }
    if downloads.running {
      Button("暂停下载") { downloads.stop() }
    } else if downloads.job != nil {
      Button("继续下载") { downloads.resume() }
    }
    if downloads.job != nil { Button("取消下载", role: .destructive) { downloads.discard() } }
  }
}

private struct RestPicker: View {
  @AppStorage("download.rest") private var rest = 5
  var body: some View {
    Picker("每 10 章休息", selection: $rest) {
      ForEach([3, 5, 10, 15], id: \.self) { Text("\($0) 分钟").tag($0) }
    }
  }
}

private struct ChapterPicker: View {
  let target: DownloadTarget
  let started: () -> Void
  @StateObject private var catalog = CatalogLoader()
  @ObservedObject private var cache = ChapterCache.shared
  @AppStorage("download.rest") private var rest = 5
  @State private var chosen = Set<URL>()
  @State private var full = false
  @State private var bought = 0
  @State private var asking = false

  private struct Volume: Identifiable {
    let id: Int
    let title: String
    var rows: [CatalogRow]
  }
  private func volumes(_ rows: [CatalogRow]) -> [Volume] {
    var result: [Volume] = []
    for row in rows {
      if let last = result.last, last.title == row.volume {
        result[last.id].rows.append(row)
      } else {
        result.append(Volume(id: result.count, title: row.volume, rows: [row]))
      }
    }
    return result
  }
  private func current(_ row: CatalogRow) -> Bool {
    target.after?.lastPathComponent == row.id.lastPathComponent
  }

  var body: some View {
    Group {
      switch catalog.state {
      case .loading: ProgressView("正在读取目录")
      case .failed(let reason):
        ContentUnavailableView {
          Label("没有打开目录", systemImage: "exclamationmark.triangle")
        } description: {
          Text(reason)
        } actions: {
          Button("重试") { catalog.start(target.catalog) }
        }
      case .ready(let rows): list(rows)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .navigationTitle(chosen.isEmpty ? "选择章节" : "已选 \(chosen.count) 章")
    .navigationBarTitleDisplayMode(.inline)
    .onAppear {
      bought = Bought.last(target.number)
      if catalog.state == .loading { catalog.start(target.catalog) }
    }
    .onDisappear { catalog.close() }
  }

  private func list(_ rows: [CatalogRow]) -> some View {
    let saved = Set(cache.items.map(\.id))
    let isSaved = { (row: CatalogRow) in saved.contains(ChapterCache.key(row.id)) }
    let free = { (rows: [CatalogRow]) in
      rows.filter { !$0.closed(bought) && !isSaved($0) }.map(\.id)
    }
    let newest = rows.filter(\.locked).map(\.order).max()
    return ScrollViewReader { scroll in
      List(selection: $chosen) {
        ForEach(volumes(rows)) { volume in
          let open = free(volume.rows)
          let all = !open.isEmpty && chosen.isSuperset(of: open)
          Section {
            ForEach(volume.rows) { row in
              HStack {
                VStack(alignment: .leading, spacing: 2) {
                  Text(row.item.title).foregroundStyle(row.closed(bought) ? .secondary : .primary)
                  if current(row) { Text("读到这里").font(.caption).foregroundStyle(.tint) }
                }
                Spacer()
                if isSaved(row) {
                  Text("已下载").font(.footnote).foregroundStyle(.secondary)
                } else if row.locked {
                  Image(systemName: row.closed(bought) ? "lock.fill" : "lock.open")
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityLabel(row.closed(bought) ? "带锁" : "已买")
                }
              }
              .selectionDisabled(row.closed(bought) || isSaved(row))
            }
          } header: {
            HStack {
              Text(volume.title.isEmpty ? target.title : volume.title)
              Spacer()
              if !open.isEmpty {
                Button(all ? "取消全选" : "全选") {
                  if all { chosen.subtract(open) } else { chosen.formUnion(open) }
                }.font(.subheadline)
              }
            }.textCase(nil)
          }
        }
      }
      .environment(\.editMode, .constant(.active))
      .onAppear {
        if let row = rows.first(where: current) { scroll.scrollTo(row.id, anchor: .center) }
      }
    }
    .onChange(of: chosen) { old, new in
      guard new.count > Downloader.most else {
        if new.count < Downloader.most { full = false }
        return
      }
      // Keep what was picked before, then add in reading order up to the limit.
      let kept = old.intersection(new)
      let added = rows.map(\.id).filter { new.contains($0) && !kept.contains($0) }
      chosen = kept.union(added.prefix(max(0, Downloader.most - kept.count)))
      full = true
    }
    .toolbar {
      if !chosen.isEmpty { Button("清除") { chosen = [] } }
    }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      VStack(spacing: 8) {
        Group {
          if chosen.isEmpty {
            Text("勾选要下载的章节，按住圆圈上下拖可以连续选。")
          } else {
            if full { Text("一次最多选 \(Downloader.most) 章。") }
            if chosen.count > 10 {
              HStack(spacing: 0) {
                Text("每 10 章休息")
                RestPicker().labelsHidden()
              }
            }
          }
        }.font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        if let newest {
          Toggle(
            "带锁的章节我买过了",
            isOn: Binding {
              bought >= newest
            } set: { on in
              if on {
                asking = true
              } else {
                bought = 0
                Bought.set(target.number, last: nil)
                chosen.subtract(rows.filter(\.locked).map(\.id))
              }
            }
          ).font(.subheadline)
            .alert("这些带锁的章节都买过了吗？", isPresented: $asking) {
              Button("都买过了") {
                bought = newest
                Bought.set(target.number, last: newest)
              }
              Button("取消", role: .cancel) {}
            } message: {
              Text(
                "SF 的目录不区分买没买过，买过的也显示锁。没买过的章节，如果你在 SF 开了自动订阅，打开时会直接扣费。只对这本书现有的章节生效，以后更新的仍会锁住。")
            }
        }
        Button {
          Downloader.shared.start(
            target, chapters: rows.filter { chosen.contains($0.id) }, restMinutes: rest)
          started()
        } label: {
          Text(
            chosen.isEmpty
              ? "下载"
              : "下载 \(chosen.count) 章，约 \(Downloader.minutes(chosen.count, rest: rest)) 分钟"
          ).fontWeight(.semibold).frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent).controlSize(.large).disabled(chosen.isEmpty)
      }
      .padding(.horizontal, 20).padding(.vertical, 12).background(.bar)
    }
  }
}

struct DownloadPanel: View {
  let target: DownloadTarget
  let open: (URL) -> Void
  @ObservedObject private var downloads = Downloader.shared
  @AppStorage("download.count") private var count = 10
  @AppStorage("download.rest") private var rest = 5
  @State private var picking = false
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    NavigationStack {
      Form {
        if downloads.job != nil || downloads.message != nil || downloads.running {
          Section("下载进度") { DownloadStatus(open: open) }
        }
        if !downloads.running && downloads.job == nil {
          Section {
            Stepper("下载 \(count) 章", value: $count, in: 5...Downloader.most, step: 5)
            if count > 10 { RestPicker() }
            Button("开始下载") { downloads.start(target, count: count, restMinutes: rest) }
              .fontWeight(.semibold)
          } header: {
            Text(target.title)
          } footer: {
            Text(
              (target.after == nil ? "从第一章开始" : "从「\(target.afterTitle)」的下一章开始")
                + "，大约需要 \(Downloader.minutes(count, rest: rest)) 分钟。")
          }
          Section {
            Button {
              picking = true
            } label: {
              HStack {
                Label("自己选章节", systemImage: "checklist")
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                  .foregroundStyle(.tertiary)
              }
            }
          } footer: {
            VStack(alignment: .leading, spacing: 8) {
              Text(
                "下载期间屏幕会保持常亮。"
                  + (BackgroundPass.available
                    ? "切到别的 App 时会尽量继续，系统可能中途停止。手动锁屏会暂停，回来后接着下。"
                    : "切到别的 App 或锁屏会暂停，回来后自动继续。"))
              Text("带锁的付费章节默认不下载，避免扣费。买过的可以在「自己选章节」里说明。遇到 SF 的滑块验证会停下，等你处理。")
            }
          }
        }
        Section { NavigationLink("下载记录") { DownloadLogPanel() } }
      }
      .navigationTitle("下载章节").navigationBarTitleDisplayMode(.inline)
      .navigationDestination(isPresented: $picking) {
        ChapterPicker(target: target) { picking = false }
      }
      .toolbar { Button("完成") { dismiss() } }
    }
  }
}
