// GaugeViews —— 温度卡/风扇行/迷你趋势线。
import SwiftUI
import SMCCore
import FanCtlAppCore

struct SparkLine: View {
    // 自绘 Path，可在 ImageRenderer 离屏渲染（R89 拆分时此句从 PanelView 尾部的
    // 孤儿注释归还到它描述的类型上）
    let values: [Double]
    let color: Color
    // 可选的 x 位置分数（0~1，与 values 等长）：事件驱动采样下拍间隔不均，
    // 按时间戳映射 x 才不失真；nil = 均匀分布（旧行为）
    var xFractions: [Double]? = nil

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            if values.count >= 2 {
                let lo = values.min() ?? 0
                let hi = values.max() ?? 1
                let realSpan = hi - lo
                let span = max(realSpan, 1)
                let uniformStep = w / CGFloat(values.count - 1)
                let pts = values.enumerated().map { i, v -> CGPoint in
                    // 温度基本平稳时（波动 < 1.5°C）居中绘制，
                    // 否则等比归一化会把平线钉在底部，误导为“温度降到最低”
                    let norm = realSpan < 1.5 ? 0.5 : CGFloat((v - lo) / span)
                    let x: CGFloat
                    if let f = xFractions, i < f.count, f.count == values.count {
                        x = CGFloat(min(max(f[i], 0), 1)) * w
                    } else {
                        x = CGFloat(i) * uniformStep
                    }
                    return CGPoint(x: x, y: h - norm * (h - 3) - 1.5)
                }
                ZStack {
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: h))
                        p.addLine(to: pts[0])
                        for pt in pts.dropFirst() { p.addLine(to: pt) }
                        p.addLine(to: CGPoint(x: w, y: h))
                        p.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [color.opacity(0.28), color.opacity(0.02)],
                                         startPoint: .top, endPoint: .bottom))
                    Path { p in
                        p.move(to: pts[0])
                        for pt in pts.dropFirst() { p.addLine(to: pt) }
                    }
                    .stroke(color.gradient,
                            style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                    // 最新读数光点：带柔和光晕，强化“实时”观感
                    if let last = pts.last {
                        Circle()
                            .fill(color)
                            .frame(width: 5, height: 5)
                            .shadow(color: color.opacity(0.7), radius: 3)
                            .position(last)
                    }
                }
            } else {
                Capsule()
                    .fill(color.opacity(0.2))
                    .frame(height: 2)
                    .frame(maxHeight: .infinity, alignment: .center)
            }
        }
    }
}

struct TempGaugeCard: View {
    let label: String
    let symbol: String
    let temp: Double
    let history: [Double]
    var subTemp: Double? = nil  // 副值（如 CPU 核心平均），与主值差异>1° 时显示

    private var color: Color { MonitorStyle.color(temp) }   // 与监控 tab 同一温度色彩（凉绿/温橙/烫红），避免同温不同色
    private var statusText: String {
        switch temp {
        case ..<68: return "正常"
        case ..<83: return "温热"
        default: return "偏高"
        }
    }
    // 副值 chip 的实测高（快照标定：10pt 圆体行高 + 上下各 2pt）。
    private static let subTempSlotHeight: CGFloat = 17
    // 副值显示条件：有值且与主值差异>1°（差异太小显示无意义）
    private var showSubTemp: Bool {
        guard let s = subTemp, s > 1, temp > 1, abs(temp - s) > 1 else { return false }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.caption)
                    .foregroundStyle(color.gradient)
                Text(label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                // 状态胶囊：一眼看出凉/热，色彩与温度区间一致
                if temp > 1 {
                    Text(statusText)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(color)
                        .padding(.horizontal, panelChipHInset)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(color.opacity(0.15)))
                        .id(statusText)
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                        // R52 审查回稿：卡级 `.animation(value: temp)` 撤掉后这颗胶囊的 transition
                        // 就没了武装方（退化成"静态出现"，是观感退化）。改钉在**状态档位**上——
                        // 它只在凉/温/热换档时才变，不是每拍抖动的量，观感回来而每拍成本不回来。
                        .animation(.smooth(duration: 0.3), value: statusText)
                }
            }
            // 主温度独占一行，保持视觉冲击力
            // spacing 取负是给度数符号做字距。本卡 ° 是独立 Text（数字要渐变、环要降透明度，
            // 不能合成一串），串与串之间没有字体 kern，实测间隙随末位数字的字宽余白浮动：
            // spacing 1 时 0 结尾 4.0pt、1/4 结尾 9.5pt（"81 °" 那种松散感）；收到 -2 是
            // 1.0~6.5pt，与 AI 卡单串 "64°" 实测的 2.5pt 同一档；-6 会让 0 结尾压上笔画。
            HStack(alignment: .firstTextBaseline, spacing: -2) {
                Text(temp > 1 ? "\(Int(temp))" : "--")
                    .font(.system(size: 32, weight: .semibold, design: .rounded))
                    .foregroundStyle(color.gradient)
                    .monospacedDigit()
                    // R52：主温度不再挂数字转场/卡级每拍补间。--tickbench 拆开归因后重判：
                    // "补间只在显示值真变时才演"的前提不成立——`.animation(value: temp)` 的键是
                    // 原始 Double，每拍都武装事务，而面板任一处武装 = **整面重栅格**
                    // （只抖温度 810ms/拍 vs 什么都不抖 9ms/拍）。辉光保留（那是静态观感，不参与每拍）。
                    // 柔和辉光：让主温度数字从玻璃卡中"浮起"，强化视觉主从
                    .shadow(color: color.opacity(0.35), radius: 4, y: 1)
                Text("°")
                    .font(.system(size: 22, weight: .medium, design: .rounded))
                    .foregroundStyle(color.opacity(0.6))
                    // 度数符号要"挂"在数字上方，不是坐在基线上：本卡 ° 是独立 Text 与
                    // 32pt 数字共基线，实测环心只到字高的 0.51（读起来像分隔圆点）；
                    // AI 卡那处 "64°" 是单串排版，环心在字高 0.74。抬 5pt 让两处一致。
                    .baselineOffset(5)
            }
            // 副值：Apple 风 chip 标签，紧贴主温度下方，主从层级清晰
            // 小圆点 + "核心均温 X°"，用 capsule 背景与主温度形成视觉分隔
            if showSubTemp, let s = subTemp {
                HStack(spacing: 4) {
                    Circle()
                        .fill(color.opacity(0.5))
                        .frame(width: 4, height: 4)
                    Text("核心均温 \(Int(s))°")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .padding(.horizontal, panelChipHInset)
                .padding(.vertical, 2)
                .background(Capsule().fill(.quaternary.opacity(0.5)))
                .contentTransition(.opacity)
                .transition(.opacity.combined(with: .scale(scale: 0.9)).combined(with: .move(edge: .top)))
            } else {
                // GPU 没有"核心均温"这类真实副指标（不伪造数据、不为对称而编），但槽位照留。
                // 松态下 HStack 会把两卡拉到等高（=较宽的 CPU 卡），Spacer 一吸收看不出差别；
                // 但面板被挤压/拉伸时（警示态、lens 态、daemon 挂）Spacer 只能压到 0，
                // 少一行固定内容的 GPU 卡最小高就矮一截——快照实测顶边错开 12pt、高差 25pt
                // （warn 态 CPU 156..463 / GPU 181..438px）。留同高槽位后两卡同为 156..463。
                Color.clear.frame(height: Self.subTempSlotHeight)
            }
            // 把 sparkline 锚到卡底：两卡副值槽位等高后，Spacer 只剩"把折线压到卡底"这一职，
            // 左右折线基线对齐；两卡高度差那条靠上面的槽位保证。
            Spacer(minLength: 0)
            SparkLine(values: history, color: color)
                .frame(height: 26)
                .frame(maxWidth: .infinity)
                .animation(.smooth(duration: 0.4), value: color)
        }
        .cardStyle()
        // R52 审查回稿：副值 chip（"核心均温"）的出现/消失原本靠卡级 `.animation(value: temp)`
        // 武装。改钉在 `showSubTemp`（差异是否 >1°）上——换档才动，不随每拍温度抖。
        .animation(.smooth(duration: 0.3), value: showSubTemp)
    }
}

struct FanRow: View {
    let fan: FanState
    let name: String
    var offset: Double = 0        // 该风扇的独立偏移（%），0 = 无偏移
    var onOffsetChange: ((Double) -> Void)? = nil   // 用户调整偏移（nil = 不显示偏移控件）

    // 转速在 [min, max] 区间的占比，驱动能量条与百分比
    private var loadFraction: CGFloat {
        let span = max(fan.maxRPM - fan.minRPM, 1)
        return CGFloat(min(max((fan.actualRPM - fan.minRPM) / span, 0), 1))
    }

    var body: some View {
        HStack(spacing: FanRowLayout.rowSpacing) {
            // R47：尺寸只有一个来源（FanSpinner 自己定）。原先这里还套了一层
            // .frame(width: 22)，与内部写死的 24×24 相互矛盾——两条尺寸主张并存时
            // 渲染边长取决于父级提案，就是"图标看着看着自己变小"的来源之一。
            FanSpinner(rpm: fan.actualRPM, tint: .blue)

            VStack(spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: FanRowLayout.textSpacing) {
                    Text(name)
                        .font(.callout)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    // 偏移胶囊非零时会把这一行撑到极限：Spacer 必须先让位，
                    // 否则 SwiftUI 会把缺额摊到最宽的文字上（实测就是转速列）。
                    Spacer(minLength: 0)
                    Text("\(Int(fan.actualRPM))")
                        .font(.system(size: 17, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        // R47：去掉 numericText 数字转场（每 1–3s 就换一次值，转场的
                        // 缩放/滚动被看成"自己缩小"，且高频下字形位图会长）。等宽数字
                        // 已保证布局不抖，直接换值即可。
                        //
                        // 转速是主值：保留最小列宽 + 缩放下限 + 最高布局优先级。
                        // 任何情况下都不允许压缩到"单个字符 + 省略号"。
                        .lineLimit(1)
                        .minimumScaleFactor(FanRowLayout.rpmNumberScaleFloor)
                        .frame(minWidth: FanRowLayout.rpmNumberMinWidth, alignment: .trailing)
                        .layoutPriority(1)
                        .shadow(color: .blue.opacity(0.25), radius: 3, y: 0.5)
                    Text(FanRowLayout.unitText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                    Text("\(Int(loadFraction * 100))%")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.blue.opacity(0.85))
                        .lineLimit(1)
                        .frame(width: FanRowLayout.pctSlotWidth, alignment: .trailing)
                        // R47：同上，百分比也逐拍变——不做数字转场、不做补间
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(.secondary.opacity(0.16))
                        Capsule()
                            .fill(LinearGradient(colors: [.blue, .cyan],
                                                 startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(4, geo.size.width * loadFraction))
                            .shadow(color: .blue.opacity(0.45), radius: 2.5, y: 0.5)
                    }
                }
                .frame(height: 5)
                // R52：能量条宽度不每拍补间（同上；转速数字本身已是等宽直读）

            }
            // 独立偏移调节：双风扇散热能力不均/个体噪音差异时微调单侧
            if let onOffsetChange {
                if snapshotPlainCards {
                    // 快照：Menu 桥接 NSMenu 离屏退 🚫 → 等尺寸静态胶囊。
                    // 外层按运行时 Menu 的实测宽度上限占位（胶囊本身不拉伸），
                    // 保证快照的横向预算与真机一致，不会"快照比真机宽松"。
                    Text(FanRowLayout.offsetChipLabel(offset: offset))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(offset == 0 ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                        .lineLimit(1)
                        .padding(.horizontal, panelChipHInset).padding(.vertical, 3)
                        .background(Capsule().fill(.secondary.opacity(0.12)))
                        .frame(minWidth: FanRowLayout.offsetChipMaxWidth, alignment: .trailing)
                } else {
                Menu {
                    ForEach([-20.0, -15, -10, -5, 0, 5, 10, 15, 20], id: \.self) { off in
                        Button(off == 0 ? "无偏移" : (off > 0 ? "\(name) +\(Int(off))%" : "\(name) \(Int(off))%")) {
                            onOffsetChange(off)
                        }
                    }
                } label: {
                    Text(FanRowLayout.offsetChipLabel(offset: offset))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(offset == 0 ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                        .lineLimit(1)
                        .padding(.horizontal, panelChipHInset).padding(.vertical, 3)
                        .background(Capsule().fill(.secondary.opacity(0.12)))
                        .help("该风扇的独立转速偏移（±20%）。安全事件（92° 兜底/SSD 托底）不受偏移影响")
                }
                .menuStyle(.button)
                .fixedSize()
                }
            }
        }
    }
}

// 连续旋转的风扇图标：SF Symbol fanblades.fill 原地平滑旋转。
// v2.6.1 性能修复：TimelineView(.animation) 与 SwiftUI repeatForever 动画都会驱动
// NSHostingView 每帧 SwiftUI 渲染循环（面板打开时 App CPU 27–53%），
// 改为 NSViewRepresentable + CABasicAnimation——旋转由 Core Animation 渲染服务器
// 执行，完全绕开 SwiftUI 更新循环，零主线程成本。
// v2.6.2 视觉回归：自绘螺旋桨叶片方案被用户评为"抽象"，恢复经典风扇符号原地旋转。
// 转速变化时从 presentation layer 取当前相位作动画起点（无缝变速）；
// RPM < 50 时移除动画并半透明，表达"风扇停转"。
/// 风扇图标边长的唯一真值（调用方不得再另给 frame；TestsCore 有静态门守着）。
/// 数值收口到 FanRowLayout，横向预算测试与真实图标共用同一份常量。
let fanSpinnerSide: CGFloat = CGFloat(FanRowLayout.spinnerSide)

struct FanSpinner: View {
    let rpm: Double
    let tint: Color

    var body: some View {
        // 快照模式（ImageRenderer 离屏）不支持 NSViewRepresentable，退回静态图标。
        // 尺寸对两条分支同值：只给运行时那条套 frame，快照里的图标就按字身排布，
        // 与真机差 4pt——拿快照核对左列对齐会量到假位置。
        Group {
            if snapshotPlainCards {
                Image(systemName: "fanblades.fill")
                    .font(.title3)
                    .foregroundStyle(tint.gradient)
                    .opacity(rpm < 50 ? 0.3 : 1.0)
            } else {
                SpinnerNSView(rpm: rpm, tint: tint)
            }
        }
        .frame(width: fanSpinnerSide, height: fanSpinnerSide)
    }
}

private struct SpinnerNSView: NSViewRepresentable {
    let rpm: Double
    let tint: Color

    func makeNSView(context: Context) -> FanSpinnerView {
        let v = FanSpinnerView()
        v.setRPM(rpm, tint: NSColor(tint))
        return v
    }
    func updateNSView(_ nsView: FanSpinnerView, context: Context) {
        nsView.setRPM(rpm, tint: NSColor(tint))
    }
}

// 风扇原地旋转视图：CALayer.contents 直接承载符号图像（不用 NSImageView——
// 其 layer 渲染不可控，曾被反馈"乱旋转"），CABasicAnimation 持续旋转，渲染服务器驱动。
// 相位自维护（累计角度 + 时间结算），不依赖 presentation layer，杜绝相位跳变。
final class FanSpinnerView: NSView {
    private let iconLayer = CALayer()
    private var currentRPM: Double = -1
    private var animTint: NSColor = .systemBlue
    private var lastAngle: Double = 0        // 当前累计旋转角（弧度）
    private var lastAngleAt = Date()         // 上次结算时刻

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        iconLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        iconLayer.contentsGravity = .resizeAspect
        layer?.addSublayer(iconLayer)
        updateTint(.systemBlue)
    }
    required init?(coder: NSCoder) { fatalError("not supported") }

    override func layout() {
        super.layout()
        // R64：不再赋 frame。旋转中的层 frame 是外接框，赋 frame 会反算并腐蚀 bounds。
        iconLayer.bounds = bounds
        iconLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    // 模板符号着色（sourceAtop 保留 alpha、替换颜色）
    private func tintedImage(_ image: NSImage, color: NSColor) -> NSImage? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let tinted = NSImage(size: size)
        tinted.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: size),
                   from: .zero, operation: .sourceOver, fraction: 1.0)
        color.set()
        NSRect(origin: .zero, size: size).fill(using: .sourceAtop)
        tinted.unlockFocus()
        return tinted
    }

    private func updateTint(_ c: NSColor) {
        animTint = c
        let config = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        guard let img = NSImage(systemSymbolName: "fanblades.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(config),
              let tinted = tintedImage(img, color: c) else { return }
        iconLayer.contents = tinted.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    func setRPM(_ rpm: Double, tint: NSColor) {
        if tint != animTint { updateTint(tint) }
        // R64：同上，兜底也只写 bounds+position（幂等，且不受 transform 影响）
        iconLayer.bounds = bounds
        iconLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        // v2.6.2：初始 currentRPM=-1 时即使 rpm=0 也要进入（停转半透明才生效）
        guard abs(rpm - currentRPM) > 1 || currentRPM < 0 else { return }
        let stopped = rpm < 50
        // 先按旧转速结算到此刻的相位，再以新转速续转（无缝、无跳变）。
        // 与动画速率一致：max(rpm/1200, 0.05)（否则 RPM∈[50,60) 时结算慢于动画，
        // 长时间后换挡相位漂移可见）。
        // R23 打磨 F5：原守卫 `!stopped` 使"运行→停转"跳过结算，随后 removeAnimation
        // 让 presentation 从当前角瞬跳回从未提交的 model transform（叶片可见地"弹"一下）——
        // 停转切换也要结算相位。
        if currentRPM >= 50 {
            let elapsed = Date().timeIntervalSince(lastAngleAt)
            if elapsed > 0, elapsed < 120 {
                let turns = max(currentRPM / 1200.0, 0.05) * elapsed
                lastAngle = (lastAngle + turns * 2 * .pi).truncatingRemainder(dividingBy: 2 * .pi)
            }
        }
        currentRPM = rpm
        lastAngleAt = Date()
        iconLayer.opacity = stopped ? 0.3 : 1.0
        // model transform 对齐结算后的相位：removeAnimation 后 presentation 落回此处，无跳变
        iconLayer.transform = CATransform3DMakeRotation(lastAngle, 0, 0, 1)
        guard !stopped else {
            iconLayer.removeAnimation(forKey: "spin")
            return
        }
        // 视觉转速映射：1200 RPM → 1 圈/秒（比真实慢约 20 倍）
        let turnsPerSecond = max(rpm / 1200.0, 0.05)
        let anim = CABasicAnimation(keyPath: "transform.rotation.z")
        anim.fromValue = lastAngle
        anim.toValue = lastAngle + Double.pi * 2
        anim.duration = 1.0 / turnsPerSecond
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .linear)
        iconLayer.add(anim, forKey: "spin")
    }
}



