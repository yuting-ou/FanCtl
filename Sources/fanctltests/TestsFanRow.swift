import Foundation
import AppKit
import FanCtlAppCore

// 风扇行转速主值的横向预算（用户反馈："转速显示不全，直接是个 5，然后点点点点点"）。
//
// 这是一条执行级布局门：用 AppKit 量 SwiftUI 同款字体的真实字宽，再把 FanRow
// 的横向预算按 `FanRowLayout` 算一遍。常量对了但视图没接线同样会翻车，所以下半段
// 再用源码静态门钉住接线（沿用 TestsCore 的 R47/R51 做法）。
func testFanRowRpmWidthBudget() {
    group("风扇行转速列宽度预算")

    // 与 FanRow 完全同款：17pt semibold、rounded design、等宽数字。
    func rpmFont() -> NSFont {
        var f = NSFont.monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        if let d = f.fontDescriptor.withDesign(.rounded) {
            f = NSFont(descriptor: d, size: 17) ?? f
        }
        return f
    }
    func width(_ s: String, _ f: NSFont) -> Double {
        Double(NSAttributedString(string: s, attributes: [.font: f]).size().width)
    }

    let nameFont = NSFont.preferredFont(forTextStyle: .callout)
    let unitFont = NSFont.preferredFont(forTextStyle: .caption2)
    let pctFont = NSFont.monospacedDigitSystemFont(ofSize: unitFont.pointSize, weight: .medium)

    // 实测锚点：字体度量漂移时门要红，而不是悄悄放宽预算。
    let w4 = width("9,999", rpmFont())
    let w5 = width(FanRowLayout.rpmNumberWorstText, rpmFont())
    expectClose(w4, 49.39, 0.6, "4 位数 + 千分位实测宽度（字体变了要重算预算）")
    expectClose(w5, 60.49, 0.6, "5 位数最坏值实测宽度（StatusDefense.rpm 上界 20000）")

    // 1) 保留列必须能承载 4 位数原字号，以及 5 位数按缩放下限缩小后的宽度。
    expect(FanRowLayout.rpmNumberMinWidth >= w4,
           "4 位数不缩放即可完整放进保留列（\(FanRowLayout.rpmNumberMinWidth) ≥ \(w4)）")
    expect(FanRowLayout.rpmNumberMinWidth >= w5 * FanRowLayout.rpmNumberScaleFloor,
           "5 位数缩到下限仍能完整放进保留列（\(FanRowLayout.rpmNumberMinWidth) ≥ \(w5 * FanRowLayout.rpmNumberScaleFloor)）")

    // 2) 整行预算：图标 + 两段行距 + 文本行 + 偏移胶囊 ≤ 卡片可用宽度。
    let nameMax = ["左风扇", "右风扇", "风扇 1", "风扇 2"]
        .map { width($0, nameFont) }.max() ?? 0
    let unitW = width(FanRowLayout.unitText, unitFont)
    let pctW = max(FanRowLayout.pctSlotWidth, width("100%", pctFont))
    let textRow = nameMax + FanRowLayout.rpmNumberMinWidth + unitW + pctW
        + FanRowLayout.textSpacing * 4          // name/数字/RPM/百分比 之间的 4 个间距
    let rowDemand = FanRowLayout.spinnerSide + FanRowLayout.rowSpacing * 2
        + textRow + FanRowLayout.offsetChipMaxWidth
    expect(rowDemand <= FanRowLayout.rowWidth,
           "行预算 \(rowDemand) ≤ 卡片可用宽度 \(FanRowLayout.rowWidth)（卡片=340−2×14−2×13）")

    // 3) 数字列实际可获宽度（Spacer 让位到 0 之后）：4 位数必须原字号可见；
    //    5 位数最坏值至少要能完整落进缩放下限（低于下限才会重新截断成 "2,…"）。
    //    （数字列按 layoutPriority 优先拿宽度，名称先缩。）
    let rpmAvailable = FanRowLayout.rowWidth - (rowDemand - FanRowLayout.rpmNumberMinWidth)
    expect(rpmAvailable >= w4,
           "数字列可获宽度 \(rpmAvailable) ≥ 4 位数原字号 \(w4)（实测最大读数 5,777 不触发缩放）")
    expect(rpmAvailable >= w5 * FanRowLayout.rpmNumberScaleFloor,
           "数字列可获宽度 \(rpmAvailable) ≥ 5 位数缩到下限后的 \(w5 * FanRowLayout.rpmNumberScaleFloor)（上界 20,000 也不截断）")

    // 4) 偏移胶囊不再用长标签（旧 "偏移 +10%" 的 Menu 实测 92pt，是本次截断的杠杆）。
    //    预算上限必须等于运行时 Menu 的实测最宽值：用真 NSHostingView
    //    （snapshotPlainCards=false）量 `+20%` 的 fittingSize = 78.00pt。
    //    常量若被调低，快照就比真机宽松，量具会说谎——所以这里钉死 78。
    expectClose(FanRowLayout.offsetChipMaxWidth, 78, 0.01,
                "胶囊预算上限 = 运行时 Menu 实测最宽值 78.00pt（系统 chrome 变了要重测）")
    let chipFont = NSFont.systemFont(ofSize: 10, weight: .medium)
    let chipLabelMax = ["+20%", "-20%", "偏移"].map { width($0, chipFont) }.max() ?? 0
    // 78(实测) − 14(胶囊左右内边距) = 64 是文字可用上界——与 chrome 宽度对得上；
    // 真正的护栏是上面那条"上限 = 实测值"。
    expect(chipLabelMax + 14 <= FanRowLayout.offsetChipMaxWidth,
           "紧凑标签 \(chipLabelMax) + 胶囊内边距 14 ≤ 胶囊预算上限 \(FanRowLayout.offsetChipMaxWidth)")

    // MARK: - 接线静态门（常量正确但视图没引用，同样判红）

    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func source(_ rel: String) -> String? {
        guard let s = try? String(contentsOfFile: root.appendingPathComponent(rel).path,
                                  encoding: .utf8) else {
            expect(false, "静态门读不到 \(rel)（源码缺席必须判红，不得空转）")
            return nil
        }
        return s
    }
    // 去注释 + 去空白：换行/缩进写法绕不过去（R51 的教训）。
    func flat(_ s: String) -> String {
        s.split(separator: "\n").map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\t", with: "")
    }

    guard let gauge = source("Sources/FanCtlApp/GaugeViews.swift"),
          let panel = source("Sources/FanCtlApp/PanelView.swift"),
          let cards = source("Sources/FanCtlApp/PanelCards.swift") else { return }
    let g = flat(gauge)

    guard let rowStart = g.range(of: "structFanRow:View"),
          let rowEnd = g.range(of: "letfanSpinnerSide", range: rowStart.upperBound..<g.endIndex) else {
        expect(false, "GaugeViews 里找不到 FanRow 切片（改名要连门一起改，不得空转）")
        return
    }
    let row = String(g[rowStart.lowerBound..<rowEnd.lowerBound])

    expect(row.contains("HStack(spacing:FanRowLayout.rowSpacing)"),
           "行距走 FanRowLayout.rowSpacing（预算与视图同一个真值）")
    expect(row.contains("HStack(alignment:.firstTextBaseline,spacing:FanRowLayout.textSpacing)"),
           "文本行距走 FanRowLayout.textSpacing")

    guard let rpmStart = row.range(of: "Text(\"\\(Int(fan.actualRPM))\")"),
          let rpmEnd = row.range(of: "Text(FanRowLayout.unitText)", range: rpmStart.upperBound..<row.endIndex) else {
        expect(false, "找不到转速主值 Text（锚点失配即红）")
        return
    }
    let rpmBlock = String(row[rpmStart.lowerBound..<rpmEnd.lowerBound])
    expect(rpmBlock.contains("minimumScaleFactor(FanRowLayout.rpmNumberScaleFloor)"),
           "转速主值声明缩放下限")
    expect(rpmBlock.contains("frame(minWidth:FanRowLayout.rpmNumberMinWidth"),
           "转速主值保留最小列宽（改为固定 frame(width:) 即红）")
    expect(rpmBlock.contains("layoutPriority(1)"),
           "转速主值拥有最高布局优先级，不许被 Spacer/名称挤掉")
    expect(!rpmBlock.contains("frame(width:"),
           "转速主值不得再用固定 frame(width:)（本次截断的原始写法）")

    expectEqual(row.components(separatedBy: "FanRowLayout.offsetChipLabel(offset:offset)").count - 1, 2,
                "偏移胶囊（快照 + 运行时两条分支）都用紧凑标签")
    expect(!row.contains("偏移\\(Int(offset))%"),
           "旧的长标签 \"偏移 +N%\" 不得复活（Menu 实测 92pt）")
    expect(row.contains("frame(minWidth:FanRowLayout.offsetChipMaxWidth"),
           "快照胶囊按运行时的宽度上限占位，量具不得比真机宽松")

    expect(g.contains("letfanSpinnerSide:CGFloat=CGFloat(FanRowLayout.spinnerSide)"),
           "图标边长与预算共用 FanRowLayout.spinnerSide")
    // 预算公式里的面板几何必须和真实视图一致。
    let p = flat(panel)
    expect(p.contains("Color.clear.frame(width:340,height:908)"),
           "面板占位窗口宽度 340 与 FanRowLayout.panelWidth 一致")
    expect(p.contains(".frame(width:340,height:908,alignment:.top)"),
           "面板内容宽度 340 与 FanRowLayout.panelWidth 一致")
    expect(p.contains(".padding(14)"), "面板外边距 14 与 FanRowLayout.panelPadding 一致")
    expectEqual(flat(cards).components(separatedBy: ".padding(13)").count - 1, 2,
                "卡片内边距 13 与 FanRowLayout.cardPadding 一致（两处卡片样式同值）")
}
