// The checkpoint indexes UTF-8 words by BLAKE2b with digest_size=6 (RFC 7693).
// A longer digest truncated to six bytes would give different dictionary keys.
enum WordKey {
  private static let iv: [UInt64] = [
    0x6a09_e667_f3bc_c908, 0xbb67_ae85_84ca_a73b, 0x3c6e_f372_fe94_f82b, 0xa54f_f53a_5f1d_36f1,
    0x510e_527f_ade6_82d1, 0x9b05_688c_2b3e_6c1f, 0x1f83_d9ab_fb41_bd6b, 0x5be0_cd19_137e_2179,
  ]
  private static let sigma = [
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
    [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
    [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
    [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
    [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
    [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
    [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
    [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
    [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
    [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
  ]

  static func code(_ text: String) -> UInt64 {
    let bytes = Array(text.utf8)
    var h = iv
    h[0] ^= 0x0101_0006
    for start in stride(from: 0, to: max(1, bytes.count), by: 128) {
      let end = min(bytes.count, start + 128)
      var m = [UInt64](repeating: 0, count: 16)
      for (i, b) in bytes[start..<end].enumerated() { m[i / 8] |= UInt64(b) << (8 * (i % 8)) }
      var v = h + iv
      v[12] ^= UInt64(end)
      if end == bytes.count { v[14] = ~v[14] }
      func rotate(_ x: UInt64, _ n: Int) -> UInt64 { (x >> n) | (x << (64 - n)) }
      func mix(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt64, _ y: UInt64) {
        v[a] &+= v[b] &+ x
        v[d] = rotate(v[d] ^ v[a], 32)
        v[c] &+= v[d]
        v[b] = rotate(v[b] ^ v[c], 24)
        v[a] &+= v[b] &+ y
        v[d] = rotate(v[d] ^ v[a], 16)
        v[c] &+= v[d]
        v[b] = rotate(v[b] ^ v[c], 63)
      }
      for round in 0..<12 {
        let s = sigma[round % 10]
        for i in 0..<4 { mix(i, i + 4, i + 8, i + 12, m[s[2 * i]], m[s[2 * i + 1]]) }
        for i in 0..<4 { mix(i, 4 + (i + 1) % 4, 8 + (i + 2) % 4, 12 + (i + 3) % 4, m[s[8 + 2 * i]], m[s[9 + 2 * i]]) }
      }
      for i in 0..<8 { h[i] ^= v[i] ^ v[i + 8] }
    }
    return (1 << 50) + (h[0].byteSwapped >> 16)
  }
}
