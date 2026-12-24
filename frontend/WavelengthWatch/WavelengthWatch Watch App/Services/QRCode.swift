import Foundation

/// A QR code for a short address. watchOS has no generator of its own.
///
/// Covers what a sign-in link needs and no more: bytes, error correction level
/// L, and versions 1 to 6 (up to 134 bytes). It always uses mask 0, which any
/// reader accepts.
struct QRCode: Equatable {
  /// Rows from the top, true where the module is dark.
  let modules: [[Bool]]

  var size: Int { modules.count }

  private struct Layout {
    let dataCodewords: Int
    let correctionPerBlock: Int
    let blocks: Int
  }

  private static let layouts = [
    Layout(dataCodewords: 19, correctionPerBlock: 7, blocks: 1),
    Layout(dataCodewords: 34, correctionPerBlock: 10, blocks: 1),
    Layout(dataCodewords: 55, correctionPerBlock: 15, blocks: 1),
    Layout(dataCodewords: 80, correctionPerBlock: 20, blocks: 1),
    Layout(dataCodewords: 108, correctionPerBlock: 26, blocks: 1),
    Layout(dataCodewords: 136, correctionPerBlock: 18, blocks: 2),
  ]

  /// Nil when the text is too long.
  init?(_ text: String) {
    let bytes = Array(text.utf8)
    // Mode and length take 12 bits, which with the final padding is 2 bytes.
    guard let index = Self.layouts.firstIndex(where: { $0.dataCodewords >= bytes.count + 2 }) else { return nil }
    let layout = Self.layouts[index]
    let codewords = Self.addCorrection(to: Self.dataCodewords(bytes, count: layout.dataCodewords), layout: layout)
    var grid = Grid(version: index + 1)
    grid.drawPatterns()
    grid.draw(codewords)
    self.modules = grid.dark
  }

  // MARK: - Codewords

  private static func dataCodewords(_ bytes: [UInt8], count: Int) -> [UInt8] {
    // 4 bits of mode (0100, bytes), 8 of length, the bytes, 4 zero bits.
    var nibbles: [UInt8] = [4, UInt8(bytes.count >> 4), UInt8(bytes.count & 15)]
    nibbles += bytes.flatMap { [$0 >> 4, $0 & 15] }
    nibbles.append(0)
    var result = stride(from: 0, to: nibbles.count, by: 2).map { nibbles[$0] << 4 | nibbles[$0 + 1] }
    var padding: UInt8 = 0xEC
    while result.count < count {
      result.append(padding)
      padding ^= 0xEC ^ 0x11
    }
    return result
  }

  private static func addCorrection(to data: [UInt8], layout: Layout) -> [UInt8] {
    let length = data.count / layout.blocks
    let blocks = (0 ..< layout.blocks).map { Array(data[$0 * length ..< ($0 + 1) * length]) }
    let divisor = generator(degree: layout.correctionPerBlock)
    let corrections = blocks.map { remainder(of: $0, by: divisor) }
    return (0 ..< length).flatMap { i in blocks.map { $0[i] } }
      + (0 ..< layout.correctionPerBlock).flatMap { i in corrections.map { $0[i] } }
  }

  /// Multiplies in GF(256) with the QR polynomial 0x11D.
  private static func multiply(_ x: UInt8, _ y: UInt8) -> UInt8 {
    var product = 0
    for bit in stride(from: 7, through: 0, by: -1) {
      product = (product << 1) ^ ((product >> 7) * 0x11D)
      product ^= (Int(y) >> bit & 1) * Int(x)
    }
    return UInt8(product)
  }

  private static func generator(degree: Int) -> [UInt8] {
    var result = [UInt8](repeating: 0, count: degree - 1) + [1]
    var root: UInt8 = 1
    for _ in 0 ..< degree {
      for i in 0 ..< degree {
        result[i] = multiply(result[i], root)
        if i + 1 < degree { result[i] ^= result[i + 1] }
      }
      root = multiply(root, 2)
    }
    return result
  }

  private static func remainder(of data: [UInt8], by divisor: [UInt8]) -> [UInt8] {
    var result = [UInt8](repeating: 0, count: divisor.count)
    for byte in data {
      let factor = byte ^ result.removeFirst()
      result.append(0)
      for i in divisor.indices {
        result[i] ^= multiply(divisor[i], factor)
      }
    }
    return result
  }

  // MARK: - Drawing

  private struct Grid {
    let size: Int
    let version: Int
    var dark: [[Bool]]
    /// Finders, timing, alignment and format, which data must flow around.
    var isFixed: [[Bool]]

    init(version: Int) {
      self.version = version
      self.size = 17 + 4 * version
      self.dark = Array(repeating: Array(repeating: false, count: size), count: size)
      self.isFixed = dark
    }

    mutating func set(_ x: Int, _ y: Int, _ isDark: Bool) {
      guard (0 ..< size).contains(x), (0 ..< size).contains(y) else { return }
      dark[y][x] = isDark
      isFixed[y][x] = true
    }

    mutating func drawPatterns() {
      for i in 0 ..< size {
        set(6, i, i % 2 == 0)
        set(i, 6, i % 2 == 0)
      }
      for (cx, cy) in [(3, 3), (size - 4, 3), (3, size - 4)] {
        for dy in -4 ... 4 {
          for dx in -4 ... 4 {
            let ring = max(abs(dx), abs(dy))
            set(cx + dx, cy + dy, ring != 2 && ring != 4)
          }
        }
      }
      if version > 1 {
        for dy in -2 ... 2 {
          for dx in -2 ... 2 {
            set(size - 7 + dx, size - 7 + dy, max(abs(dx), abs(dy)) != 1)
          }
        }
      }
      drawFormat()
    }

    /// Level L with mask 0, written twice.
    private mutating func drawFormat() {
      let format = 0b111_0111_1100_0100
      func bit(_ i: Int) -> Bool { format >> i & 1 == 1 }
      for i in 0 ... 5 { set(8, i, bit(i)) }
      set(8, 7, bit(6))
      set(8, 8, bit(7))
      set(7, 8, bit(8))
      for i in 9 ..< 15 { set(14 - i, 8, bit(i)) }
      for i in 0 ..< 8 { set(size - 1 - i, 8, bit(i)) }
      for i in 8 ..< 15 { set(8, size - 15 + i, bit(i)) }
      set(8, size - 8, true)
    }

    /// Fills pairs of columns from the right, going up and down in turn.
    mutating func draw(_ codewords: [UInt8]) {
      var index = 0
      var right = size - 1
      while right >= 1 {
        if right == 6 { right = 5 }
        let goesUp = (right + 1) & 2 == 0
        for step in 0 ..< size {
          let y = goesUp ? size - 1 - step : step
          for x in [right, right - 1] where !isFixed[y][x] {
            let bit = index < codewords.count * 8 && codewords[index >> 3] >> (7 - index & 7) & 1 == 1
            dark[y][x] = bit != ((x + y) % 2 == 0)
            index += 1
          }
        }
        right -= 2
      }
    }
  }
}
