import Foundation

/// 风扇行（`FanRow`）的横向宽度预算。
///
/// 转速是这一行的主值。`StatusDefense.rpm` 的合法上界是 20000，即最坏显示
/// `"20,000"`（5 位数字 + 千分位）。此前数字列没有保留任何最小宽度，也没有
/// 缩放下限：偏移胶囊一旦显示 `"偏移 10%"`（Menu 实测 92pt），数字列就被
/// SwiftUI 压到 30pt，渲染成 `"4,…"`。
///
/// 这里的常量是 `fanctltests` 的实际字体度量测试的输入（用 AppKit 量
/// 17pt rounded semibold 等宽数字的真实宽度），不是装饰性注释。
public enum FanRowLayout {
    /// 面板窗口固定宽度（ContentView 的 frame）。
    public static let panelWidth: Double = 340
    /// 面板左右外边距。
    public static let panelPadding: Double = 14
    /// 玻璃卡片内边距（cardStyle 的 padding(13)）。
    public static let cardPadding: Double = 13
    /// 卡片内一行真正可排的宽度：340 − 2×14 − 2×13 = 286。
    public static var rowWidth: Double { panelWidth - 2 * panelPadding - 2 * cardPadding }

    /// 风扇图标边长（与 `fanSpinnerSide` 同值）。
    public static let spinnerSide: Double = 24
    /// 行内三段（图标 / 文本列 / 偏移胶囊）的间距。
    public static let rowSpacing: Double = 10
    /// 文本行内 name / 数字 / RPM / 百分比之间的间距。
    public static let textSpacing: Double = 4
    /// 百分比槽位（必须容纳 "100%"）。
    public static let pctSlotWidth: Double = 30
    /// 单位文本（TestsCore 的静态门也按这个字面量核对）。
    public static let unitText = "RPM"

    /// 转速数字列的最小宽度。17pt rounded semibold 等宽数字实测：
    /// "9,999"（4 位 + 千分位）49.39pt，"20,000"（5 位）60.49pt。
    /// 保留 50pt：4 位数永远按原字号完整显示；5 位数先用 `minimumScaleFactor`
    /// 等比缩到 50/60.49 = 0.826（仍高于下面的字号下限），再不行也不会截断。
    public static let rpmNumberMinWidth: Double = 50
    /// 数字的字号下限。50 ≥ 60.49 × 0.8，因此最坏的 5 位数也能落进保留列。
    public static let rpmNumberScaleFloor: Double = 0.8
    /// 最坏合法读数（`StatusDefense.rpm` 上界 20000 的本地化分组写法）。
    public static let rpmNumberWorstText = "20,000"

    /// 偏移胶囊文字。非零时不再重复"偏移"二字——长 30% 的标签正是把数字列
    /// 压成 `"4,…"` 的那根杠杆。`Δ` 是差值记号：相邻的 19% 是风量，裸 "+10%"
    /// 容易被读成"加速"，`Δ` 明确这是相对基础曲线的偏移量。
    public static func offsetChipLabel(offset: Double) -> String {
        guard offset != 0 else { return "偏移" }
        let n = Int(offset.rounded())
        return n > 0 ? "Δ+\(n)%" : "Δ\(n)%"
    }

    /// Menu 按钮 chrome 的宽度（左右内边距 + 下拉箭头等，文字之外的部分）。
    /// 由真 `NSHostingView` 实测：`Δ+20%` 的 Menu 总宽 85.00pt，同字号文字
    /// 36.17pt，差 48.83pt。它与标签文字宽度相加就是胶囊的真实占位
    /// （测试用它算最坏需求，标签一变长立刻触发余量守卫）。
    public static let offsetChipChrome: Double = 48.83

    /// 偏移胶囊的布局宽度上限（含 Menu 的 chrome）。真 `NSHostingView`
    /// （`snapshotPlainCards = false`）实测：`Δ+20%` = 85.00pt（最宽）、
    /// `Δ-20%`/`Δ+10%` = 83.00pt、`Δ-10%` = 82.00pt、`Δ-5%` = 77.00pt、
    /// `偏移` = 68.00pt。快照的静态胶囊也按这个上限占位，
    /// 否则"快照比真机宽松"，量具会说谎。
    public static let offsetChipMaxWidth: Double = 85
}
