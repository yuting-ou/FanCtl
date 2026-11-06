// 测试按模块拆分（v3.3.1）：本文件为各模块共享的 harness 与主入口。
// 断言 harness 见 main.swift，共享构造（MockSMC/FakeClock/makeEngine）见 TestsEngine.swift 头部。
import Foundation
import SMCCore

// MARK: - 决策管线 FanPipeline（守护进程同款代码，无镜像漂移）

// 标准决策环境：只改配置与温度参数，其余取常用默认
func decide(_ config: FanConfig,
            smoothed: Double = 60, raw: Double? = nil, nand: Double = 40,
            battery: Bool = false, ai: Double? = nil,
            now: Date = Date(), wasSSDGuardActive: Bool = false,
            wasSSDCriticalActive: Bool = false, wasFailsafeActive: Bool = false,
            batt: Double = 36, wasBatteryGuardActive: Bool = false,
            wasBatteryCriticalActive: Bool = false) -> FanPipeline.Decision {
    FanPipeline.decide(config: config, smoothedTemp: smoothed, rawTemp: raw ?? smoothed,
                       nandTemp: nand, onBattery: battery, aiPercent: ai, now: now,
                       wasSSDGuardActive: wasSSDGuardActive,
                       wasSSDCriticalActive: wasSSDCriticalActive,
                       wasFailsafeActive: wasFailsafeActive,
                       battTemp: batt,
                       wasBatteryGuardActive: wasBatteryGuardActive,
                       wasBatteryCriticalActive: wasBatteryCriticalActive)
}


// MARK: - v3.6.3 变异测试补洞：安全阈值边界用字面量断言
// P5/P6 变异体（兜底 >=→>、SSD 危急档 100→60）曾存活——暴露两处盲区：
// 边界整点无断言 + 期望值从实现常量反推。以下全部用字面量，锁死语义。

func testSafetyThresholdBoundaries() {
    group("安全阈值边界（字面量，防变异回潮）")
    // SSD 托底三档边界
    expectEqual(FanPipeline.ssdFloor(nandTemp: 78), 100, "SSD 78° 整点 = 危急档 100")
    expectEqual(FanPipeline.ssdFloor(nandTemp: 77.9), 60, "SSD 77.9° = 警告档 60")
    expectEqual(FanPipeline.ssdFloor(nandTemp: 69.9), nil, "SSD 69.9° 不托底")
    expectEqual(FanPipeline.ssdFloor(nandTemp: 70), 60, "SSD 70° 整点 = 警告档")
    // 高温兜底 92° 整点含（>= 语义）
    let dIn = decide(FanConfig(mode: .curve), smoothed: 80, raw: 92)
    expectEqual(dIn.targetPercent, 100, "兜底 92° 整点含")
    expectEqual(dIn.reason, .failsafe, "92° 主因 = 兜底")
    let dOut = decide(FanConfig(mode: .curve), smoothed: 80, raw: 91.9)
    expect(dOut.targetPercent != 100, "兜底 91.9° 不触发")
    // 电池危急 48° 整点 / 警告 45° 整点
    let bCrit = FanPipeline.batteryState(battTemp: 48, wasGuardActive: false, wasCriticalActive: false)
    expect(bCrit.criticalActive && bCrit.floor == 100, "电池 48° 整点 = 危急 100")
    let bWarn = FanPipeline.batteryState(battTemp: 45, wasGuardActive: false, wasCriticalActive: false)
    expect(bWarn.guardActive && !bWarn.criticalActive && bWarn.floor == 60, "电池 45° 整点 = 警告 60")
    // 释放滞回边界：激活后回落——88° 整点仍保持（>= 语义），87.9° 才释放
    let dHold = decide(FanConfig(mode: .curve), smoothed: 80, raw: 88, wasFailsafeActive: true)
    expectEqual(dHold.targetPercent, 100, "兜底释放滞回：88° 整点仍激活")
    let dRel = decide(FanConfig(mode: .curve), smoothed: 80, raw: 87.9, wasFailsafeActive: true)
    expect(dRel.targetPercent != 100, "兜底 87.9° 释放")
}

// MARK: - v2.7 电池高温托底（与 SSD 同构的安全红线）


func testPipelineCodable() {
    group("管线 Codable")
    do {
        let cfg = FanConfig(mode: .curve, preset: .balanced,
                            quietUntil: Date(timeIntervalSince1970: 1_800_000_000), quietCapPercent: 30)
        let back = try JSONDecoder().decode(FanConfig.self, from: try JSONEncoder().encode(cfg))
        expect(back.quietCapPercent == 30 && back.quietUntil != nil, "quiet 字段往返")
        let legacy = #"{"mode":"curve","manualPercent":50,"curve":[{"temp":52,"percent":0},{"temp":85,"percent":100}]}"#.data(using: .utf8)!
        let lc = try JSONDecoder().decode(FanConfig.self, from: legacy)
        expect(lc.quietUntil == nil && lc.quietCapPercent == nil, "旧 config 无 quiet 字段兼容")
        // sanitized 不影响 quiet 字段
        let future = Date().addingTimeInterval(600)
        let sanitized = FanConfig(mode: .curve, curve: [], preset: .quiet,
                                  quietUntil: future, quietCapPercent: 30).sanitized()
        expect(sanitized.quietCapPercent == 30, "sanitized 保留 quiet 字段")
        // 关键回归：config 含 Date 时编解码策略必须一致（iso8601），
        // 否则 daemon 读不出静音字段 → 静音模式静默失效。镜像 ConfigStore 的策略：
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let iso = try dec.decode(FanConfig.self, from: try enc.encode(cfg))
        expect(iso.quietUntil != nil && iso.quietCapPercent == 30, "iso8601 策略下 quiet 字段可解码")
        // 交叉：默认策略写、iso8601 读——Date 字段应解失败（证明策略不匹配会真出问题）
        let mismatchData = try JSONEncoder().encode(cfg)   // 默认=Double 时间戳
        let mismatch = try? dec.decode(FanConfig.self, from: mismatchData)  // iso8601 读
        expect(mismatch == nil || mismatch?.quietUntil == nil, "策略不匹配时 Date 无法还原（需统一策略）")
        // reason 往返 + 旧 status 兼容
        let st = DaemonStatus(cpuTemp: 70, gpuTemp: 55, mode: .curve, appliedPercent: 45,
                              fans: [], reason: .ssd)
        let stb = try dec.decode(DaemonStatus.self, from: try enc.encode(st))
        expect(stb.reason == .ssd, "reason 字段往返")
        // aiIntent 往返 + 旧版 status（无此字段）解码为 nil
        let sta = DaemonStatus(cpuTemp: 70, gpuTemp: 55, mode: .ai, appliedPercent: 45,
                               fans: [], reason: .ai, aiIntent: .rising)
        let stab = try dec.decode(DaemonStatus.self, from: try enc.encode(sta))
        expect(stab.aiIntent == .rising, "aiIntent 字段往返")
        let legacyStatus = #"{"cpuTemp":70,"gpuTemp":55,"mode":"curve","appliedPercent":45,"fans":[],"timestamp":"2026-07-31T10:00:00Z"}"#.data(using: .utf8)!
        let ls = try dec.decode(DaemonStatus.self, from: legacyStatus)
        expect(ls.reason == nil && ls.aiIntent == nil, "旧 status 无 reason/aiIntent 字段兼容")
        // v2.7: aiTargetEffective 往返 + 旧 status 兼容
        let stE = DaemonStatus(sensors: SensorReadings(cpuDie: 70, gpuDie: 55), mode: .ai,
                               appliedPercent: 40, fans: [], aiTargetEffective: 82.0)
        let stEb = try dec.decode(DaemonStatus.self, from: try enc.encode(stE))
        expectEqual(stEb.aiTargetEffective!, 82.0, "aiTargetEffective 往返")
        expect(ls.aiTargetEffective == nil, "旧 status 无 aiTargetEffective 兼容")
        // v2.7 前向兼容：旧 App 读新 daemon 写出的未知枚举 case → 该字段降级 nil，
        // 其余字段照常解码（此前整包失败，App 误判 daemon 离线，恰在过热时段）
        let futureStatus = #"{"cpuTemp":70,"gpuTemp":55,"mode":"curve","appliedPercent":45,"fans":[],"timestamp":"2026-07-31T10:00:00Z","reason":"someFutureReason","aiIntent":"alsoFuture","faultReason":"futureFault"}"#.data(using: .utf8)!
        let lsF = try dec.decode(DaemonStatus.self, from: futureStatus)
        expect(lsF.reason == nil && lsF.aiIntent == nil, "未知枚举 case 降级 nil")
        expect(lsF.faultReason == nil, "未知 faultReason case 降级 nil")
        expectEqual(lsF.appliedPercent, 45, "未知枚举 case 不影响其余字段解码")
        expectEqual(lsF.cpuTemp, 70, "未知枚举 case 不影响温度字段")
    } catch { expect(false, "管线 Codable 抛错: \(error)") }
}


// MARK: - 风扇偏移与传感器读数安全语义


// MARK: - v3.6.3 变异补洞 C2/C7：试探协议与周期重申（此前零覆盖）

func testProbeProtocolHandover() {
    group("故障试探协议：验证失败 → 交还（C2 补洞）")
    var envDirs: [URL] = []
    envDirs.append(engineTestEnv())
    ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
    let smc = makeFanSMC()
    smc.set("Tp01", 80); smc.set("PSTR", 30)
    let clock = FakeClock()
    let col = EngineCollector()
    let engine = makeEngine(smc: smc, clock: clock, collector: col)
    // 前 5 拍：风扇卡死（Ac 冻结 1200）而命令 ~4600 → 反馈失配 5 拍 → 闭环故障锁存
    for _ in 0..<5 {
        engine.beat()
        clock.advance(3)
    }
    expect(smc.lastWrite("F0Md") == 1, "故障期仍处强制模式")
    // 第 6 拍起：试探写入 → 验证期风扇继续卡死 → 验证失败 → 交还
    // 计数器 = 4：试探拍 + 3 验证拍 + 第 4 拍交还（变异体 40 会拖到 ~40 拍）
    var handoverBeat = -1
    for b in 6...14 {
        engine.beat()
        clock.advance(3)
        if smc.lastWrite("F0Md") == 0 { handoverBeat = b; break }
    }
    expect(handoverBeat > 0, "试探验证失败 → 已交还系统（得 \(handoverBeat)）")
    expect(handoverBeat <= 10, "验证窗 3 拍内完成交还（得第 \(handoverBeat) 拍）")
    for d in envDirs { try? FileManager.default.removeItem(at: d) }
    FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
}

func testReassertLoop() {
    group("周期重申防 SMC 复位（C7 补洞）")
    var envDirs: [URL] = []
    envDirs.append(engineTestEnv())
    ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
    let smc = makeFanSMC()
    smc.set("Tp01", 60); smc.set("PSTR", 30)
    let clock = FakeClock()
    let col = EngineCollector()
    let engine = makeEngine(smc: smc, clock: clock, collector: col)
    for _ in 0..<45 {
        engine.beat()
        clock.advance(3)
        // 风扇健康跟随：不跟随会累积反馈失配 → 5 拍后闭环故障交还（另一条路径），
        // 与本测试无关——本测试锁的是纯稳态下的重申节奏
        if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
    }
    // 稳态无目标变化：写入应只发生在 首拍 + 第 20/40 拍重申 = 3 次
    //（变异体 2000 → 只有首拍 1 次，SMC 复位后无人纠正）
    let tgWrites = smc.writes.filter { $0.key == "F0Tg" }.count
    expectEqual(tgWrites, 3, "45 拍 3 次 F0Tg 写入（首拍+20/40 重申，得 \(tgWrites)）")
    for d in envDirs { try? FileManager.default.removeItem(at: d) }
    FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
}

// MARK: - R99 测试债：3a 步两次跑不红变异暴露的试探/交还观测缺口

// 债③：故障在验证期内自愈后，probeVerifyLoops 必须在恢复正常写路径时复位——
// 否则残留计数让下一次故障跳过真试探、空耗拍数做"伪验证"才交还（v3.6.1 修复）。
// 场景构造（WriteHealth 一拍即解 vs 反馈 5 拍锁存的时序差）：
//   拍 1-5   写全失败（failWriteKeys）→ writeHealth 锁存；
//   拍 6     撤掉失败键 → 试探成功（日志#1）→ writeHealth 当拍即解，verifyLoops 残留 3；
//   拍 7-11  正常写分支（复位行在此执行）+ Ac 恒 1200 不跟随 → 反馈 5 拍再锁存；
//   拍 12    时钟快进 31s 过试探节流 → 复位=0 则重新试探（日志#2）；
//            未复位则残留 3>0 → 伪验证减计数，**不产生第二次试探**（变异 3a-1 形态）。
func testProbeVerifyCounterResetAfterSelfHeal() {
    group("验证期自愈后计数器复位(R99债③)")
    var envDirs: [URL] = []
    envDirs.append(engineTestEnv())
    ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
    let smc = makeFanSMC(); smc.set("Tp01", 80); smc.set("PSTR", 30)
    let clock = FakeClock()
    let col = EngineCollector()
    let engine = makeEngine(smc: smc, clock: clock, collector: col)
    func probeLogs() -> Int { col.logs.filter { $0.contains("故障试探写入成功") }.count }

    // 拍 1-5：写全失败 → writeHealth 5 拍锁存（反馈无命令可跟，不参与）
    smc.failWriteKeys = ["F0Tg"]
    for _ in 0..<5 { engine.beat(); clock.advance(3) }
    // 撤键后跑拍至首次试探成功（试探以 controlBlocked 为前提 = 锁存的行为证据）→
    // writeHealth 一拍即解（自愈发生在验证期起点，残 3 拍计数）
    smc.failWriteKeys = []
    var guard1 = 0
    while probeLogs() < 1 && guard1 < 8 { engine.beat(); clock.advance(3); guard1 += 1 }
    expectEqual(probeLogs(), 1, "前提：写故障锁存后第一次试探成功（\(guard1) 拍内）")
    // 随后 5 拍：正常写分支（复位行在此执行）；Ac 恒 1200 vs 命令 ~4600 → 反馈失配再锁存
    for _ in 0..<5 { engine.beat(); clock.advance(3) }
    // 快进过 30s 试探节流后跑拍至再试探：复位则 verifyLoops=0 → 真试探（日志#2）；
    // 未复位则残留 3>0 → 伪验证减计数，**不产生第二次试探**（变异 3a-1 形态）
    clock.advance(31)
    var guard2 = 0
    while probeLogs() < 2 && guard2 < 8 { engine.beat(); clock.advance(3); guard2 += 1 }
    expectEqual(probeLogs(), 2, "自愈复位后再次故障须重新试探（未复位则残留计数伪验证，无此日志）")
    for d in envDirs { try? FileManager.default.removeItem(at: d) }
    FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
}

// 债④：闭环故障交还系统后，status 的 appliedPercent(s) 必须清零——
// "已交还 EC 调度"与"appliedPercent=90% 在调速"自相矛盾（防虚假值注释的落盘面）。
// 现有试探协议测试只断言 F0Md/拍数，无落盘值断言（变异 3a-2 形态因此跑不红）。
func testHandbackZeroesAppliedPercent() {
    group("交还后 appliedPercent 归零(R99债④)")
    var envDirs: [URL] = []
    envDirs.append(engineTestEnv())
    ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
    let smc = makeFanSMC(); smc.set("Tp01", 80); smc.set("PSTR", 30)
    let clock = FakeClock()
    let col = EngineCollector()
    let engine = makeEngine(smc: smc, clock: clock, collector: col)
    // 风扇卡死（Ac 冻结 1200）→ 反馈失配锁存 → 试探 → 验证期继续卡死 → 交还
    var handedBack = false
    for _ in 0..<20 {
        engine.beat(); clock.advance(3)
        if smc.lastWrite("F0Md") == 0 { handedBack = true; break }
    }
    expect(handedBack, "前提：验证失败已交还系统")
    let st = ConfigStore.loadStatus()
    expect(st?.appliedPercent == 0,
           "交还后 appliedPercent 归零（得 \(st?.appliedPercent ?? -1)，交还清零丢失则显示成形值）")
    expect(st?.appliedPercents == nil,
           "交还后 appliedPercents 为 nil（非空数组=谎称仍在逐扇调速）")
    for d in envDirs { try? FileManager.default.removeItem(at: d) }
    FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
}
