// Menu rows: columns at fixed tab stops, each text cut to fit its column, so a long name never
// pushes the next column out of line (found in B10: a long session name broke the row).

import AppKit

let menuTabs: [CGFloat] = [170, 225]  // left tab stops after the first column at 0
let menuRightTab: CGFloat = 480  // the time, right-aligned
let menuGap: CGFloat = 10

func menuFont() -> NSFont { NSFont.menuFont(ofSize: 0) }
func menuTimeFont() -> NSFont { NSFont.monospacedDigitSystemFont(ofSize: menuFont().pointSize, weight: .regular) }

func textWidth(_ s: String, _ font: NSFont) -> CGFloat {
  ceil((s as NSString).size(withAttributes: [.font: font]).width)
}

/// `s`, or as much of it as fits in `width` points, ending in "…".
func fit(_ s: String, width: CGFloat, font: NSFont) -> String {
  // No column holds 200 characters: cut first, so a huge name costs nothing (audit finding 5).
  let s = s.count > 200 ? String(s.prefix(200)) : s
  if textWidth(s, font) <= width {
    return s
  }
  var t = s
  while !t.isEmpty && textWidth(t + "…", font) > width {
    t.removeLast()
  }
  return t + "…"
}

/// The three texts of a row after fitting, and the width each may take. A nil `second` lets
/// `first` use the second column too.
func menuColumns(first: String, second: String?, third: String, right: String) -> [(String, CGFloat)] {
  let font = menuFont()
  let rightWidth = textWidth(right, menuTimeFont())
  let w1 = (second == nil ? menuTabs[1] : menuTabs[0]) - menuGap
  let w2 = menuTabs[1] - menuTabs[0] - menuGap
  let w3 = menuRightTab - rightWidth - menuGap - menuTabs[1]
  var cols = [(fit(first, width: w1, font: font), w1)]
  if let second {
    cols.append((fit(second, width: w2, font: font), w2))
  }
  cols.append((fit(third, width: w3, font: font), w3))
  return cols
}

/// One menu row: the columns, then the time right-aligned at `menuRightTab`.
func menuRow(first: String, second: String?, third: String, right: String) -> NSAttributedString {
  let p = NSMutableParagraphStyle()
  p.tabStops =
    (second == nil ? [menuTabs[1]] : menuTabs).map { NSTextTab(textAlignment: .left, location: $0) }
    + [NSTextTab(textAlignment: .right, location: menuRightTab)]
  let cols = menuColumns(first: first, second: second, third: third, right: right).map(\.0)
  let s = NSMutableAttributedString(
    string: cols.joined(separator: "\t") + "\t", attributes: [.paragraphStyle: p, .font: menuFont()])
  s.append(
    NSAttributedString(
      string: right,
      attributes: [.paragraphStyle: p, .foregroundColor: NSColor.secondaryLabelColor, .font: menuTimeFont()]))
  return s
}
