import Testing
@testable import WavelengthWatch_Watch_App

/// The picture below was decoded with Apple's Vision framework on a Mac, as
/// was a code of every length from 1 to 134 bytes. watchOS can't do that.
struct QRCodeTests {
  @Test func drawsTheCodeThatWasDecoded() throws {
    let code = try #require(QRCode("HELLO"))
    #expect(code.modules.map { row in row.map { $0 ? "#" : "." }.joined() } == [
      "#######..#.##.#######",
      "#.....#..###..#.....#",
      "#.###.#.##.##.#.###.#",
      "#.###.#..#.#..#.###.#",
      "#.###.#...#.#.#.###.#",
      "#.....#.....#.#.....#",
      "#######.#.#.#.#######",
      "........##.##........",
      "###.########.##...#..",
      "...#....#.....#....#.",
      "#.#...#...#.#...#####",
      "##..#...#.#...#....#.",
      "#.#..##..##.#.#.#.#..",
      "........##.#.#.#..##.",
      "#######.#..#.###..###",
      "#.....#.######.##....",
      "#.###.#.#..#.###..###",
      "#.###.#...#...##..##.",
      "#.###.#.###.#...#.#.#",
      "#.....#.##....#.#..#.",
      "#######.##..#.##..###",
    ])
  }

  @Test(arguments: [(17, 21), (18, 25), (32, 25), (53, 29), (78, 33), (106, 37), (134, 41)])
  func growsWithTheText(length: Int, size: Int) {
    #expect(QRCode(String(repeating: "a", count: length))?.size == size)
  }

  @Test func refusesTextThatDoesNotFit() {
    #expect(QRCode(String(repeating: "a", count: 135)) == nil)
  }
}
