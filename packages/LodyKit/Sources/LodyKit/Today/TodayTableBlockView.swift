import LodyDesignSystem
import UIKit

/// Pure geometry layout calculator for Today table grids (§4: cells wrap up to 320 pt wide, horizontal scroll inside row).
@MainActor
enum TodayTableLayout {
  static let minCellWidth: CGFloat = 56
  static let maxCellWidth: CGFloat = 320
  static let cellHorizontalPadding: CGFloat = 10
  static let cellVerticalPadding: CGFloat = 7
  static let minRowHeight: CGFloat = 32

  struct Metrics: Equatable {
    let columnWidths: [CGFloat]
    let headerHeight: CGFloat
    let rowHeights: [CGFloat]
    let totalWidth: CGFloat
    let totalHeight: CGFloat
  }

  static func headerFont() -> UIFont {
    .dynamic(of: 13.5, weight: .semibold)
  }

  static func bodyFont() -> UIFont {
    .dynamic(of: 13.5, weight: .regular)
  }

  static func compute(table: TodayTableData) -> Metrics {
    let cols = table.columnCount
    guard cols > 0 else {
      return Metrics(columnWidths: [], headerHeight: 0, rowHeights: [], totalWidth: 0, totalHeight: 0)
    }

    let hFont = headerFont()
    let bFont = bodyFont()
    let maxTextWidth = maxCellWidth - cellHorizontalPadding * 2

    var colWidths = Array(repeating: minCellWidth, count: cols)
    for col in 0..<cols {
      let headerWidth = measureSingleLineWidth(table.headers[col], font: hFont)
      var best = headerWidth + cellHorizontalPadding * 2
      for row in table.rows {
        let cellText = col < row.count ? row[col] : ""
        let cellW = measureSingleLineWidth(cellText, font: bFont) + cellHorizontalPadding * 2
        if cellW > best { best = cellW }
      }
      colWidths[col] = min(maxCellWidth, max(minCellWidth, ceil(best)))
    }

    let headerHeight = measureRowHeight(cells: table.headers, colWidths: colWidths, font: hFont, maxFallbackWidth: maxTextWidth)
    let rowHeights = table.rows.map { row in
      measureRowHeight(cells: row, colWidths: colWidths, font: bFont, maxFallbackWidth: maxTextWidth)
    }

    let totalWidth = colWidths.reduce(0, +)
    let totalHeight = headerHeight + rowHeights.reduce(0, +)
    return Metrics(
      columnWidths: colWidths,
      headerHeight: headerHeight,
      rowHeights: rowHeights,
      totalWidth: totalWidth,
      totalHeight: totalHeight
    )
  }

  private static func measureSingleLineWidth(_ text: String, font: UIFont) -> CGFloat {
    guard !text.isEmpty else { return 0 }
    var maxLine: CGFloat = 0
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
      let width = (String(line) as NSString).size(withAttributes: [.font: font]).width
      if width > maxLine { maxLine = width }
    }
    return maxLine
  }

  private static func measureRowHeight(
    cells: [String],
    colWidths: [CGFloat],
    font: UIFont,
    maxFallbackWidth: CGFloat
  ) -> CGFloat {
    var maxHeight = minRowHeight
    for (col, width) in colWidths.enumerated() {
      let text = col < cells.count ? cells[col] : ""
      guard !text.isEmpty else { continue }
      let textWidth = max(20, min(maxFallbackWidth, width - cellHorizontalPadding * 2))
      let rect = (text as NSString).boundingRect(
        with: CGSize(width: textWidth, height: .greatestFiniteMagnitude),
        options: [.usesLineFragmentOrigin, .usesFontLeading],
        attributes: [.font: font],
        context: nil
      )
      let cellHeight = ceil(rect.height) + cellVerticalPadding * 2
      if cellHeight > maxHeight { maxHeight = cellHeight }
    }
    return maxHeight
  }
}

/// Read-only horizontally scrollable grid view for Today `kind == .table` nodes (§4).
/// Consumes `TodayTableData` directly so switching from GFM parsing to structured rows leaves this view unchanged.
@MainActor
final class TodayTableBlockView: UIView {
  private let containerView = UIView()
  private let scrollView = UIScrollView()
  private let gridView = TodayTableGridCanvasView()
  private let fallbackLabel = UILabel()

  private var gridWidthConstraint: NSLayoutConstraint!
  private var gridHeightConstraint: NSLayoutConstraint!

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear

    containerView.backgroundColor = TodayPalette.elevatedSurface
    containerView.layer.cornerRadius = 8
    containerView.layer.cornerCurve = .continuous
    containerView.layer.borderWidth = 1.0 / max(1, UIScreen.main.scale)
    containerView.layer.borderColor = TodayPalette.separator.cgColor
    containerView.clipsToBounds = true
    containerView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(containerView)

    scrollView.backgroundColor = .clear
    scrollView.showsHorizontalScrollIndicator = true
    scrollView.showsVerticalScrollIndicator = false
    scrollView.alwaysBounceHorizontal = false
    scrollView.alwaysBounceVertical = false
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    containerView.addSubview(scrollView)

    gridView.translatesAutoresizingMaskIntoConstraints = false
    scrollView.addSubview(gridView)

    fallbackLabel.font = TodayTableLayout.bodyFont()
    fallbackLabel.textColor = TodayPalette.label
    fallbackLabel.numberOfLines = 0
    fallbackLabel.isHidden = true
    fallbackLabel.translatesAutoresizingMaskIntoConstraints = false
    containerView.addSubview(fallbackLabel)

    gridWidthConstraint = gridView.widthAnchor.constraint(equalToConstant: 80)
    gridHeightConstraint = gridView.heightAnchor.constraint(equalToConstant: 32)

    NSLayoutConstraint.activate([
      containerView.topAnchor.constraint(equalTo: topAnchor),
      containerView.bottomAnchor.constraint(equalTo: bottomAnchor),
      containerView.leadingAnchor.constraint(equalTo: leadingAnchor),
      containerView.trailingAnchor.constraint(equalTo: trailingAnchor),

      scrollView.topAnchor.constraint(equalTo: containerView.topAnchor),
      scrollView.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
      scrollView.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),

      gridView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
      gridView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
      gridView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
      gridView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
      gridWidthConstraint,
      gridHeightConstraint,

      fallbackLabel.topAnchor.constraint(equalTo: containerView.topAnchor, constant: 8),
      fallbackLabel.bottomAnchor.constraint(equalTo: containerView.bottomAnchor, constant: -8),
      fallbackLabel.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 10),
      fallbackLabel.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -10),
    ])

    lodyObserveTraitChanges([.userInterfaceStyle]) { (view: TodayTableBlockView, _) in
      view.containerView.layer.borderColor = TodayPalette.separator.cgColor
      view.gridView.setNeedsDisplay()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(row: TodayNodeRow, availableWidth: CGFloat) {
    if let table = TodayTableDataSource.table(for: row) {
      fallbackLabel.isHidden = true
      scrollView.isHidden = false
      let metrics = TodayTableLayout.compute(table: table)
      let displayWidth = max(availableWidth, metrics.totalWidth)
      gridWidthConstraint.constant = displayWidth
      gridHeightConstraint.constant = metrics.totalHeight
      gridView.configure(table: table, metrics: metrics, displayWidth: displayWidth)
      scrollView.setContentOffset(.zero, animated: false)
    } else {
      scrollView.isHidden = true
      fallbackLabel.isHidden = false
      fallbackLabel.text = row.text
    }
    accessibilityIdentifier = "today-table-block-\(row.id)"
  }

  static func measureHeight(for row: TodayNodeRow, availableWidth: CGFloat) -> CGFloat {
    if let table = TodayTableDataSource.table(for: row) {
      let metrics = TodayTableLayout.compute(table: table)
      return max(TodayTableLayout.minRowHeight, ceil(metrics.totalHeight))
    }
    let width = max(60, availableWidth - 20)
    let rect = (row.text as NSString).boundingRect(
      with: CGSize(width: width, height: .greatestFiniteMagnitude),
      options: [.usesLineFragmentOrigin, .usesFontLeading],
      attributes: [.font: TodayTableLayout.bodyFont()],
      context: nil
    )
    return max(TodayTableLayout.minRowHeight, ceil(rect.height) + 16)
  }
}

/// CoreGraphics-drawn read-only table canvas keeping cell scroll at 120Hz with zero nested UILabel churn.
@MainActor
private final class TodayTableGridCanvasView: UIView {
  private var table: TodayTableData?
  private var metrics: TodayTableLayout.Metrics?
  private var displayWidth: CGFloat = 0

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    isOpaque = false
    contentMode = .redraw
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(table: TodayTableData, metrics: TodayTableLayout.Metrics, displayWidth: CGFloat) {
    self.table = table
    self.metrics = metrics
    self.displayWidth = displayWidth
    setNeedsDisplay()
  }

  override func draw(_ rect: CGRect) {
    guard let table, let metrics, let ctx = UIGraphicsGetCurrentContext(), !metrics.columnWidths.isEmpty else {
      return
    }
    let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
    let hairline = 1.0 / scale

    // Distribute extra slack into the last column only when table is narrower than available width.
    var colWidths = metrics.columnWidths
    if displayWidth > metrics.totalWidth, !colWidths.isEmpty {
      colWidths[colWidths.count - 1] += (displayWidth - metrics.totalWidth)
    }

    // Header background fill.
    let headerRect = CGRect(x: 0, y: 0, width: bounds.width, height: metrics.headerHeight)
    TodayPalette.cardFill.resolvedColor(with: traitCollection).setFill()
    ctx.fill(headerRect)

    let hFont = TodayTableLayout.headerFont()
    let bFont = TodayTableLayout.bodyFont()
    let textColor = TodayPalette.label.resolvedColor(with: traitCollection)
    let separatorColor = TodayPalette.separator.resolvedColor(with: traitCollection)

    func drawRowCells(_ cells: [String], y: CGFloat, height: CGFloat, font: UIFont) {
      var x: CGFloat = 0
      for (col, width) in colWidths.enumerated() {
        let value = col < cells.count ? cells[col] : ""
        let align: NSTextAlignment
        switch (col < table.alignments.count ? table.alignments[col] : nil) {
        case .center: align = .center
        case .right: align = .right
        case .left, .none: align = .left
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = align
        paragraph.lineBreakMode = .byWordWrapping
        let insetRect = CGRect(
          x: x + TodayTableLayout.cellHorizontalPadding,
          y: y + TodayTableLayout.cellVerticalPadding,
          width: max(1, width - TodayTableLayout.cellHorizontalPadding * 2),
          height: max(1, height - TodayTableLayout.cellVerticalPadding * 2)
        )
        (value as NSString).draw(
          with: insetRect,
          options: [.usesLineFragmentOrigin, .usesFontLeading],
          attributes: [
            .font: font,
            .foregroundColor: textColor,
            .paragraphStyle: paragraph,
          ],
          context: nil
        )
        x += width
      }
    }

    drawRowCells(table.headers, y: 0, height: metrics.headerHeight, font: hFont)

    var y = metrics.headerHeight
    for (rowIdx, row) in table.rows.enumerated() {
      let rowHeight = metrics.rowHeights[rowIdx]
      ctx.setFillColor(separatorColor.cgColor)
      ctx.fill(CGRect(x: 0, y: y - hairline * 0.5, width: bounds.width, height: hairline))
      drawRowCells(row, y: y, height: rowHeight, font: bFont)
      y += rowHeight
    }

    // Vertical column dividers.
    ctx.setFillColor(separatorColor.cgColor)
    var x: CGFloat = 0
    for col in 0..<(colWidths.count - 1) {
      x += colWidths[col]
      ctx.fill(CGRect(x: x - hairline * 0.5, y: 0, width: hairline, height: bounds.height))
    }
  }
}
