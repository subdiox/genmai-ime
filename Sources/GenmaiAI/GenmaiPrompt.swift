import Foundation

// Prompt format of the genmai converter (the "zenzlc" prompt of the Python training code, `prompt_ids`, and
// zenz_score.py `k2k` / `pre`): BOS + pre(CTX + context + IN + katakana(reading) + OUT), with the context limited
// to its last 500 characters (Unicode scalars, as Python `str` slicing), spaces -> U+3000 and newlines removed.

public enum GenmaiPrompt {
  /// Control characters (private use) of the zenz prompt format.
  public static let inputMarker = "\u{EE00}"
  public static let outputMarker = "\u{EE01}"
  public static let contextMarker = "\u{EE02}"
  /// zenzlc keeps up to this many characters of left context.
  public static let maxContextLength = 500

  /// Hiragana (U+3041 ... U+3096) to katakana; everything else unchanged.
  public static func katakana(_ s: String) -> String {
    var out = String.UnicodeScalarView()
    for c in s.unicodeScalars {
      if c.value >= 0x3041 && c.value <= 0x3096, let k = Unicode.Scalar(c.value + 0x60) {
        out.append(k)
      } else {
        out.append(c)
      }
    }
    return String(out)
  }

  /// zenz `pre`: ' ' -> U+3000, '\n' removed.
  public static func preprocess(_ s: String) -> String {
    var out = String.UnicodeScalarView()
    for c in s.unicodeScalars {
      if c == " " {
        out.append("\u{3000}")
      } else if c != "\n" {
        out.append(c)
      }
    }
    return String(out)
  }

  /// The last `n` Unicode scalars of `s` (Python `s[-n:]`).
  static func suffix(_ s: String, _ n: Int) -> String {
    let u = s.unicodeScalars
    let count = u.count
    guard count > n else { return s }
    return String(String.UnicodeScalarView(u.dropFirst(count - n)))
  }

  /// zenzlc-dict1 uses surface forms in path order. Never truncate a word.
  static func hint(_ words: [String]) -> String {
    var result = ""
    for word in words {
      let value = preprocess(word)
      guard value.unicodeScalars.count >= 2,
        value.range(of: #"[\p{Han}\p{Katakana}]"#, options: .regularExpression) != nil,
        !value.unicodeScalars.contains(where: { (0xEE00...0xEE09).contains($0.value) })
      else { continue }
      let next = result.isEmpty ? value : result + "\u{EE09}" + value
      guard next.unicodeScalars.count <= 64 else { break }
      result = next
    }
    return result.isEmpty ? "" : "\u{EE08}" + result
  }

  public static func text(reading: String, context: String, hint: String = "") -> String {
    let ctx = suffix(context, maxContextLength)
    return preprocess((ctx.isEmpty ? "" : contextMarker + ctx) + inputMarker + katakana(reading) + hint + outputMarker)
  }

  public static func ids(_ tokenizer: GenmaiTokenizer, reading: String, context: String, hint: String = "") -> [Int32] {
    [tokenizer.bosTokenID] + tokenizer.encode(text(reading: reading, context: context, hint: hint))
  }
}
