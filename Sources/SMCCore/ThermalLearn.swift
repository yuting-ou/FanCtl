import Foundation

// MARK: - 热经验学习（纯本地数据驱动，落盘持久化）
//
// daemon 长期记录稳态下的 (温度, 实际输出) 对，学会"这台机器稳住每个温度
// 需要多大风量"。用途（全部服务于 AI 模式）：
//   - 起步/空闲夺回时的种子：直接从经验出发，不再从硬编码公式爬坡
//   - 升温前馈：温度抬头时把风扇一步拉到已学水平（"直接提升转速"），PD 再细调
//
// 采样纪律（由 daemon 把关）：只记温度平稳拍（变化 <0.35°/拍）且决策来自
// 基础模式（curve/ai/manual/battery）的样本——静音封顶/SSD 托底/兜底覆盖的拍
// 输出不反映该温度的真实热物理，记进去会污染经验。

public struct ThermalLearn: Equatable {
    public static let minSamples = 3        // 桶内样本数达标才采信
    /// 4.0 B3 查表采信域带宽（°C）：单侧外推超出此距离返回 nil。
    /// 双侧插值不受此限（两个锚点夹逼下的插值语义自洽）
    public static let lookupBandWidth: Double = 10.0
    private static let emaAlpha = 0.15      // EMA 系数：新样本权重（旧经验缓慢演化）
    private static let earlyAvgCount = 5    // 前 N 个样本算术平均，之后切换到 EMA
    private static let staleDays: Double = 14  // 超过 14 天未更新的桶视为过时
    // v3.4.5（3B）：高温单调化下限——查询温度 ≥75° 时查表结果与更低温度采信桶取 max。
    // 与 sanitize 的分工：sanitize 管 <75° 的低温高输出污染，单调化管 ≥75° 的高温低输出非单调。
    static let monotonicFloorTemp = 75.0

    public private(set) var outputByBucket: [Double]   // 每 2°C 桶学到的稳态输出
    public private(set) var samplesByBucket: [Int]     // 每桶样本数
    public private(set) var lastUpdatedByBucket: [Date] // 每桶最后更新时间（时间衰减用）
    // 同一温度在电池/外接电源、轻载/重载下所需风量不同。场景桶样本足够时优先使用，
    // 不足时回退到历史全局经验，兼顾隔离性与冷启动可用性。
    private var scenarioBuckets: [String: ScenarioBuckets]
    // v2.9 功耗分档滞回状态：PSTR ±2W 噪声会让稳态功耗在 15/35W 边界附近的机器
    // 逐拍翻转场景桶（采样被分流到两个半饥饿的桶、前馈随瞬时读数跳桶）。
    // 相邻档位切换需越过边界 ±2W 才生效；短暂丢读数（nil）不重置滞回。
    private var lastPowerBand: String? = nil

    private struct ScenarioBuckets: Codable, Equatable {
        var output: [Double]
        var samples: [Int]
        var updated: [Date]

        init() {
            output = [Double](repeating: 0, count: TempHistogram.bucketCount)
            samples = [Int](repeating: 0, count: TempHistogram.bucketCount)
            updated = [Date](repeating: .distantPast, count: TempHistogram.bucketCount)
        }

        var isValid: Bool {
            output.count == TempHistogram.bucketCount && samples.count == TempHistogram.bucketCount
                && updated.count == TempHistogram.bucketCount
        }
    }

    public init() {
        outputByBucket = [Double](repeating: 0, count: TempHistogram.bucketCount)
        samplesByBucket = [Int](repeating: 0, count: TempHistogram.bucketCount)
        lastUpdatedByBucket = [Date](repeating: .distantPast, count: TempHistogram.bucketCount)
        scenarioBuckets = [:]
    }

    public mutating func record(temp: Double, percent: Double, now: Date = Date()) {
        let b = TempHistogram.bucketIndex(for: temp)
        // 防御 NaN/Inf：min(max(NaN, 0), 100) 在 Swift 中因 NaN 比较返回 false 而得到 0，
        // 但显式检查更清晰且不依赖隐式行为；理论上游调用方（controller.shape）已钳位，
        // 但学习数据污染后果严重（影响后续 AI 前馈），值得双重防御
        let p = percent.isFinite ? min(max(percent, 0), 100) : 0
        // 早期平均：前 5 个样本算术平均（降低首样本异常值的影响，加速收敛）
        // 之后切换到 EMA（机器老化/环境变化的缓慢适应靠这里）
        if samplesByBucket[b] < Self.earlyAvgCount {
            outputByBucket[b] = (outputByBucket[b] * Double(samplesByBucket[b]) + p) / Double(samplesByBucket[b] + 1)
        } else {
            outputByBucket[b] += Self.emaAlpha * (p - outputByBucket[b])
        }
        samplesByBucket[b] += 1
        lastUpdatedByBucket[b] = now
    }

    /// 按供电状态与功耗档记录经验；同时保留全局样本，以便新场景在样本不足时自然回退。
    /// now 走注入时钟（P7 单一来源），引擎传 hooks.now()，测试可注入 FakeClock。
    public mutating func record(temp: Double, percent: Double, onBattery: Bool,
                                powerWatts: Double?, now: Date = Date()) {
        record(temp: temp, percent: percent, now: now)
        let key = currentScenarioKey(onBattery: onBattery, powerWatts: powerWatts)
        var buckets = scenarioBuckets[key] ?? ScenarioBuckets()
        let b = TempHistogram.bucketIndex(for: temp)
        let p = percent.isFinite ? min(max(percent, 0), 100) : 0
        if buckets.samples[b] < Self.earlyAvgCount {
            buckets.output[b] = (buckets.output[b] * Double(buckets.samples[b]) + p) / Double(buckets.samples[b] + 1)
        } else {
            buckets.output[b] += Self.emaAlpha * (p - buckets.output[b])
        }
        buckets.samples[b] += 1
        buckets.updated[b] = now
        scenarioBuckets[key] = buckets
    }

    // 温度 temp 处学到的稳态输出；数据不足返回 nil（调用方退回公式种子）。
    // 本桶样本够 → 直接用；否则取左右最近有数据的桶线性插值；只有一侧用该侧。
    // 插值比例用实际温度 temp 在 [tLo, tHi] 之间的位置计算（而非桶索引 b 的位置），
    // 因为 temp 可能在桶 b 内的任意位置（桶宽 2°C），用桶索引会引入最多 1°C 对应的
    // 插值偏差（在 4°C 区间上约 0.25 的 t 偏差，输出差可达 10%）。
    public func percent(for temp: Double) -> Double? {
        percent(for: temp, output: outputByBucket, samples: samplesByBucket)
    }

    /// v3.6（方向二·数据裁判）：单调包络健康度——高温段最大"包络值 − 原始 EMA 值"。
    /// >0 表示该桶的原始学习值仍低于更低温桶（3B 查表层在兜底修正），旧非单调数据
    /// 尚未被新样本洗净；→0 表示学习图已自愈。观察协议见 EVOLUTION.md（2-3 周收敛，
    /// 不收敛则做一次性数据修正——学习数据修正，不碰控制律）。
    /// 只统计 ≥monotonicFloorTemp 且有采信样本的桶；无数据返回 nil（App/fanprobe 隐藏）。
    public func envelopeGap() -> Double? {
        var worst: Double? = nil
        for b in 0..<outputByBucket.count where
            TempHistogram.midTemp(of: b) >= Self.monotonicFloorTemp && samplesByBucket[b] >= Self.minSamples {
            var lowerMax: Double = 0
            var hasLower = false
            for i in 0..<b where samplesByBucket[i] >= Self.minSamples {
                lowerMax = max(lowerMax, outputByBucket[i])
                hasLower = true
            }
            if hasLower {
                let gap = max(0, lowerMax - outputByBucket[b])
                worst = max(worst ?? 0, gap)
            }
        }
        return worst
    }

    /// 场景经验优先；一个场景尚未积累到采信样本数时回退为跨场景全局经验。
    /// R100：读路径在功耗分档边界 ±bandBlendWidth 内对相邻两档**线性混合**——
    /// 硬切档会让前馈地板在边界上跳变（真机实测：ac-medium 67°C=24% ↔
    /// ac-heavy 67°C=93%，功耗在 35W 附近抖动时前馈在 24%↔93% 之间反复翻转）。
    /// 记录路径仍用硬档 + 滞回（防样本被分流到两个半饥饿的桶），读路径连续化。
    public mutating func percent(for temp: Double, onBattery: Bool, powerWatts: Double?) -> Double? {
        let key = currentScenarioKey(onBattery: onBattery, powerWatts: powerWatts)   // 保持滞回状态跟踪
        return blendedPercent(for: temp, scenarioPrefix: onBattery ? "battery" : "ac",
                              powerWatts: powerWatts)
    }

    /// 边界混合后的查表值（纯函数，不碰滞回状态）。
    /// R100 续：**场景桶无数据时返回 nil，不回退全局桶**——全局桶是跨功耗档的混合
    /// （真机实测 71°C 全局=82.4% 来自重载样本，而轻载场景物理需求≈0%），
    /// 把它喂给当前档位等于把别的负载的需求当成自己的。nil 让引擎回退**功耗感知的
    /// 热模型**（`feedPct = max(learnedPct, modelPct)` 的 modelPct 支），再退曲线/公式种子。
    private func blendedPercent(for temp: Double, scenarioPrefix: String,
                                powerWatts: Double?) -> Double? {
        guard let pw = powerWatts, pw.isFinite, pw >= 0 else {
            // 无功耗读数：查 "unknown" 场景桶（记录路径同样落在这只桶）；无数据即 nil
            guard let buckets = scenarioBuckets["\(scenarioPrefix)-unknown"] else { return nil }
            return percent(for: temp, output: buckets.output, samples: buckets.samples)
        }
        var acc = 0.0, wsum = 0.0
        for (band, w) in Self.bandWeights(for: pw) {
            guard let buckets = scenarioBuckets["\(scenarioPrefix)-\(band)"],
                  let v = percent(for: temp, output: buckets.output, samples: buckets.samples)
            else { continue }
            acc += v * w; wsum += w
        }
        return wsum > 0 ? acc / wsum : nil
    }

    /// 读路径的连续档位权重（权重和恒为 1）。边界 ±bandBlendWidth 内相邻两档线性混合，
    /// 带外为纯档。边界值与 powerBand 同源（15/35W），避免两处各写各的常量。
    public static func bandWeights(for power: Double) -> [(band: String, weight: Double)] {
        for (edge, lower, upper) in bandEdges {
            let lo = edge - bandBlendWidth, hi = edge + bandBlendWidth
            if power > lo && power < hi {
                let w = (power - lo) / (hi - lo)
                return [(lower, 1 - w), (upper, w)]
            }
        }
        if power < bandEdges[0].edge { return [(bandEdges[0].lower, 1)] }
        if power < bandEdges[1].edge { return [(bandEdges[1].lower, 1)] }
        return [(bandEdges[1].upper, 1)]
    }

    /// 只读场景查表（影子测量/诊断专用）：与 mutating 版同源选桶（同一份
    /// powerBand 滞回函数），但**不更新** lastPowerBand。
    /// 为什么必须单独开一个：影子采样承诺零控制副作用，而同一拍里已经有一次
    /// mutating 查询（learnedNow）更新了滞回状态；若这里再走一次 mutating 版，
    /// 虽然同功耗下通常幂等，但它把"测量"变成了"参与控制状态演化"。
    public func percentReadOnly(for temp: Double, onBattery: Bool, powerWatts: Double?) -> Double? {
        blendedPercent(for: temp, scenarioPrefix: onBattery ? "battery" : "ac",
                       powerWatts: powerWatts)
    }

    private func percent(for temp: Double, output: [Double], samples: [Int]) -> Double? {
        let b = TempHistogram.bucketIndex(for: temp)
        var result: Double?
        if samples[b] >= Self.minSamples {
            result = output[b]
        } else {
            var lo = b - 1
            var hi = b + 1
            while lo >= 0 && samples[lo] < Self.minSamples { lo -= 1 }
            while hi < output.count && samples[hi] < Self.minSamples { hi += 1 }
            switch (lo >= 0, hi < output.count) {
            case (true, true):
                let tLo = TempHistogram.midTemp(of: lo)
                let tHi = TempHistogram.midTemp(of: hi)
                // tHi > tLo 恒成立（不同桶中值不同），无需除零保护
                let t = (temp - tLo) / (tHi - tLo)
                result = output[lo] + t * (output[hi] - output[lo])
            case (true, false):
                // 4.0 B3 采信域：单侧外推的最近采信桶超出带宽 → nil（退回曲线/公式种子）。
                // 把低温平衡平推到高温 = 欠冷却方向的错误播种（族扫描 env28/R1.3/τ25/A28
                // 实测过冲 +1.7°）。对齐 ThermalModel 采信域先例（v2.7）。
                if temp - TempHistogram.midTemp(of: lo) > Self.lookupBandWidth { result = nil }
                else { result = output[lo] }
            case (false, true):
                // 对称防御：上方单侧外推（温度低于全部数据）同样出带即 nil——
                // 学习值语义是"该温度的稳态需求"，低温端照搬高温平衡同理不成立
                if TempHistogram.midTemp(of: hi) - temp > Self.lookupBandWidth { result = nil }
                else { result = output[hi] }
            default: result = nil
            }
        }
        // R27（L3-F3）：查表单调化不限 ≥75°——真机 learnMap 曾出现 69°=96.6% >
        // 73°=84.3%（均 trusted），先验「风量需求随温度不下降」在全温域成立；
        // 只向上取 max（P5：欠冷代价大于过冷）。sanitize 仍负责写入侧低温污染。
        // envelopeGap() 统计口径保持 ≥monotonicFloorTemp（观察协议不因本改动改写历史）。
        if let r = result {
            var envelope = r
            var i = b - 1
            while i >= 0 {
                if samples[i] >= Self.minSamples { envelope = max(envelope, output[i]) }
                i -= 1
            }
            result = envelope
        }
        // v3.6.3：读出侧钳位——record 双钳 [0,100]，但垃圾解码的持久化文件可携带
        // 越界 output；先验外泄会绕过调用方 min(80) 前馈帽（夺回种子直接吃满）
        // R23（P3）：钳位对 NaN 无效（Swift max/min 对 NaN 比较恒 false 原样穿透，
        // 实测 min(max(NaN,0),100)=NaN）——非有限值按"无包络"处理而非透传
        if let r = result {
            result = r.isFinite ? min(max(r, 0), 100) : nil
        }
        return result
    }

    // MARK: 功耗分档（15/35W 边界带 2W 滞回，纯函数便于测试）

    private static let bandNames = ["light", "medium", "heavy"]
    /// R100：分档边界（与 powerBand 的 15/35W 同源）+ 读路径混合带宽。
    /// 带宽取 4W：覆盖 PSTR ±2W 噪声的两倍，使"噪声抖动"不再跨越纯档区。
    static let bandEdges: [(edge: Double, lower: String, upper: String)] =
        [(15, "light", "medium"), (35, "medium", "heavy")]
    public static let bandBlendWidth: Double = 4.0

    /// 功耗 → 分档。previous 为上一拍档位：相邻档位切换需越过边界 ±2W 才生效
    /// （PSTR ±2W 噪声在边界附近的机器否则会逐拍翻转场景桶）；
    /// 跨档跳变（light↔heavy）必然远离边界，直接采纳；previous nil（冷启动）无滞回。
    public static func powerBand(for power: Double, previous: String?) -> String {
        let candidate: String
        if power < 15 {
            candidate = "light"
        } else if power < 35 {
            candidate = "medium"
        } else {
            candidate = "heavy"
        }
        guard let prev = previous, prev != candidate,
              let prevIdx = bandNames.firstIndex(of: prev),
              let candIdx = bandNames.firstIndex(of: candidate) else {
            return candidate
        }
        guard abs(prevIdx - candIdx) == 1 else { return candidate }
        let boundary: Double = min(prevIdx, candIdx) == 0 ? 15 : 35
        if abs(power - boundary) <= 2 { return prev }
        return candidate
    }

    // 场景键（带滞回状态更新；record 与 lookup 共用同一份档位跟踪）
    private mutating func currentScenarioKey(onBattery: Bool, powerWatts: Double?) -> String {
        let band: String
        if let pw = powerWatts, pw.isFinite, pw >= 0 {
            band = Self.powerBand(for: pw, previous: lastPowerBand)
            lastPowerBand = band
        } else {
            band = "unknown"   // 短暂丢读数不更新/不重置滞回状态
        }
        return "\(onBattery ? "battery" : "ac")-\(band)"
    }

    /// 测试辅助：手动设置某桶的最后更新时间（验证时间衰减用）
    public mutating func setLastUpdated(bucket: Int, date: Date) {
        guard bucket >= 0 && bucket < lastUpdatedByBucket.count else { return }
        lastUpdatedByBucket[bucket] = date
    }

    public var sampleTotal: Int { samplesByBucket.reduce(0, +) }

    /// 采信桶快照结构（v3.7 学习地图 / 冻结曲线共用）
    public struct LearnedPoint: Codable, Equatable, Identifiable {
        public var temp: Double      // 桶中值温度 °C（同时是图表 Identifiable 的 id）
        public var percent: Double   // 学习输出（单调包络修正后，实际生效值）
        public var samples: Int      // 置信度（桶内累计样本数）
        public var id: Double { temp }
        public init(temp: Double, percent: Double, samples: Int) {
            self.temp = temp; self.percent = percent; self.samples = samples
        }
    }

    /// v3.7（P1 冻结曲线）：把采信桶快照转成 5 点用户曲线（CurvePoint 数组）。
    /// 语义：AI 稳态经验的快照——不含 PD 微调/前馈/压不住检测，冻结后表现可能
    /// 与 AI 有差异（文案必须写"快照"，不承诺效果）。
    /// 边界锚点从 baseCurve 继承（用户已接受的曲线两端语义），内部点按温度升序
    /// 从采信桶采样（≥5 桶均匀采 3 个中间点；<5 桶全取）；输出钳 [0,100]；
    /// 相邻点间隔 <1.5° 时丢弃后者（曲线编辑器最小间距约束）。
    /// baseCurve 少于 2 点或 points 少于 2 个采信桶 → nil（调用方禁用按钮）。
    public static func freezeCurve(from points: [LearnedPoint],
                                   baseCurve: [CurvePoint]) -> [CurvePoint]? {
        let trusted = points.filter { $0.samples >= minSamples && $0.percent.isFinite }
        guard trusted.count >= 2 else { return nil }
        let sortedBase = baseCurve.sorted { $0.temp < $1.temp }
        guard let lowAnchor = sortedBase.first, let highAnchor = sortedBase.last,
              highAnchor.temp > lowAnchor.temp else { return nil }

        // 内部点：温度升序、钳到锚点区间内
        var inner = trusted
            .map { CurvePoint(temp: max(lowAnchor.temp, min(highAnchor.temp, $0.temp)),
                              percent: max(0, min(100, $0.percent))) }
            .sorted { $0.temp < $1.temp }
        // 均匀采 ≤3 个内部点
        if inner.count > 3 {
            let step = Double(inner.count - 1) / 3.0
            inner = (0...3).map { i in inner[min(inner.count - 1, Int((Double(i) * step).rounded()))] }
        }
        // 最小间距过滤（丢弃与前一保留点 <1.5° 的点），含锚点在内统一处理
        let all = [lowAnchor] + inner + [highAnchor]
        var result: [CurvePoint] = []
        for p in all {
            if let last = result.last, p.temp - last.temp < 1.5 { continue }
            result.append(p)
        }
        // 过滤后若不足 2 点（极端拥挤），回退两端锚点
        if result.count < 2 {
            result = [lowAnchor, highAnchor]
        }
        // 曲线编辑器域约束 [46, 90]（与 CurveOptimizer.shape 一致）+ 0.5° 步进
        return result.map { CurvePoint(temp: max(46, min(90, ($0.temp * 2).rounded() / 2)),
                                       percent: max(0, min(100, $0.percent))) }
    }

    /// v3.7（P3 学习地图 / P1 冻结曲线）：全部采信桶的快照，按温度升序。
    /// R100 续：包络口径与 `percent(for:)` **完全同源**（全温域单调，不只 ≥75°C）——
    /// 修复前两者在 <75°C 段不一致，展示值 ≠ 控制器真正在用的数。
    /// 纯函数，无副作用；空表返回 []。
    public func learnedPoints() -> [LearnedPoint] {
        Self.points(output: outputByBucket, samples: samplesByBucket)
    }

    /// R100 续：当前生效场景的采信桶快照（学习地图/冻结曲线用）。
    /// 修复前 learnMap 取**全局桶**（跨功耗档混合：实测 67°C 全局=90.73% 而
    /// ac-medium 同温 24.17%），而控制器用的是场景桶——用户看到的不是控制器在用的数，
    /// 「冻结曲线」也会把混合值固化成用户曲线。场景无采信桶时返回 []（App 显示
    /// 「样本不足」），**不回退全局**：显示一个控制器没用过的数比不显示更糟。
    public func learnedPoints(onBattery: Bool, powerWatts: Double?) -> [LearnedPoint] {
        let prefix = onBattery ? "battery" : "ac"
        guard let pw = powerWatts, pw.isFinite, pw >= 0 else {
            guard let b = scenarioBuckets["\(prefix)-unknown"] else { return [] }
            return Self.points(output: b.output, samples: b.samples)
        }
        // 主导档（权重最高者）；混合带内取权重高的一侧，避免两张图来回跳
        let dominant = Self.bandWeights(for: pw).max(by: { $0.weight < $1.weight })?.band
        guard let band = dominant, let b = scenarioBuckets["\(prefix)-\(band)"] else { return [] }
        return Self.points(output: b.output, samples: b.samples)
    }

    /// 采信桶 → 快照点（单调包络与 `percent(for:)` 同源：全温域向更高温度取 max）。
    private static func points(output: [Double], samples: [Int]) -> [LearnedPoint] {
        var points: [LearnedPoint] = []
        for b in 0..<samples.count where samples[b] >= minSamples {
            var effective = output[b]
            var i = b - 1
            while i >= 0 {
                if samples[i] >= minSamples { effective = max(effective, output[i]) }
                i -= 1
            }
            let p = effective.isFinite ? min(max(effective, 0), 100) : 0
            points.append(LearnedPoint(temp: TempHistogram.midTemp(of: b), percent: p, samples: samples[b]))
        }
        return points
    }

    // 已"学会"的温度桶数（样本达到采信阈值）——UI"已学 N 个温度点"展示此值；
    // sampleTotal 是样本总数（一个桶可攒几百条），不适合当"温度点"展示
    public var learnedBucketCount: Int {
        samplesByBucket.filter { $0 >= Self.minSamples }.count
    }

    /// 时间衰减：超过 staleDays 天未更新的桶，样本数减半。
    /// 物理依据：散热硅脂老化、环境温度变化、风扇积灰等因素会使"稳态需求"缓慢漂移。
    /// 长期未访问的温度桶（如夏天过后到冬天，不再触发 85°C 桶）保留旧数据无意义——
    /// 下次访问时环境已变，旧数据可能不准。样本减半让 EMA 更快适应新环境，
    /// 同时不完全清除（保留大致趋势作为起点）。
    /// 衰减后若样本数 < minSamples，percent(for:) 会退回插值或 nil，自然降级。
    /// v8：场景桶同样衰减——旧场景经验（含手动污染/旧 target 数据）此前永不衰减，
    /// 只要样本 ≥3 就优先于全局经验，持续带偏 AI 前馈。
    public mutating func decayStaleBuckets(now: Date = Date()) -> Int {
        var decayed = decay(global: &outputByBucket, samples: &samplesByBucket,
                            updated: &lastUpdatedByBucket, now: now)
        for (key, var buckets) in scenarioBuckets {
            guard buckets.isValid else { continue }
            decayed += decay(global: &buckets.output, samples: &buckets.samples,
                             updated: &buckets.updated, now: now)
            scenarioBuckets[key] = buckets
        }
        return decayed
    }

    private func decay(global output: inout [Double], samples: inout [Int],
                       updated: inout [Date], now: Date) -> Int {
        var decayed = 0
        let staleInterval = Self.staleDays * 86400
        for b in 0..<samples.count {
            guard samples[b] > 0 else { continue }
            if now.timeIntervalSince(updated[b]) > staleInterval {
                samples[b] /= 2
                if samples[b] < Self.minSamples {
                    output[b] = 0
                    // v3.6.1 修复：与 sanitize 双清语义对齐——原实现清 output 留 samples，
                    // 复学首样本走早期平均 (0×n+p)/(n+1)，被"幽灵 0"拉低 ~2/3，
                    // 且 samples 已达 minSamples 直接采信伪低值，系统性欠冷
                    samples[b] = 0
                }
                updated[b] = now   // v3.6.1：衰减即"已处理"，每 14 天窗口只衰减一次（重启不重复减半）
                decayed += 1
            }
        }
        return decayed
    }

    /// 清洗可疑的污染桶：低温桶但学到异常高输出。
    /// 污染来源：
    ///   1. 历史手动模式散热测试（已从采样白名单移除 .manual，但旧数据仍在）
    ///   2. shapedBase 限速过渡态被误学为稳态需求（已改为记录 baseTarget，但旧数据仍在）
    ///   3. aiTargetTemp 变化后旧数据失效（v2.9 起目标变化不再清表——静态映射与目标无关）
    /// 物理判据（基于 Apple Silicon 热设计，隐含 25°C 室温假设）：
    ///   <60°C：闲置温度，不需要 >30% 风量
    ///   <70°C：轻度负载，不需要 >50% 风量
    ///   <75°C：中度负载，不需要 >80% 风量
    /// v2.9：阈值随环境修正（slack = envOff × 4，上限 +32）——热带/夏季重载下
    /// 65°/55% 是合法物理，旧判据会在每次启动时把它清零重学，学习永远无法稳定。
    /// 修正后仍能抓住真污染（如 60°/100%：修正后阈值 62 也远够不着 100）。
    /// v8：场景桶同样清洗（此前只清洗全局桶）。
    public mutating func sanitizeCorruptedBuckets(envTemp: Double? = nil) -> Int {
        let slack: Double
        if let env = envTemp, env.isFinite {
            slack = max(0, FanPipeline.envOffset(envTemp: env, enabled: true)) * 4
        } else {
            slack = 0
        }
        var cleaned = sanitize(global: &outputByBucket, samples: &samplesByBucket, slack: slack)
        for (key, var buckets) in scenarioBuckets {
            guard buckets.isValid else { continue }
            cleaned += sanitize(global: &buckets.output, samples: &buckets.samples, slack: slack)
            scenarioBuckets[key] = buckets
        }
        return cleaned
    }

    private func sanitize(global output: inout [Double], samples: inout [Int], slack: Double) -> Int {
        var cleaned = 0
        for b in 0..<output.count {
            let temp = TempHistogram.midTemp(of: b)
            guard samples[b] >= Self.minSamples else { continue }
            let maxAllowed: Double
            if temp < 60 {
                maxAllowed = 30 + slack
            } else if temp < 70 {
                maxAllowed = 50 + slack
            } else if temp < 75 {
                // <75 桶 slack 减半：满 slack 下阈值可达 100，危急区间真污染全漏
                maxAllowed = 80 + slack * 0.5
            } else {
                continue
            }
            if output[b] > maxAllowed {
                output[b] = 0
                samples[b] = 0
                cleaned += 1
            }
        }
        return cleaned
    }
}

// MARK: - Codable（向后兼容：旧版本无 lastUpdatedByBucket 字段）

extension ThermalLearn: Codable {
    private enum CodingKeys: String, CodingKey {
        case outputByBucket, samplesByBucket, lastUpdatedByBucket, scenarioBuckets
        case lastPowerBand
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        outputByBucket = try c.decode([Double].self, forKey: .outputByBucket)
        samplesByBucket = try c.decode([Int].self, forKey: .samplesByBucket)
        // 向后兼容：旧版本没有 lastUpdatedByBucket 字段
        // 用 .distantPast 让 decayStaleBuckets 在下次启动时衰减旧数据
        if let dates = try c.decodeIfPresent([Date].self, forKey: .lastUpdatedByBucket),
           dates.count == TempHistogram.bucketCount {
            lastUpdatedByBucket = dates
        } else {
            lastUpdatedByBucket = [Date](repeating: .distantPast, count: TempHistogram.bucketCount)
        }
        // 防御：数组长度不一致时重置
        if outputByBucket.count != TempHistogram.bucketCount || samplesByBucket.count != TempHistogram.bucketCount {
            self = ThermalLearn()
            return
        }
        scenarioBuckets = (try c.decodeIfPresent([String: ScenarioBuckets].self, forKey: .scenarioBuckets) ?? [:])
            .filter { $0.value.isValid }
        lastPowerBand = try c.decodeIfPresent(String.self, forKey: .lastPowerBand)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(outputByBucket, forKey: .outputByBucket)
        try c.encode(samplesByBucket, forKey: .samplesByBucket)
        try c.encode(lastUpdatedByBucket, forKey: .lastUpdatedByBucket)
        try c.encode(scenarioBuckets, forKey: .scenarioBuckets)
        try c.encodeIfPresent(lastPowerBand, forKey: .lastPowerBand)
    }
}

// MARK: - 持久化（与 config/status 同目录，卸载随目录一并清理）

extension ConfigStore {
    /// v3.6.1：解码失败可观测协议——备份坏文件 + NSLog（与 loadConfig 同模式）。
    /// 此前 `try?` 静默吞掉，数周学习数据损坏后无提示清零，用户无从察觉。
    /// v3.6.2：备份保留最近 5 个——损坏+重启循环下时间戳备份无限累积（F7）
    /// `readOnly: true` 供 fanprobe 使用：解码口径完全一致，但损坏时**不落任何副作用**。
    /// support 目录是 root:admin 775 且无 sticky 位，登录用户跑一次诊断工具若能写
    /// `.corrupted` 备份，就能顺带轮转删除 root 写的旧备份——"只读快照"就变成写工具了。
    static func loadCorruptionAware<T: Decodable>(_ type: T.Type, from url: URL,
                                                  name: String, decoder: JSONDecoder = JSONDecoder(),
                                                  readOnly: Bool = false) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        do {
            return try decoder.decode(type, from: data)
        } catch {
            if !readOnly { backupCorrupted(data, name: name, error: error) }
            return nil
        }
    }

    /// R35 抽出（loadCorruptionAware 与 history 逐日抢救共用）：备份坏文件 +
    /// 保留最近 5 个 + NSLog。毫秒精度：秒级时间戳在同秒内多次损坏时互相覆盖（测试也会因此不稳定）
    static func backupCorrupted(_ data: Data, name: String, error: Error) {
        let backupPath = FanCtlPaths.supportDir
            .appendingPathComponent("\(name).corrupted.\(Int(Date().timeIntervalSince1970 * 1000)).json")
        // R28 P1：与 loadConfig 同源——备份写不得跟随组可写目录里的符号链接
        FanCtlPaths.writeNewFileExclusive(data, to: backupPath)
        // 只保留同前缀最新 5 个备份（文件名含 epoch 秒，字典序=时间序）
        let prefix = "\(name).corrupted."
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: FanCtlPaths.supportDir.path) {
            let olds = entries.filter { $0.hasPrefix(prefix) }.sorted().dropLast(5)
            for old in olds {
                try? FileManager.default.removeItem(at: FanCtlPaths.supportDir.appendingPathComponent(old))
            }
        }
        NSLog("fanctld: \(name) 损坏，已备份到 \(backupPath.path)（\(error.localizedDescription)）")
    }

    public static func loadLearn(readOnly: Bool = false) -> ThermalLearn? {
        loadCorruptionAware(ThermalLearn.self, from: FanCtlPaths.learnFile, name: "learn",
                            readOnly: readOnly)
    }

    @discardableResult
    public static func saveLearn(_ learn: ThermalLearn) -> Bool {
        guard let data = try? JSONEncoder().encode(learn) else { return false }
        do {
            try data.write(to: FanCtlPaths.learnFile, options: .atomic)
            return true
        } catch { return false }
    }

    public static func loadAIMetrics(readOnly: Bool = false) -> AIControlMetrics? {
        loadCorruptionAware(AIControlMetrics.self, from: FanCtlPaths.aiMetricsFile, name: "ai-metrics",
                            readOnly: readOnly)?
            .sanitized()   // R23 打磨（F1 同族）：合法 JSON 的超大有限值不被解码器拒，视图 Int() 前须钳位
    }

    @discardableResult
    public static func saveAIMetrics(_ metrics: AIControlMetrics) -> Bool {
        guard let data = try? JSONEncoder().encode(metrics) else { return false }
        do {
            try data.write(to: FanCtlPaths.aiMetricsFile, options: .atomic)
            return true
        } catch { return false }
    }

    /// 4.0.1（4.1-A1）：dt 账本独立读写（损坏备份协议与 learn/ai-metrics 同源）。
    /// 不迁移旧 ai-metrics.json 里的账本字段：4.1-A3 修订后的裁决口径需要
    /// slopeWeightedSum（legacy 数据没有），且原始比值口径已被证伪（选择偏差）——
    /// 自 4.0.1 起重新起算，受控时长门槛按新账本计（EVOLUTION R17 记账）。
    public static func loadDTLedger(readOnly: Bool = false) -> DTLedgerState? {
        loadCorruptionAware(DTLedgerState.self, from: FanCtlPaths.dtLedgerFile, name: "dt-ledger",
                            readOnly: readOnly)
    }

    @discardableResult
    public static func saveDTLedger(_ ledger: DTLedgerState) -> Bool {
        guard let data = try? JSONEncoder().encode(ledger) else { return false }
        do {
            try data.write(to: FanCtlPaths.dtLedgerFile, options: .atomic)
            return true
        } catch { return false }
    }

    /// 第一性原理 Phase 1：影子前馈账本（损坏备份协议与 learn/ai-metrics/dt-ledger 同源）。
    public static func loadShadowFF(readOnly: Bool = false) -> ShadowFFLedger? {
        loadCorruptionAware(ShadowFFLedger.self, from: FanCtlPaths.shadowFFFile, name: "shadow-ff",
                            readOnly: readOnly)
    }

    @discardableResult
    public static func saveShadowFF(_ ledger: ShadowFFLedger) -> Bool {
        guard let data = try? JSONEncoder().encode(ledger) else { return false }
        do {
            try data.write(to: FanCtlPaths.shadowFFFile, options: .atomic)
            return true
        } catch { return false }
    }
}
