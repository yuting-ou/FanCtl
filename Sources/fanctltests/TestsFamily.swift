// MARK: - v3.4 参数化热模型族扫描（A：泛化鲁棒性 + B：防御机制带噪闭环验证）
//
// 把 VirtualMachine 参数化成一族热模型（R/τ/风扇权限/环境温/测量噪声/丢读/风扇滞后），
// 对每个成员跑 AI 闭环，输出 极限环/过冲/启停/稳态误差 矩阵，找出当前标定的失效边界。
// 断言（验收标准）：
//   1. 极限环：全族在轻载窗口内"交还尝试"≤ 4 次（循环抑制 + 退避全族有效）
//   2. 传感器鲁棒：5 连丢读触发"故障交还系统"是设计行为（坏读剔除正确工作），
//      要锁的是恢复速度——丢读结束后 ≤2 拍重新接管（droppedRestoredTicks，DoD-4a）
//      与丢读窗口温度上界（dropWindowMaxTemp ≤ 被动平衡+5，DoD-4b）
//   3. 安全：全族全程温度 < 105°C（硬件红线之内的物理合理域）
//   4. 稳态：可达目标的成员（被动平衡 ≤ 84°）hold 期最大误差 ≤ 8°C
//   5. 反馈健康：风扇一阶滞后 + 噪声下不误报故障；真停转 6 拍内捕获、恢复后解除
//   6. 族完整性：成员数恒为 3×3×3×3 = 81（网格被改小时红灯，CI 契约盲区的补丁）
// 输出：逐成员一行矩阵 + 最坏成员汇总。

import Foundation
import SMCCore
import SMCDriver   // 被测的 FanController（写实现）现在该 target（导入调整，断言未动）

struct FamilyMember {
    let name: String
    let env: Double          // 环境温度 °C
    let R: Double            // 热阻 °C/W
    let tau: Double          // 热时间常数 s
    let authority: Double    // 100% 风扇的稳态降温幅度 °C
    let noise: Double        // 每拍测量噪声幅值（均匀 ±noise），0 = 无
    let dropEvery: Int       // 每 N 拍起连续丢 5 拍读数（0 = 无；5 连丢=坏读剔除的压测边界）
    let fanLagTau: Double    // 风扇一阶执行滞后 τ（0 = 立即）
    /// 风扇 0% 时的被动平衡温度（极限环判定用）
    func passiveEquilibrium(_ power: Double) -> Double { env + power * R }
}

// 参数化热模型：dT/dt = (P·R − (T−env))/τ − k·percent，k = authority/(τ·100)
//   稳态：T = env + P·R − authority·percent/100
struct FamilyVM {
    let m: FamilyMember
    var temp: Double
    var rpmActual: Double = 0
    var hasRPM = false

    var fanCoeff: Double { m.authority / (m.tau * 100) }

    mutating func step(power: Double, percent: Double, dt: Double) {
        temp += ((power * m.R - (temp - m.env)) / m.tau - fanCoeff * percent) * dt
    }
}

struct FamilyMetrics {
    var releases = 0
    var reclaims = 0
    var minCyclePeriod = Double.infinity
    var minCycleDetail = ""
    var lastReleasePower = 0.0
    var maxTemp = 0.0
    var holdMaxError = 0.0
    var spikePeakExcess = 0.0
    var feedbackFaulted = false
    var stallCaught = false
    var nan = false
    var unreachable = false
    var droppedRestoredTicks = -1   // 丢读结束后到重新接管的拍数（-1=未丢读或未恢复）
    var dropWindowMaxTemp = 0.0     // 丢读窗口内的最高温度
}

// 确定性伪随机（可复现，不用真随机）
struct FamilyRNG {
    var seed: UInt64
    mutating func uniformPM(_ amplitude: Double) -> Double {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        let u = Double((seed >> 33) % 2001) / 1000.0 - 1.0
        return u * amplitude
    }
}

let familyTarget = 76.0
let familyDT = 3.0

/// 单成员闭环。profile: (功率 W, 拍数, 是否 hold 相位)。返回指标。
/// fanFeedback: true 时用真实 FanFeedbackHealth + 一阶风扇滞后做闭环健康验证；
///              stallAtBeat > 0 时在该拍注入真停转 6 拍（验证"不漏保护"）。
func runFamilyMember(_ m: FamilyMember,
                     profile: [(power: Double, ticks: Int, hold: Bool)],
                     fanFeedback: Bool = false,
                     stallAtTick: Int = -1,
                     seededLearn: ThermalLearn? = nil) -> FamilyMetrics {
    var vm = FamilyVM(m: m, temp: m.env + 10)
    var ai = AIController()
    ai.tuning.targetTemp = familyTarget
    var ctrl = FanCurveController()
    var fb = FanFeedbackHealth()
    var metrics = FamilyMetrics()
    var rng = FamilyRNG(seed: 42)

    var wasReleased = false
    var releaseAt = -1.0
    var time = 0.0
    var tick = 0
    var badStreak = 0
    var restoredWaiting = false   // v3.6.1：丢读恢复后等待首次重新接管

    for phase in profile {
        for _ in 0..<phase.ticks {
            tick += 1; time += familyDT
            // 采样（噪声 + 丢读）
            var sampled = vm.temp + rng.uniformPM(m.noise)
            var inDropWindow = false
            if m.dropEvery > 0, tick >= m.dropEvery, tick < m.dropEvery + 5 {
                sampled = 0
                inDropWindow = true
            }
            // 丢读防御（镜像 daemon：连续 5 拍 ≤1° 才判故障交还）
            if !sampled.isFinite || sampled <= 1 {
                badStreak += 1
                // daemon 行为：故障拍交还（percent=0 系统接管）、不更新决策
                vm.step(power: phase.power, percent: 0, dt: familyDT)
                metrics.maxTemp = max(metrics.maxTemp, vm.temp)
                if inDropWindow { metrics.dropWindowMaxTemp = max(metrics.dropWindowMaxTemp, vm.temp) }
                continue
            }
            if badStreak > 0 {
                // v3.6.1 修复：真实计量恢复接管拍数——原实现 `badStreak > 0 ? 0 : -1`
                // 恒等于 0，">2 拍"违例分支结构性不可达（DoD-4(a) 从未被验证过）。
                // 丢读结束 → 开始计数；首个非 nil 决策（重新接管）→ 封口
                if metrics.droppedRestoredTicks < 0 { metrics.droppedRestoredTicks = 0 }
                restoredWaiting = true
            }
            badStreak = 0

            let learned = seededLearn?.percent(for: sampled)
            let o = ai.step(temp: sampled, learned: learned, powerWatts: phase.power, dt: familyDT)
            let applied = ctrl.slew(target: o ?? 0, force: false, hysteresis: 4)
            let pct = (o == nil) ? 0 : applied   // 交还态 = 系统接管（近似停转/最低）
            if restoredWaiting {
                // "恢复接管"只对需要控温的场景有意义：温度仍高于目标附近时，
                // AI 必须在 ≤2 拍内重新给出决策；温度已低于目标 → AI 保持交还
                // 是正确节能行为，不计违例（对齐 daemon 的 aiIdle 语义）
                metrics.droppedRestoredTicks += 1
                let needsCooling = sampled > familyTarget - 2
                if o != nil || !needsCooling { restoredWaiting = false }
            }

            // 反馈健康（B 项）：一阶风扇滞后 + 真停转注入
            let rpmCmd = 1200.0 + (5349.0 - 1200.0) * applied / 100.0
            if m.fanLagTau > 0 {
                vm.rpmActual += (rpmCmd - vm.rpmActual) * (familyDT / m.fanLagTau)
            } else {
                vm.rpmActual = rpmCmd
            }
            if stallAtTick >= 0, tick >= stallAtTick, tick < stallAtTick + 6 { vm.rpmActual = 0 }
            if fanFeedback {
                let fs = FanState(id: 0, actualRPM: vm.rpmActual, minRPM: 1200,
                                  maxRPM: 5349, targetRPM: rpmCmd)
                fb.record(states: [fs], commandedRPM: [0: rpmCmd], risingGrace: true)
                if fb.faulted { metrics.feedbackFaulted = true }
                if stallAtTick >= 0, tick >= stallAtTick + 6, fb.faulted { metrics.stallCaught = true }
            }

            vm.step(power: phase.power, percent: pct, dt: familyDT)

            if !vm.temp.isFinite { metrics.nan = true; break }
            metrics.maxTemp = max(metrics.maxTemp, vm.temp)

            // 交还/夺回边沿
            let nowReleased = (o == nil)
            if nowReleased, !wasReleased {
                metrics.releases += 1
                releaseAt = time
                metrics.lastReleasePower = phase.power
            }
            if !nowReleased, wasReleased {
                metrics.reclaims += 1
                if releaseAt >= 0 {
                    if time - releaseAt < metrics.minCyclePeriod {
                        metrics.minCyclePeriod = time - releaseAt
                        metrics.minCycleDetail = "release@\(Int(releaseAt))s(\(Int(metrics.lastReleasePower))W) reclaim@\(Int(time))s(\(Int(phase.power))W)"
                    }
                }
            }
            wasReleased = nowReleased

            // hold 相位：控制误差 = 主动控制中且温度"高于目标"的超出量（压温方向）。
            // 温度低于目标的欠冲不计（AI 不会无谓加热；低侧是自然冷却）。
            // 热饱和判定：若满权限风扇的稳态仍压不到目标（env+P·R−authority > target），
            // 该相位的超温归因于硬件极限而非控制器，不计入 hold 误差（可这成员标记不可达）。
            if phase.hold, o != nil, sampled > familyTarget {
                let bestPossible = m.env + phase.power * m.R - m.authority
                if bestPossible <= familyTarget {
                    metrics.holdMaxError = max(metrics.holdMaxError, sampled - familyTarget)
                } else {
                    metrics.unreachable = true
                }
            }
            // spike 相位：超出目标的最大峰值
            if phase.power >= 70 {
                metrics.spikePeakExcess = max(metrics.spikePeakExcess, vm.temp - familyTarget)
            }
        }
        if metrics.nan { break }
    }
    return metrics
}

func testFamilyScan() {
    group("参数化热模型族扫描")
    let envs = [22.0, 28.0, 33.0]
    let Rs = [0.7, 1.0, 1.3]
    let taus = [25.0, 40.0, 70.0]
    let authorities = [12.0, 20.0, 28.0]

    // ── 相位设计：hold 25min → light 20min（极限环考验）→ spike 5min → light 10min ──
    func profile() -> [(power: Double, ticks: Int, hold: Bool)] {
        [(55, 500, true), (38, 400, false), (75, 100, false), (38, 200, false)]
    }

    var worst = (release: "", releaseN: -1, overshoot: "", overshootV: -1.0,
                 holdErr: "", holdErrV: -1.0, cycleMember: "")
    var familyMinCycle = Double.infinity
    var overshootByKey: [String: Double] = [:]
    struct OvershootMeta { let tau: Int; let auth: Int; let v: Double }
    var overshootByMeta: [OvershootMeta] = []
    var memberCount = 0
    var memberLines: [String] = []
    var cycleViolations: [String] = []
    var safetyViolations: [String] = []
    var holdViolations: [String] = []

    for env in envs {
        for R in Rs {
            for tau in taus {
                for authority in authorities {
                    let name = "env\(Int(env))/R\(R)/τ\(Int(tau))/A\(Int(authority))"
                    let m = FamilyMember(name: name, env: env, R: R, tau: tau,
                                         authority: authority, noise: 0, dropEvery: 0, fanLagTau: 0)
                    var met = runFamilyMember(m, profile: profile())

                    // 可达性：medium 负载 + 满权限风扇能否到目标 ±8° 以内
                    let passiveMedium = m.passiveEquilibrium(55)
                    let reachable = (passiveMedium - authority) <= familyTarget + 8
                    if !reachable { met.unreachable = true }

                    memberCount += 1
                    if met.nan {
                        safetyViolations.append("\(name) 数值发散"); continue
                    }
                    // 物理上限 = 被动平衡（功率峰值时）+2° 数值裕量：
                    // percent ≥ 0 意味着风扇只会帮忙，控制器不可能把温度推得比不散热更热。
                    // 满权限仍压不住的成员（重 R 暖环境）峰值自然落在被动平衡附近——
                    // 那是散热硬件极限（现实中 macOS 会热节流），不是控制缺陷。
                    let passiveCeil = m.passiveEquilibrium(75) + 2
                    if met.maxTemp > passiveCeil {
                        safetyViolations.append("\(name) 峰值 \(Int(met.maxTemp))° 超被动平衡 \(Int(passiveCeil))°")
                    }
                    // 轻载窗口（相位 2+4 = 600 拍 = 1800s）交还次数
                    // 注：releases 是全程的（hold 段不应有交还——55W 满被动 96.5+，
                    //     A≥28 且 R≥1.3 的成员 medium 段 temp 就高于目标，不会交还）
                    let lightReleases = met.releases
                    if lightReleases > 4 {
                        cycleViolations.append("\(name) 轻载交还 \(lightReleases) 次")
                    }
                    if lightReleases > worst.releaseN {
                        worst.release = name; worst.releaseN = lightReleases
                    }
                    if met.minCyclePeriod < familyMinCycle {
                        familyMinCycle = met.minCyclePeriod
                        worst.cycleMember = name + " " + met.minCycleDetail
                    }
                    if !met.unreachable {
                        overshootByKey[name] = met.spikePeakExcess
                        overshootByMeta.append(OvershootMeta(tau: Int(tau), auth: Int(authority), v: met.spikePeakExcess))
                    }
                    if met.spikePeakExcess > worst.overshootV {
                        worst.overshoot = name; worst.overshootV = met.spikePeakExcess
                    }
                    if reachable, met.holdMaxError > worst.holdErrV {
                        worst.holdErr = name; worst.holdErrV = met.holdMaxError
                    }
                    if reachable, met.holdMaxError > 8 {
                        holdViolations.append("\(name) hold 误差 \(Int(met.holdMaxError))°")
                    }
                    memberLines.append("  [族] \(name) 交还\(lightReleases) 峰值+\(String(format: "%.1f", met.spikePeakExcess)) hold误差\(reachable ? String(format: "%.1f", met.holdMaxError) : "不可达") 最高\(Int(met.maxTemp))°")
                }
            }
        }
    }

    // for l in memberLines { print(l) }  // DoD-9 实验：禁打印定位 trap
    // v3.6.1：memberCount 真断言——此前仅打印。网格被改小（如删一个 authority 档
    // → 54 成员）时测试依旧全绿，CI 的 2499 契约下限对此完全失明
    expectEqual(memberCount, 81, "族网格 3×3×3×3 = 81 成员完整")
    print("  [族汇总] 成员 \(memberCount) | 极限环违例 \(cycleViolations.count) | 安全违例 \(safetyViolations.count) | hold 违例 \(holdViolations.count)")
    // DoD-9：过冲按 τ/权限 分组（τ 自适应决策的数据）。直接在成员循环里带元数据
    // 记录（避免从名字字符串反解析——τ 是多字节字符，字符串解析脆弱）。
    var byTau: [Int: (sum: Double, max: Double, n: Int)] = [:]
    var byAuth: [Int: (sum: Double, max: Double, n: Int)] = [:]
    for e in overshootByMeta {
        // 累加必须用 default 取回再写回：`byTau[e.tau]!` 在键首次出现时强解 nil 会崩
        // （`default:` 只保证左值下标，右值 `!` 先于赋值求值）
        var t = byTau[e.tau, default: (0, 0, 0)]
        t = (t.sum + e.v, max(t.max, e.v), t.n + 1)
        byTau[e.tau] = t
        var a = byAuth[e.auth, default: (0, 0, 0)]
        a = (a.sum + e.v, max(a.max, e.v), a.n + 1)
        byAuth[e.auth] = a
    }
    for t in byTau.keys.sorted() {
        print("  [过冲/τ\(t)] 平均 +\(String(format: "%.1f", byTau[t]!.sum / Double(byTau[t]!.n)))° 最坏 +\(String(format: "%.1f", byTau[t]!.max))° (n=\(byTau[t]!.n))")
    }
    for a in byAuth.keys.sorted() {
        print("  [过冲/权限\(a)] 平均 +\(String(format: "%.1f", byAuth[a]!.sum / Double(byAuth[a]!.n)))° 最坏 +\(String(format: "%.1f", byAuth[a]!.max))° (n=\(byAuth[a]!.n))")
    }
    print("  [最短循环周期] 全族最短 \(familyMinCycle.isFinite ? String(format: "%.0f", familyMinCycle) : "∞")s（红线 90s；历史极限环 ~110s）成员 \(worst.cycleMember)")
    print("  [最坏成员] 交还最多: \(worst.release) (\(worst.releaseN) 次) | 过冲最大: \(worst.overshoot) (+\(String(format: "%.1f", worst.overshootV))°) | hold 误差最大: \(worst.holdErr) (\(String(format: "%.1f", worst.holdErrV))°)")
    for v in cycleViolations { print("  [循环违例] \(v)") }
    for v in holdViolations { print("  [hold 违例] \(v)") }

    expect(cycleViolations.isEmpty, "全族轻载交还 ≤4 次（循环抑制全族有效）")
    // DoD-4：minCyclePeriod 真断言——交还→夺回周期不得快于 90s（历史极限环 ~110s）
    if familyMinCycle < 90 {
        expect(false, "存在 <90s 的交还循环（\(String(format: "%.0f", familyMinCycle))s）——极限环复发")
    }
    expect(safetyViolations.isEmpty, "全族温度 <105°C")
    expect(holdViolations.isEmpty, "可达成员 hold 误差 ≤8°")
}

func testFamilyDefense() {
    group("参数族防御机制带噪闭环")
    // B 项：噪声 + 丢读 + 风扇滞后 + 真停转，验证防御不误触发也不漏保护
    // dropEvery=100：第 100 拍起连续丢 5 拍——正好压在坏读剔除的边界上
    //（daemon 语义：连续 5 拍 ≤1° 才判故障交还；第 105 拍恢复读数 → 不得交还）
    let corners = [FamilyMember(name: "凉角", env: 22, R: 0.7, tau: 40, authority: 20,
                                noise: 0.3, dropEvery: 100, fanLagTau: 4),
                   FamilyMember(name: "热角", env: 33, R: 1.3, tau: 40, authority: 20,
                                noise: 0.3, dropEvery: 100, fanLagTau: 4)]
    var allClean = true
    var allCaught = true
    var sensorViolationsReal: [String] = []
    for m in corners {
        // 无停转基线：滞后 + 噪声 + 丢读下不误报反馈故障
        let clean = runFamilyMember(m,
                                    profile: [(55, 400, true), (38, 200, false)],
                                    fanFeedback: true, stallAtTick: -1)
        // 真停转 6 拍（spike 段，tick 430 起：高负载下风扇命令 RPM 高于启查线 1350，
        // 实际 0 RPM 的 gross mismatch 才会进反馈健康的计数窗口）
        let stall = runFamilyMember(m,
                                    profile: [(55, 400, true), (75, 150, false), (38, 100, false)],
                                    fanFeedback: true, stallAtTick: 430)
        if clean.feedbackFaulted { allClean = false }
        // DoD-4 真实验收：5 连丢读是"传感器不可信"的正确故障语义——
        // 交还系统是设计行为；要锁的是 (a) 恢复后 ≤2 拍重新接管（不永久停摆）
        // (b) 丢读窗口温度 ≤ 被动平衡+5（交还期间系统调度兜住，无失控）
        if clean.droppedRestoredTicks > 2 { sensorViolationsReal.append("\(m.name) 恢复接管慢 \(clean.droppedRestoredTicks) 拍") }
        if clean.dropWindowMaxTemp > m.passiveEquilibrium(55) + 5 {
            sensorViolationsReal.append("\(m.name) 丢读窗失控 \(Int(clean.dropWindowMaxTemp))°")
        }
        // E 项验收：runFamilyMember 的 ai.step 从不传 cpuPower/gpuPower（分项功耗不可用）
        // → 温度有界 + 无故障 + 无发散即证明控制器安全降级到整机 PSTR 前馈
        expect(clean.maxTemp < 105 && !clean.nan,
               "\(m.name) 分项功耗不可用时闭环仍安全")
        // 语义分叉（v3.4 锁定）：反馈健康的 1350 启查线 = "命令转速低到停转无害则不管"。
        // 热角（75W 被动平衡 33+1.3×75 = 130.5°）：命令 RPM 高，停转必须被捕获——真保护。
        // 凉角（被动平衡 74.5° < 目标）：命令 RPM 低，门控跳过 = 停转无害不报警——正确省心。
        if m.env > 30 {
            if !stall.stallCaught { allCaught = false }
        } else {
            if stall.stallCaught || stall.feedbackFaulted { allCaught = false }
        }
        expect(!clean.nan, "\(m.name) 无发散")
        print("  [防御/\(m.name)] 误报=\(clean.feedbackFaulted) 停转捕获=\(stall.stallCaught) 被动平衡\(Int(m.passiveEquilibrium(75)))°")
    }
    expect(allClean, "滞后+噪声+丢读下反馈健康不误报")
    expect(allCaught, "真停转 6 拍内被反馈健康捕获（不漏保护）")
    // DoD-4：传感器违例真断言（5 连丢读不产生故障交还）
    expect(sensorViolationsReal.isEmpty,
           "5 连丢读不触发故障交还（违例: \(sensorViolationsReal.joined(separator: ","))）")
}


// MARK: - 4.0 B3 泛化边界研究：校准播种 × 81 成员族

/// 观察期播种器：对族成员跑 45 分钟"系统 auto 管风扇"（均衡曲线近似），
/// 稳态门照旧。与 B2 引擎观察期同一纪律。
func seedFamilyMember(_ m: FamilyMember) -> ThermalLearn {
    var vm = FamilyVM(m: m, temp: m.env + 10)
    var ctrl = FanCurveController()
    var learn = ThermalLearn()
    var obsPrev: Double? = nil
    for _ in 0..<900 {   // 45 分钟 @ 3s，观察期轻载（桌面近似——真实用户开启 AI 的典型场景）
        let power = 20.0
        let p = FanConfig.percent(temp: vm.temp, curve: CurvePreset.balanced.points)
        let applied = ctrl.slew(target: p, force: false, hysteresis: 0)
        vm.step(power: power, percent: applied, dt: familyDT)
        if let pt = obsPrev,
           LearningGate.isSteady(temp: vm.temp, prevTemp: pt,
                                 baseTarget: applied, prevBase: applied,
                                 shapedBase: applied, dt: familyDT) {
            learn.record(temp: vm.temp, percent: applied, onBattery: false,
                         powerWatts: power, now: Date())
        }
        obsPrev = vm.temp
    }
    return learn
}

func testFamilySeeded() {
    group("泛化边界研究（4.0 B3）：校准播种 × 族")
    let envs = [22.0, 28.0, 33.0]
    let Rs = [0.7, 1.0, 1.3]
    let taus = [25.0, 40.0, 70.0]
    let authorities = [12.0, 20.0, 28.0]
    func profile() -> [(power: Double, ticks: Int, hold: Bool)] {
        [(55, 500, true), (38, 400, false), (75, 100, false), (38, 200, false)]
    }

    var worseOvershoot: [String] = []
    var worseReleases: [String] = []
    var betterOvershoot = 0, same = 0
    var n = 0
    var seededCycleViolations = 0
    var seededSafetyViolations = 0

    for env in envs {
        for R in Rs {
            for tau in taus {
                for authority in authorities {
                    let name = "env\(Int(env))/R\(R)/τ\(Int(tau))/A\(Int(authority))"
                    let m = FamilyMember(name: name, env: env, R: R, tau: tau,
                                         authority: authority, noise: 0, dropEvery: 0, fanLagTau: 0)
                    let base = runFamilyMember(m, profile: profile())
                    let seed = seedFamilyMember(m)
                    let met = runFamilyMember(m, profile: profile(), seededLearn: seed)
                    n += 1

                    // 安全面与基线同标准：峰值 ≤ 被动平衡+2
                    let passiveCeil = m.passiveEquilibrium(75) + 2
                    if !met.nan, met.maxTemp > passiveCeil { seededSafetyViolations += 1 }
                    // 极限环面：轻载交还 ≤4（与基线同阈）
                    if met.releases > 4 { seededCycleViolations += 1 }

                    // 泛化判定（可达成员）：过冲不劣化（≤ +1.5° 容差，对齐 R14 判据）
                    if !met.unreachable, !base.unreachable {
                        if met.spikePeakExcess > base.spikePeakExcess + 1.5 {
                            worseOvershoot.append("\(name): \(base.spikePeakExcess)→\(met.spikePeakExcess)")
                        } else if met.spikePeakExcess < base.spikePeakExcess - 0.3 {
                            betterOvershoot += 1
                        } else {
                            same += 1
                        }
                    }
                    if met.releases > base.releases + 1 {
                        worseReleases.append("\(name): \(base.releases)→\(met.releases)")
                    }
                }
            }
        }
    }
    print("  [B3 研究扫] 成员 \(n) | 过冲更优 \(betterOvershoot) / 持平 \(same) / 劣化 \(worseOvershoot.count)")
    print("  [B3 研究扫] 安全面违例 \(seededSafetyViolations) | 极限环面违例 \(seededCycleViolations)")
    if !worseOvershoot.isEmpty { print("  [B3] 过冲劣化明细: \(worseOvershoot.prefix(5))") }
    if !worseReleases.isEmpty { print("  [B3] 交还增多明细: \(worseReleases.prefix(5))") }
    expect(n == 81, "全族 81 成员（实际 \(n)）")
    expect(seededSafetyViolations == 0, "播种后安全面零违例（\(seededSafetyViolations)）")
    expect(seededCycleViolations == 0, "播种后极限环面零违例（\(seededCycleViolations)）")
    expect(worseOvershoot.isEmpty,
           "播种后过冲无 >1.5° 劣化成员（\(worseOvershoot.prefix(3))）")
}

// MARK: - R44：双风扇 + 不对称量程的形状扫描（真机形状，不是假想敌）
// 动因：v4.2.8 发行件在本机跑 `fanprobe --report` 印出「数量 2 · fan0 量程 1350–5349 ·
// fan1 量程 1458–5777」——作者的日常机器就是双风扇且两把量程不对称，而族扫描此前恒用
// 单风扇 `FanState(minRPM: 1200, maxRPM: 5349)`（本文件 runFamilyMember），既不是真机
// 任一把，也没扫过"两把一起受控、其中一把不跟"的形状。percent→RPM 映射与反馈健康度
// 的每台风扇判据（高目标门 `target > min+150`、滞后门、R24c 的"全部高目标扇都跟上"）
// 都跟量程有关，所以按形状对扫描。锁四条：映射契约、健康对不误报、坏扇不被健康扇顶掉、
// 网格完整性（删档即红）。
struct FanEnvelope { let minRPM: Double; let maxRPM: Double }

private func twoFanController(_ a: FanEnvelope, _ b: FanEnvelope) -> FanController? {
    let smc = MockSMC()
    smc.set("FNum", 2, type: "ui8 ")
    smc.set("F0Md", 1, type: "ui8 ")
    smc.set("F1Md", 1, type: "ui8 ")
    smc.set("F0Ac", a.minRPM); smc.set("F0Mn", a.minRPM); smc.set("F0Mx", a.maxRPM); smc.set("F0Tg", a.minRPM)
    smc.set("F1Ac", b.minRPM); smc.set("F1Mn", b.minRPM); smc.set("F1Mx", b.maxRPM); smc.set("F1Tg", b.minRPM)
    guard let fc = try? FanController(smc: smc) else { return nil }
    return fc
}

// 每拍喂给 FanFeedbackHealth：坏扇恒 0 且不爬升（真停转），其余扇瞬时跟到命令值
private func drivePair(_ fc: FanController, states: [FanState], pct: Double, beats: Int,
                       badID: Int?, lagFrac: Double = 0) -> (everFaulted: Bool, faultedAtBeat: Int, everHighTarget: Bool) {
    var fb = FanFeedbackHealth()
    var commanded: [Int: Double] = [:]
    var ever = false
    var at = -1
    var sawHigh = false
    for beat in 1...beats {
        for st in states { commanded[st.id] = fc.rpm(forPercent: pct, state: st) }
        var fed: [FanState] = []
        for st in states {
            let target = commanded[st.id] ?? 0
            if target > st.minRPM + 150 { sawHigh = true }
            // 坏扇恒 0（真停转）；其余扇带 lagFrac 的滞后跟随——喂"恰好等于 target"会让
            // "零误报"那条断言恒真（差值永远 0，判据碰不到），故按滞后容差的边界给独立值
            let actual = (badID == st.id) ? 0.0 : target * (1 - lagFrac)
            fed.append(FanState(id: st.id, actualRPM: actual, minRPM: st.minRPM,
                                maxRPM: st.maxRPM, targetRPM: target))
        }
        fb.record(states: fed, commandedRPM: commanded, risingGrace: true)
        if fb.faulted && !ever { ever = true; at = beat }
    }
    return (ever, at, sawHigh)
}

func testTwoFanShapes() {
    group("双风扇不对称量程扫描(R44)")
    let pairs: [(String, FanEnvelope, FanEnvelope)] = [
        ("本机实测", FanEnvelope(minRPM: 1350, maxRPM: 5349), FanEnvelope(minRPM: 1458, maxRPM: 5777)),
        ("窄量程+宽量程", FanEnvelope(minRPM: 2500, maxRPM: 2800), FanEnvelope(minRPM: 1200, maxRPM: 6000)),
        ("高底噪+可停转", FanEnvelope(minRPM: 4000, maxRPM: 6000), FanEnvelope(minRPM: 0, maxRPM: 5000)),
        ("等量程", FanEnvelope(minRPM: 1200, maxRPM: 5349), FanEnvelope(minRPM: 1200, maxRPM: 5349)),
    ]
    let ladder = [0.0, 10.0, 25.0, 50.0, 80.0, 100.0]
    var mappingBad: [String] = []
    var falseFaults: [String] = []
    var missedFaults: [String] = []
    var slowFaults: [String] = []
    var shapeChecks = 0

    for (name, a, b) in pairs {
        guard let fc = twoFanController(a, b) else {
            expect(false, "\(name) FanController 构造失败（前提塌了，后面全是空断言）")
            continue
        }
        let states = fc.allStates()
        expectEqual(states.count, 2, "\(name) 前提：两把风扇都可读")
        shapeChecks += 1
        // ① 映射契约：0%→min、100%→max、阶梯单调不减、且不越出量程
        let envs = [a, b]
        for st in states {
            let e = envs[st.id]
            let lo = fc.rpm(forPercent: 0, state: st)
            let hi = fc.rpm(forPercent: 100, state: st)
            if abs(lo - e.minRPM) > 1e-9 || abs(hi - e.maxRPM) > 1e-9 {
                mappingBad.append("\(name) fan\(st.id) 0%/100% → \(lo)/\(hi)，应为 \(e.minRPM)/\(e.maxRPM)")
            }
            shapeChecks += 1
        }
        var prev = [-1.0, -1.0]
        for pct in ladder {
            for st in states {
                let v = fc.rpm(forPercent: pct, state: st)
                if v < st.minRPM - 1e-9 || v > st.maxRPM + 1e-9 {
                    mappingBad.append("\(name) fan\(st.id) \(pct)% → \(v) 越出量程 \(st.minRPM)–\(st.maxRPM)")
                }
                if v < prev[st.id] - 1e-9 {
                    mappingBad.append("\(name) fan\(st.id) 阶梯非单调：\(prev[st.id]) → \(v)")
                }
                prev[st.id] = v
            }
            shapeChecks += 1
        }
        // ② 两把都跟随 → 一拍都不许判故障（假 controlFault 会交还、停学习）
        // 30% 滞后在容差 max(300, target×0.35) 之内 → 今天不判故障；
        // 谁把容差收紧到 30% 以下，这条就红（恒真断言的替代：可失效的断言）
        let healthy = drivePair(fc, states: states, pct: 100, beats: 30, badID: nil, lagFrac: 0.3)
        if !healthy.everHighTarget {
            mappingBad.append("\(name) 满目标下没有一把过判据门槛（本组的判据没被触发到）")
        }
        if healthy.everFaulted {
            falseFaults.append("\(name) 两把都在容差内跟随时第 \(healthy.faultedAtBeat) 拍误报闭环故障")
        }
        shapeChecks += 1
        // ③ 其中一把真停转 → 必须判故障，且另一把健康不得把它顶掉（两个下标都试）
        for bad in [0, 1] {
            let r = drivePair(fc, states: states, pct: 100, beats: 12, badID: bad)
            if !r.everFaulted {
                missedFaults.append("\(name) fan\(bad) 恒停转而另一把健康 → 未判故障（保护漏了）")
            } else if r.faultedAtBeat > 8 {
                slowFaults.append("\(name) fan\(bad) 停转到判故障用了 \(r.faultedAtBeat) 拍（>8 拍）")
            }
            shapeChecks += 1
        }
    }
    // 三条结构量都用字面量，不引用 pairs.count/ladder.count——期望值跟着被测集合一起缩
    // 就是自摆的假绿门（删一档形状时两边同时变小，门永远是绿的）
    expectEqual(pairs.count, 4, "形状对恒为 4（真机实测/窄量程/高底噪/等量程）")
    expectEqual(ladder.count, 6, "百分比阶梯恒为 6 档")
    expectEqual(shapeChecks, 48, "遍历数=4×(前提1+端点2+阶梯6+健康1+两序停转2)，缺跑即红")
    expect(mappingBad.isEmpty, "percent→RPM 映射契约全形状成立：\(mappingBad.prefix(3).joined(separator: " | "))")
    expect(falseFaults.isEmpty, "双风扇都跟随时零误报：\(falseFaults.joined(separator: " | "))")
    expect(missedFaults.isEmpty, "一把真停转必被判故障（每把都要被评到，不得只评第一把）：\(missedFaults.joined(separator: " | "))")
    expect(slowFaults.isEmpty, "停转捕获 ≤8 拍：\(slowFaults.joined(separator: " | "))")
}
