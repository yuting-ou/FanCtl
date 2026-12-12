// 测试按模块拆分（v3.3.1）：本文件为各模块共享的 harness 与主入口。
// 断言 harness 见 main.swift，共享构造（MockSMC/FakeClock/makeEngine）见 TestsEngine.swift 头部。
import Foundation
import SMCCore
import SMCDriver   // 被测的 FanController（写实现）现在该 target（导入调整，断言未动）

// MARK: - MockSMC：协议抽象下的硬件编排测试（无需物理 SMC）

// 内存键值表 + 写记录：readDouble/writeDouble 直查直记，
// read() 按 flt 小端编码真实字节，让 isFloatKey 的 doubleValue 解码链路也跑到
final class MockSMC: SMCIO {
    var values: [String: (type: String, value: Double)] = [:]
    var writes: [(key: String, value: Double)] = []
    var reads: [String] = []   // v3.4.1：读记录（缓存效果观测）
    var failWriteKeys: Set<String> = []   // R43：点名让某些键写失败

    func set(_ key: String, _ value: Double, type: String = "flt ") {
        lock.lock(); defer { lock.unlock() }
        values[key] = (type, value)
    }
    /// v3.6.1：清空全部键（模拟 allKeys 抛错/返回空的瞬时 SMC 故障等价场景）
    func resetForTesting() {
        lock.lock(); defer { lock.unlock() }
        values.removeAll()
    }
    func lastWrite(_ key: String) -> Double? { writes.last { $0.key == key }?.value }

    /// v3.4.1：按声明类型真实编码——此前恒按 Float32 编码，
    /// smcReadings 等经 read() → doubleValue 的解码路径对 sp78/fpe2/ui8 完全没被测过。
    /// 编码格式与 SMC.swift 的真实约定一致（大端整型、sp78=值×256、fpe2=值×4）。
    func read(_ key: String) throws -> SMCValue {
        lock.lock(); defer { lock.unlock() }
        guard let v = values[key] else { throw SMCError.keyNotFound(key) }
        switch v.type {
        case "sp78":
            // sp78 = 8.8 有符号定点：负温度合法（-12.25 → 0xFC E0）。
            // 教训：UInt16(负数) 直接 trap——有符号必须走 Int16.bitPattern
            let i = Int16(clamping: Int((v.value * 256).rounded()))
            let raw = UInt16(bitPattern: i)
            return SMCValue(key: key, dataType: v.type, dataSize: 2,
                            bytes: [UInt8(raw >> 8), UInt8(raw & 0xFF)])
        case "fpe2":
            let raw = UInt16(max(0, min(65535, v.value * 4)).rounded())
            return SMCValue(key: key, dataType: v.type, dataSize: 2,
                            bytes: [UInt8(raw >> 8), UInt8(raw & 0xFF)])
        case "ui8 ":
            return SMCValue(key: key, dataType: v.type, dataSize: 1,
                            bytes: [UInt8(max(0, min(255, v.value)))])
        case "ui16":
            let raw = UInt16(max(0, min(65535, v.value)))
            return SMCValue(key: key, dataType: v.type, dataSize: 2,
                            bytes: [UInt8(raw >> 8), UInt8(raw & 0xFF)])
        default:  // "flt "：小端 IEEE754（Apple Silicon 约定）
            var f = Float32(v.value)
            let bytes = withUnsafeBytes(of: &f) { Array($0) }
            return SMCValue(key: key, dataType: v.type, dataSize: 4, bytes: bytes)
        }
    }
    func readDouble(_ key: String) throws -> Double {
        lock.lock(); defer { lock.unlock() }
        reads.append(key)
        guard let v = values[key] else { throw SMCError.keyNotFound(key) }
        return v.value
    }
    func write(_ key: String, bytes: [UInt8]) throws {}
    func writeDouble(_ key: String, value: Double) throws {
        // R23 全量审查（TSan 实锤）：v3.4.5 锁纪律的漏网方法——主线程写 values 与
        // 后台重扫持锁读并发 = 同一起段错误根因的 Dictionary COW 损坏，补齐锁。
        lock.lock(); defer { lock.unlock() }
        // R43：让指定键的写入抛错（真实 SMC 对不存在的键就是失败），
        // 否则"交还写失败"这类 catch 分支在 mock 下结构性不可达（假覆盖）
        if failWriteKeys.contains(key) { throw SMCError.keyNotFound(key) }
        writes.append((key, value))
        values[key]?.value = value
    }
    func keyExists(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return values[key] != nil
    }
    // v3.4.5：NSLock 保护——rescanAllSensors 周期重扫在后台队列遍历 allKeys()，
    // 与主线程 set() 写 values 的并发会崩（Dictionary 值语义 COW 损坏，段错误根因之一）
    private let lock = NSLock()
    func allKeys() throws -> [String] {
        lock.lock(); defer { lock.unlock() }
        return Array(values.keys)
    }
}


func testFanControllerMock() {
    group("风扇控制(mock)")
    // Apple Silicon 风格（F0Md 存在）：先切手动模式再写目标，钳位到 [min,max]
    do {
        let smc = MockSMC()
        smc.set("FNum", 2, type: "ui8 ")
        for i in 0...1 {
            smc.set("F\(i)Md", 0, type: "ui8 ")
            smc.set("F\(i)Ac", 1500)
            smc.set("F\(i)Mn", 1200)
            smc.set("F\(i)Mx", 5000)
            smc.set("F\(i)Tg", 1500)
        }
        let fc = try! FanController(smc: smc)
        expectEqual(fc.fanCount, 2, "风扇数量")
        try! fc.setForcedRPM(fan: 0, rpm: 3000)
        expectEqual(smc.lastWrite("F0Md"), 1, "AS 风格先切手动模式")
        expectEqual(smc.lastWrite("F0Tg"), 3000, "写入目标转速")
        try! fc.setForcedRPM(fan: 0, rpm: 9999)
        expectEqual(smc.lastWrite("F0Tg"), 5000, "超上限钳到 maxRPM")
        try! fc.setForcedRPM(fan: 1, rpm: 100)
        expectEqual(smc.lastWrite("F1Tg"), 1200, "低于下限钳到 minRPM")
        try! fc.restoreAuto(fan: 0)
        expectEqual(smc.lastWrite("F0Md"), 0, "恢复自动=模式 0")
        let st = try! fc.state(of: 0)
        expectClose(fc.rpm(forPercent: 50, state: st), 3100, 1e-9, "50%=(min+max)/2")
        expectClose(fc.rpm(forPercent: 150, state: st), 5000, 1e-9, "百分比钳到 100")
    }
    // R23（P2-1）：固件 flt 键可读出 NaN——NaN 进 FanState 会让 saveStatus/saveStats
    // 每拍编码抛错静默停摆（观测面全瞎、history 停止归档）。按"严格读取"设计：非有限=
    // 读失败抛错，allStates 跳过该风扇，健康风扇不受累。
    do {
        let smc = MockSMC()
        smc.set("FNum", 2, type: "ui8 ")
        for i in 0...1 {
            smc.set("F\(i)Md", 0, type: "ui8 ")
            smc.set("F\(i)Ac", i == 0 ? .nan : 1500)
            smc.set("F\(i)Mn", 1200); smc.set("F\(i)Mx", 5000); smc.set("F\(i)Tg", 1500)
        }
        let fc = try! FanController(smc: smc)
        expect((try? fc.state(of: 0)) == nil, "NaN 转速 → state(of:0) 抛错（不污染持久化）")
        let states = fc.allStates()
        expect(states.allSatisfy { $0.actualRPM.isFinite && $0.targetRPM.isFinite },
               "allStates 无 NaN 泄漏到 FanState")
        expectEqual(states.count, 1, "NaN 风扇被 allStates 跳过，健康风扇保留")
    }
    // Intel 风格（无 F0Md，用 FS! 位掩码）：强制置位、恢复清位
    do {
        let smc = MockSMC()
        smc.set("FNum", 2, type: "ui8 ")
        smc.set("FS! ", 0, type: "ui16")
        for i in 0...1 {
            smc.set("F\(i)Ac", 2000); smc.set("F\(i)Mn", 1500)
            smc.set("F\(i)Mx", 6000); smc.set("F\(i)Tg", 2000)
        }
        let fc = try! FanController(smc: smc)
        try! fc.setForcedRPM(fan: 1, rpm: 4000)
        expectEqual(smc.lastWrite("FS! "), 2, "Intel 强制置 bit1")
        expectEqual(smc.lastWrite("F1Tg"), 4000, "Intel 写目标")
        try! fc.setForcedRPM(fan: 0, rpm: 4000)
        expectEqual(smc.lastWrite("FS! "), 3, "双风扇掩码叠加")
        try! fc.restoreAuto(fan: 1)
        expectEqual(smc.lastWrite("FS! "), 1, "恢复清 bit1 留 bit0")
        fc.restoreAutoAll()
        expectEqual(smc.lastWrite("FS! "), 0, "全部恢复清位")
    }

    // v5: 风扇偏移量用 st.id 索引而非 enumerated index
    // daemon 主循环构建 percents 数组时，必须用 st.id 索引 fanOffsets：
    //   fanOffsets[0] = 风扇 0 偏移, fanOffsets[1] = 风扇 1 偏移
    // v8: state(of:) 改为严格读取（任一键缺失即抛错），缺失键风扇被 allStates 跳过，
    // 让 daemon 的 fanStates.isEmpty 安全网真正可达（此前 try?+??0 使空分支成死代码，
    // 且 Mn/Mx=0 时 rpm 映射恒为 0，会把 92°C 兜底的 100% 写成 Tg=0）
    do {
        let smc = MockSMC()
        smc.set("FNum", 2, type: "ui8 ")
        smc.set("F0Md", 0, type: "ui8 "); smc.set("F0Ac", 1500)
        smc.set("F0Mn", 1200); smc.set("F0Mx", 5000); smc.set("F0Tg", 1500)
        smc.set("F1Md", 0, type: "ui8 "); smc.set("F1Ac", 1500)
        smc.set("F1Mn", 1200); smc.set("F1Mx", 5000); smc.set("F1Tg", 1500)
        let fc = try! FanController(smc: smc)
        let states = fc.allStates()
        expectEqual(states.count, 2, "双风扇全有效")
        expectEqual(states[0].id, 0, "states[0].id = 0")
        expectEqual(states[1].id, 1, "states[1].id = 1")

        // 缺失键时 state(of:) 抛错 → 该风扇被 allStates 跳过（而不是返回 0 值风扇）
        smc.values.removeValue(forKey: "F0Ac")
        smc.values.removeValue(forKey: "F0Mn")
        smc.values.removeValue(forKey: "F0Mx")
        smc.values.removeValue(forKey: "F0Tg")
        let statesPartial = fc.allStates()
        expectEqual(statesPartial.count, 1, "缺失键风扇被跳过")
        expectEqual(statesPartial[0].id, 1, "剩余风扇 id 正确")
        expectEqual(statesPartial[0].actualRPM, 1500, "剩余风扇读数正常")

        // setForcedRPM 防御：min/max 无效（读失败 0）时抛错，禁止写入 Tg=0
        do {
            let bad = FanState(id: 0, actualRPM: 0, minRPM: 0, maxRPM: 0, targetRPM: 0)
            try fc.setForcedRPM(state: bad, rpm: 5000)
            expect(false, "min/max 无效应抛错")
        } catch {
            // R23 打磨（变异审查）：原 `expect(true,...)` 是恒真断言，"先写 Tg=0 再抛错"
            // 的变异能溜过——实质断言错误类型 + 本块 F0Tg 从未被写入
            expect(error is SMCError, "无效 min/max 抛的是 SMCError（非任意错误掩盖）")
            expect(smc.lastWrite("F0Tg") == nil, "无效 min/max 时绝不写 Tg（含不写 Tg=0）")
        }

        // offsetForFan 边界条件
        let cfg = FanConfig(mode: .curve, fanOffsets: [5, -10])
        expectEqual(cfg.offsetForFan(index: 0), 5, "风扇 0 偏移 +5")
        expectEqual(cfg.offsetForFan(index: 1), -10, "风扇 1 偏移 -10")
        expectEqual(cfg.offsetForFan(index: 2), 0, "越界索引返回 0")
        expectEqual(cfg.offsetForFan(index: -1), 0, "负索引返回 0")

        // 无偏移配置
        let cfgNoOffset = FanConfig(mode: .curve)
        expectEqual(cfgNoOffset.offsetForFan(index: 0), 0, "nil fanOffsets 返回 0")
        expectEqual(cfgNoOffset.offsetForFan(index: 1), 0, "nil fanOffsets 返回 0")

        // 用 st.id 索引得到正确的偏移（核心断言：daemon 必须用 st.id 而非 enumerated index）
        for st in states {
            expectEqual(cfg.offsetForFan(index: st.id),
                        st.id == 0 ? 5 : -10,
                        "风扇 \(st.id) 用 st.id 索引得到正确偏移")
        }
    }
}


// v3.4.1 DoD-2 计数测试：otherHotspotMax 缓存生效——10s TTL 内连续多拍
// ambientEstimate 对 otherHotKeys 零 SMC 读；过期后恰好重读一轮。
// v3.4.5（1A）：max 与明细合并为单次扫描——同一窗口内 max+明细混合访问也只扫 1 轮。
func testOtherHotspotCache() {
    group("otherHotspotMax 缓存")
    let smc = MockSMC()
    smc.set("Tp01", 55)
    smc.set("TB0t", 30)
    for k in ["TVV0", "TVD0", "TCMb", "Te05", "Te06"] { smc.set(k, 50) }
    let clock = FakeClock()
    let ts = try! makeTemperatureSensors(smc: smc, clock: { clock.time() })
    _ = ts.ambientEstimate(now: clock.time(), cpu: 55)   // 首拍：建立缓存（1 轮全量）
    let scans0 = ts.otherMaxScanCount
    for _ in 0..<5 { clock.advance(3); _ = ts.ambientEstimate(now: clock.time(), cpu: 55) }
    // 无缓存时 = 每拍 1 轮 × 5 拍 = 5 轮（×5 键 = 25 次 SMC 读）；
    // 10s TTL 下 5 拍(15s)至多 2 轮——乘数浪费被消除 ≥60%
    expect(ts.otherMaxScanCount - scans0 <= 2,
           "5 拍(15s) other 全量读 ≤2 轮（得 \(ts.otherMaxScanCount - scans0)，无缓存为 5）")
    clock.advance(11)
    for _ in 0..<3 { _ = ts.ambientEstimate(now: clock.time(), cpu: 55) }
    // 过期后 3 拍至多重读 1-2 轮（边界拍可能各触发一次），远好于无缓存的每拍 1 轮
    expect(ts.otherMaxScanCount - scans0 <= 2,
           "TTL 过期后 3 拍 ≤2 轮全量读（得 \(ts.otherMaxScanCount - scans0)，无缓存为 3）")
    // v3.4.5（1A）：max 与明细同源——同一 10s 窗口内混合访问只扫 1 轮
    clock.advance(20)                                  // 强制过期
    _ = ts.otherHotspotMax                             // max 入口触发 1 轮
    let mixed0 = ts.otherMaxScanCount
    _ = ts.otherHotspotReadings()                      // 同窗口明细入口：必须 0 新扫
    expect(ts.otherMaxScanCount - mixed0 == 0,
           "同窗口 max→明细零重复扫描（得 \(ts.otherMaxScanCount - mixed0)，双缓存为 1）")
    _ = ts.ambientEstimate(now: clock.time(), cpu: 55) // ambient 复用同源缓存：仍 0 新扫
    expect(ts.otherMaxScanCount - mixed0 == 0,
           "ambient 复用合并缓存零新扫")
}

// v3.4.5（1B）：热态不再每拍全扫——top-N 追踪 + 热 5s/冷 15s 重扫。
// 旧逻辑"追踪键≥65° 就全扫"在持续负载下每拍恒真（54 键×60 拍/分 ≈ 3240 读/分）；
// 新逻辑热态每拍 4 读，5s 重扫仍能发现迁移到未追踪键的新热点。
func testHotspotTrackingBudget() {
    group("热点追踪预算（1B）")
    let smc = MockSMC()
    // 10 个 CPU 键：初始 Tp01 最热 75°（热态），其余 40-50°
    for i in 1...10 { smc.set(String(format: "Tp%02d", i), Double(40 + i)) }
    smc.set("Tp01", 75)
    let clock = FakeClock()
    let ts = try! makeTemperatureSensors(smc: smc, clock: { clock.time() })
    _ = ts.cpuTemperature   // 首拍：全扫建追踪（top-4 = Tp10..Tp07 热序？实际 75 最高）
    expectEqual(ts.cpuTemperature, 75, "热态首拍取全组最大")

    // 热态连续 12 拍（3s 拍，36s > 旧 15s 间隔）：全扫只允许发生在 5s 间隔门
    // 预算：首拍 1 次 + 5s 门重扫 ~7 次 = 8 轮×10 键 + 每拍 4 读×11 = 无缓存方案
    // （旧逻辑每拍全扫 12×10=120 轮键读）对比新逻辑总读数
    let reads0 = smc.reads.count
    for _ in 0..<12 { clock.advance(3); _ = ts.cpuTemperature }
    let hotDelta = smc.reads.count - reads0
    // 新逻辑上界：重扫 ceil(36/5)=8 轮 ×10 键=80 + 5 拍快速×4=20 ≈ 100；旧逻辑 12×10+4×0=120+
    // 保守断言 ≤110（若回潮为"每拍全扫"则为 120+，快速路径为 4/拍）
    expect(hotDelta <= 110, "热态 12 拍(36s) 总读数 ≤110（得 \(hotDelta)，旧每拍全扫为 ~124）")

    // 热点迁移正确性：新热点出现在未追踪键（Tp03 42→85），5s 重扫后必须被追到
    smc.set("Tp03", 85)
    clock.advance(6)        // 越过 5s 热态重扫门
    _ = ts.cpuTemperature   // 触发重扫
    expectEqual(ts.cpuTemperature, 85, "迁移到未追踪键的新热点被 5s 重扫追到")

    // 冷态回落：全部 <65° 后重扫间隔放宽到 15s——10s 窗口内零全扫
    for i in 1...10 { smc.set(String(format: "Tp%02d", i), Double(35 + i)) }  // 全部 ≤45
    clock.advance(16)       // 越过旧 15s 门（此时仍按上轮热档 5s？——按 lastFullScan 时值判断）
    _ = ts.cpuTemperature   // 重扫后 values 全 <65 → 进入冷态档
    let cool0 = smc.reads.count
    for _ in 0..<4 { clock.advance(3); _ = ts.cpuTemperature }  // 12s < 15s
    expect(smc.reads.count - cool0 == 4 * 4,
           "冷态 4 拍只读 top-4（得 \(smc.reads.count - cool0)，每拍全扫为 \(4*10)）")
}

// v3.4.5（1C）：SMC 读取预算回归——模拟"热态 N 拍 + 冷态 M 拍"的每分钟工作量，
// 锁死乘数回潮：任何人加回"每拍全量读"都会爆预算。
// 预算口径：2 风扇机型、CPU 10 键（Mock 缩比）、other 5 键、目标 ≤500 次/分（真机 ~54 CPU 键下等比）。
func testSMCReadBudget() {
    group("SMC 读取预算（1C）")
    let smc = MockSMC()
    for i in 1...10 { smc.set(String(format: "Tp%02d", i), Double(60 + i)) }   // CPU 热态
    smc.set("Tg01", 55); smc.set("Tg02", 50)
    for i in 1...2 { smc.set("TH0\(i)", 40) }
    smc.set("TB0t", 30)
    for k in ["TVV0", "TVD0", "TCMb", "Te05", "Te06"] { smc.set(k, 50) }       // other 5 键
    smc.set("Ts0P", 35); smc.set("Th0p", 42)
    smc.set("PSTR", 30)
    let clock = FakeClock()
    let ts = try! makeTemperatureSensors(smc: smc, clock: { clock.time() })
    _ = ts.cpuTemperature; _ = ts.gpuTemperature; _ = ts.nandTemperature
    _ = ts.otherHotspotMax; _ = ts.palmRestTemperature; _ = ts.heatsinkTemperature
    _ = ts.sensorReadings()   // 首拍建全部缓存
    let reads0 = smc.reads.count
    // 模拟 1 分钟热态控制：20 拍 × 3s，每拍控制路径读取
    for _ in 0..<20 {
        clock.advance(3)
        _ = ts.cpuTemperature          // 控制主热点（top-4）
        _ = ts.sensorReadings()        // status 写盘路径（GPU/SSD/明细）
        _ = ts.ambientEstimate(now: clock.time(), cpu: 65)   // 环境代理
    }
    let perMin = smc.reads.count - reads0
    // 实测 435（含 sensorReadings 内 cpuTrack 二次走查、电池 3s TTL 边界拍）；
    // 预算 500 = 实测 +15% 余量。旧实现（other 双缓存 + 热态每拍全扫）同口径 >600，
    // 真机 54 CPU 键等比 >2000；任一乘数回潮（明细/max 分缓存、热态逐拍全扫）即爆预算
    expect(perMin <= 500, "热态 1 分钟控制路径 SMC 读 ≤500（得 \(perMin)；旧双缓存+每拍全扫 >600）")
}

// R94：真机规模 SMC 读数量具（能效基线的进程内半边）。1C 预算门用缩比键表（10 CPU/
// 5 other），乘出到真机不可信——本量具按真机 hardwareProfile 实测键规模（Mac14,10 /
// M2 Pro：CPU 54 / GPU 10 / SSD 9 / 电池 3 / 掌托 8 / 散热片 46 / 其他 110，共 240
// 温度键 + PSTR + 2 风扇）构造 MockSMC，跑**完整引擎拍**（含风扇 Ac/Tg、PSTR 功耗、
// status 写盘路径），三臂各测一分钟（20 拍 × 3s，真机 loopInterval=3）：
//   热态（CPU 追踪键 ≥65 → 5s 重扫档，worst case）/ 冷态（15s 档，典型空载）/
//   无展示键（other/heatsink/palm 从 SMC 拿掉 = 削减候选的收益上界）
// 产出读数/分 →（÷60）读数/秒 →（÷20）读数/拍，与 powermetrics 的唤醒数互证。
func testRealShapeSMCReadBudget() {
    group("真机规模 SMC 读数量具（R94）")
    func realShapeSMC(hot: Bool, displayKeys: Bool) -> MockSMC {
        let smc = MockSMC()
        // CPU 54 键（Tp 前缀）：热态 Tp01..Tp06 = 66..71（top-4 追踪键 ≥65 → 5s 重扫档）
        for i in 1...54 {
            let v = (hot && i <= 6) ? Double(65 + i) : Double(45 + i % 10)
            smc.set(String(format: "Tp%02d", i), v)
        }
        for i in 1...10 { smc.set(String(format: "Tg%02d", i), 52) }    // GPU 10（<65 → 15s 档）
        for i in 1...9 { smc.set(String(format: "TH%02d", i), 40) }     // SSD 9（TH 前缀）
        for i in 1...3 { smc.set(String(format: "TB%02d", i), 30) }     // 电池 3
        if displayKeys {
            for i in 1...8 { smc.set(String(format: "Ts%02d", i), 33) }         // 掌托 8
            for i in 1...46 { smc.set(String(format: "Th%02d", i), 42) }        // 散热片 46
            // 其他 110：T 开头 4 字符、前缀不与已归类集合相撞（TQ×99 + TZ×11）
            for i in 1...99 { smc.set(String(format: "TQ%02d", i), 50) }
            for i in 1...11 { smc.set(String(format: "TZ%02d", i), 50) }
        }
        smc.set("PSTR", 30)                                              // 功耗键（真机 hasPowerKey）
        smc.set("FNum", 2, type: "ui8 ")                                 // 真机 fanCount=2
        for i in 0...1 {
            smc.set("F\(i)Md", 0, type: "ui8 ")
            smc.set("F\(i)Ac", 1500); smc.set("F\(i)Mn", 1200)
            smc.set("F\(i)Mx", 5000); smc.set("F\(i)Tg", 1500)
        }
        return smc
    }
    func oneMinute(smc: MockSMC) -> Int {
        let env = engineTestEnv()
        defer {
            try? FileManager.default.removeItem(at: env)
            FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        }
        ConfigStore.saveConfig(FanConfig(mode: .ai, aiTargetTemp: 70, envCompensation: false))
        seedLearnTable()
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat()   // 热身拍：建追踪/展示缓存（稳态口径，不含启动一次性成本）
        let reads0 = smc.reads.count
        for _ in 0..<20 {                    // 20 拍 × 3s = 60s
            clock.advance(3)
            engine.beat()
        }
        return smc.reads.count - reads0
    }
    let hot = oneMinute(smc: realShapeSMC(hot: true, displayKeys: true))
    let cold = oneMinute(smc: realShapeSMC(hot: false, displayKeys: true))
    let noDisplay = oneMinute(smc: realShapeSMC(hot: true, displayKeys: false))
    print("  📊 R94 真机规模读数/分：热态 \(hot)（\(Double(hot)/60.0)/s，\(Double(hot)/20.0)/拍）"
        + " · 冷态 \(cold) · 无展示键 \(noDisplay)")
    // 预算门：真机规模热态 ≤2400/分。首跑实测 1753（=29.2 读/s、87.65 读/拍；冷态
    // 1403、无展示键 933），预算 = 实测 +37% 余量。1C 缩比门"真机等比 >2000"的预言
    // 在此兑现为真值（1753 略低于等比外推，热态重扫与展示 TTL 的错拍摊薄了乘数）。
    // 任何乘数回潮（热态逐拍全扫：单 CPU 族 54×20=1080 就过六成预算）即红
    expect(hot <= 2400, "真机规模热态 SMC 读 ≤2400/分（得 \(hot)，即 \(Double(hot)/60.0)/s）")
    expect(cold <= hot, "冷态不高于热态（15s 档放宽；得 冷\(cold) 热\(hot)）")
    // 削减候选的收益上界：展示键（other 110 + heatsink 46 + palm 8，10s TTL）合计贡献
    // hot−noDisplay 次读/分。记录用（无断言——削减决策见 EVOLUTION R94，本轮不动算法）
    expect(noDisplay < hot, "无展示键臂必须更低（否则量具自身失效）：\(noDisplay) vs \(hot)")
}

// v3.4.1 DoD-3：Mn/Mx 静态缓存——allStates 二次调用 Mn/Mx 零读（Ac/Tg 仍每拍读）；
// invalidateFanLimits 后恢复重读；PSTR 2s 缓存同拍复用。
func testFanLimitsCache() {
    group("风扇静态键缓存")
    let smc = makeFanSMC()
    smc.set("PSTR", 30)
    let fc = try! FanController(smc: smc)
    _ = fc.allStates()   // 首轮：读 Mn/Mx 建缓存
    let reads1 = smc.reads.count
    _ = fc.allStates()   // 二轮：只读 Ac/Tg（每风扇 2 读而非 4）
    let delta = smc.reads.count - reads1
    expect(delta == 2, "二轮 allStates 只读 Ac/Tg（得 \(delta)，无缓存为 4）")
    fc.invalidateFanLimits()
    _ = fc.allStates()
    expect(smc.reads.count - reads1 - delta == 4, "失效后重读 Mn/Mx")
    // PSTR 短缓存
    let ts = try! makeTemperatureSensors(smc: smc, clock: { Date() })
    let a = ts.systemPowerWatts
    let r1 = smc.reads.count
    let b = ts.systemPowerWatts
    expect(smc.reads.count - r1 == 0, "2s 内二次读 PSTR 走缓存")
    expect(a == b && a == 30, "缓存值一致")
}

// v3.4.1 DoD-6：SMC 字节解码/编码真测试——此前 MockSMC.read 恒按 Float32 编码，
// sp78/fpe2/ui8/ui16 的 doubleValue 解码路径零覆盖（Intel 平台 sp78 完全靠运气）。
func testSMCBytes() {
    group("SMC 字节解码/编码")
    // sp78：值×256 大端有符号（Intel 温度键）
    let smc = MockSMC()
    smc.set("TC0P", 65.5, type: "sp78")
    let v = try! smc.read("TC0P")
    expectEqual(v.bytes, [0x41, 0x80], "sp78 65.5 → 0x4180 大端")
    expectClose(v.doubleValue!, 65.5, 1e-9, "sp78 解码往返")
    // 负值（sp78 有符号）
    smc.set("TC0P", -12.25, type: "sp78")
    expectClose(try! smc.read("TC0P").doubleValue!, -12.25, 1e-9, "sp78 负值")
    // fpe2：值×4 大端无符号（Intel 风扇 RPM）
    smc.set("F0Mn", 1200, type: "fpe2")
    let f = try! smc.read("F0Mn")
    expectEqual(f.bytes, [0x12, 0xC0], "fpe2 1200 → 0x12C0")
    expectClose(f.doubleValue!, 1200, 1e-9, "fpe2 解码往返")
    // ui8 / ui16 大端
    smc.set("FNum", 2, type: "ui8 ")
    expectEqual(try! smc.read("FNum").bytes, [2], "ui8 编码")
    expectEqual(try! smc.read("FNum").doubleValue!, 2, "ui8 解码")
    smc.set("FS! ", 5, type: "ui16")
    expectEqual(try! smc.read("FS! ").bytes, [0, 5], "ui16 大端编码")
    expectEqual(try! smc.read("FS! ").doubleValue!, 5, "ui16 解码")
    // writeDouble 按目标键类型编码（写 ui8 钳位、fpe2 ×4）
    smc.set("F0Tg", 0, type: "fpe2")
    try! smc.writeDouble("F0Tg", value: 3000)
    expectClose(smc.values["F0Tg"]!.value, 3000, 1e-9, "fpe2 写入")
    // fourCC 往返
    expectEqual(fourCCToString(fourCC("TC0P")), "TC0P", "fourCC 往返")
    expectEqual(fourCCToString(fourCC("FS! ")), "FS! ", "fourCC 特殊字符")
    expectEqual(fourCC(""), 0, "空串 → 0")
    // 经 SMCConnection 同款解码链路的温度读取（Intel sp78 全链路）
    smc.set("TC0P", 71.5, type: "sp78"); smc.set("TG0D", 55.0, type: "sp78")
    let ts = try! makeTemperatureSensors(smc: smc, clock: { Date() })
    expectClose(ts.cpuTemperature, 71.5, 0.01, "Intel sp78 全链路（read→doubleValue→热点）")
}

// v3.4.1 DoD-7：引擎级接线测试——此前 makeEngine 写死 onBattery:false /
// powerComponents:nil / FakeClock 正午，电池安静档、分项功耗前馈、夜间档、
// wake/enterSleep 的引擎接线全部零覆盖。
func testEngineWiring() {
    group("引擎接线(DoD-7)")

    // ① 电池安静档接线：onBattery=true + batteryPreset 开启 → reason=.battery、安静档曲线
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced,
                                         batteryPreset: .quiet, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 70); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col,
                                onBattery: { true })
        engine.beat()
        expectEqual(ConfigStore.loadStatus()?.reason, .battery, "电池供电 → 安静档接线生效")
        expect(ConfigStore.loadStatus()?.batteryOverride == true, "batteryOverride 下发")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }

    // ② 分项功耗前馈接线：cpuPower 突增 >8W → 输出抬升（对比无分项）
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .ai, preset: .balanced, envCompensation: false))
        // 74°：目标带外（>76−2），PD 主动控制而非空闲交还
        let smc = makeFanSMC(); smc.set("Tp01", 74); smc.set("PSTR", 30)
        let clock = FakeClock()
        let colA = EngineCollector(), colB = EngineCollector()
        var cpuPowerNow = 12.0   // 可变分项功耗（突增由这里注入）
        seedLearnTable()
        let engineA = makeEngine(smc: smc, clock: clock, collector: colA,
                                 powerComponents: { (cpuPowerNow, 10) })
        let smcB = makeFanSMC(); smcB.set("Tp01", 74); smcB.set("PSTR", 30)
        let engineB = makeEngine(smc: smcB, clock: clock, collector: colB,
                                 powerComponents: { (nil, nil) })
        for _ in 0..<4 { engineA.beat(); engineB.beat(); clock.advance(3)
            if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
            if let tg = smcB.lastWrite("F0Tg") { smcB.set("F0Ac", tg) } }
        // 第 5-8 拍：A 的分项功耗突增 12→24W（>8W 阈值）→ 快速前馈抬输出；
        // 对比决策积分（aiController.output）而非写入 RPM——slew 限速会拉平单拍差。
        // PSTR 恒 30：整机前馈两路同置，只有分项通路能感知突增
        smc.set("PSTR", 30)
        cpuPowerNow = 40   // 12→40：+28W → 分项前馈 min(12, 20×0.7)=11.2%
        for _ in 0..<4 {
            smc.set("PSTR", 30)
            engineA.beat(); engineB.beat()
            if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
            if let tg = smcB.lastWrite("F0Tg") { smcB.set("F0Ac", tg) }
            clock.advance(3)
        }
        let a = engineA.aiController.output, b = engineB.aiController.output
        expect(a > b + 4,   // 预期差 ≥11%（前馈上限 12%）减 slew 摊薄
               "分项功耗突增（仅分项可见）→ 前馈接线生效（决策 A\(Int(a))% > B\(Int(b))%）")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }

    // ③ 夜间档接线：FakeClock 到 23:00 → reason=.night / nightOverride
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false,
                                         quietHours: true))
        let smc = makeFanSMC(); smc.set("Tp01", 70); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat()
        expectEqual(ConfigStore.loadStatus()?.reason, .curve, "白天正常曲线")
        clock.advance(3600 * 12)   // 正午 +12h → 次日 00:00（落入 22:00–8:00 夜间窗）
        engine.beat()
        expectEqual(ConfigStore.loadStatus()?.reason, .night, "00:00（夜间窗内）→ 夜间安静档接线生效")
        expect(ConfigStore.loadStatus()?.nightOverride == true, "nightOverride 下发")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }

    // ④ wake()/enterSleep()：唤醒后 forcedMode 重建 + 心跳/挂起标志复位
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 70); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat()
        expect(smc.lastWrite("F0Md") == 1, "唤醒前已接管")
        // R35：睡前先让反馈健康锁存（85° 高目标 + 实际转速恒 0 = 持续失配），
        // 用来验证 wake() 把锁存与基线一起作废——只看 F0Md 不判别（30s 试探协议
        // 本身就会写 Md=1），必须看 status.controlFault
        smc.set("Tp01", 85); smc.set("F0Ac", 0)
        for _ in 0..<5 { clock.advance(3); engine.beat() }
        expect(ConfigStore.loadStatus()?.controlFault == true, "前置：睡前反馈失配已锁存 controlFault")
        engine.enterSleep()
        expect(engine.isSuspendedForSleep, "enterSleep 置挂起")
        expect(smc.lastWrite("F0Md") == 0, "入睡交还系统")
        smc.set("F0Md", 0)
        engine.wake()
        expect(!engine.isSuspendedForSleep, "wake 清挂起")
        expect(col.schedules.last == 0, "wake 立即安排一拍")
        clock.advance(3)
        engine.beat()
        expect(ConfigStore.loadStatus()?.controlFault != true,
               "R35：睡前的锁存不得带进新会话（wake 未 reset feedbackHealth/writeHealth 则此断言红）")
        expect(ConfigStore.loadStatus()?.faultReason == nil, "唤醒首拍不再上报旧故障原因")
        expect(smc.lastWrite("F0Md") == 1, "唤醒后重新接管（强制模式重建）")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }
}

// v3.4.5（3A）：高温饱和记录门——AI 模式、温度高于目标、输出饱和（≥90%）的
// 稳态拍写入学习桶（"压不住时的真实需求"，旧门让 82°+ 桶永远学不到）；
// 温度超目标+15 上界（兜底边缘）时即使饱和也不记录。
func testLearnSaturatedGate() {
    group("高温饱和记录门（3A）")
    // 正例：temp 88 > 目标 76，PD 推满（baseTarget≥90%）+ 稳态 → 学习 88° 桶
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .ai, aiTargetTemp: 76, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 88); smc.set("PSTR", 45)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col,
                                powerComponents: { (40, 15) })
        for _ in 0..<20 {
            engine.beat()
            if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
            clock.advance(3)
        }
        expect(engine.aiController.output >= 90,
               "PD 已推至饱和（得 \(Int(engine.aiController.output))%）")
        let b88 = TempHistogram.bucketIndex(for: 88)
        expect(engine.thermalLearn.samplesByBucket[b88] > 0,
               "高温饱和稳态拍写入学习桶（压不住的真实需求，旧门为 0）")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }
    // 反例：温度超目标+15（91.5 > 76+15）→ 即使饱和也不记录（兜底边缘不学）
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .ai, aiTargetTemp: 76, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 91.5); smc.set("PSTR", 45)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col,
                                powerComponents: { (40, 15) })
        for _ in 0..<20 {
            engine.beat()
            if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
            clock.advance(3)
        }
        let b91 = TempHistogram.bucketIndex(for: 91.5)
        expect(engine.thermalLearn.samplesByBucket[b91] == 0,
               "超目标+15 上界不记录（兜底边缘瞬态无学习价值）")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }
}

// R77：AI 全力散热（targetUnreachable 的前置弱信号）必须由 daemon 判定。
// 此前由 App 按 Date 计时器自己重算：面板进程一重建就归零（"持续 20s"测不准），
// 阈值还与 daemon 分叉（App ≥99%/+2° vs daemon ≥98%/+4°）。本门锁住四件事：
//   ① 20s 窗口到点才置真（不是一拍就亮）；② 严格早于 targetUnreachable（60s、门槛更严）
//   ③ 条件解除即复位；④ 非 AI 模式为 nil（旧 daemon 无此字段 = nil = 不显示）
//
// 拍数预算（实测得出，不是估的）：shape() 升速限速 maxStepUp=8%/拍，从 curve 切回 AI 时
// clearOutput 把基准打到 0，故 shapedBase 需 ~13 拍才爬满 ≥99，再满 20s（≥7 拍）才置真——
// 给 22 拍余量。将来若改限速或门槛，这里会先红，正是本门要守的接线。
func testAIHighEffortEscalation() {
    group("AI 全力散热判定(R77)")
    var envDirs: [URL] = []
    envDirs.append(engineTestEnv())
    // 目标 70°、温度 88°：差 18° 远高于两个门槛（+4/+2），PD 必然推满。
    // 用 seedLearnTable 绕过冷启动观察期（校准期 step() 不被调用，不会饱和）。
    ConfigStore.saveConfig(FanConfig(mode: .ai, aiTargetTemp: 70, envCompensation: false))
    let smc = makeFanSMC(); smc.set("Tp01", 88); smc.set("PSTR", 45)
    let clock = FakeClock()
    let col = EngineCollector()
    seedLearnTable()
    let engine = makeEngine(smc: smc, clock: clock, collector: col,
                            powerComponents: { (40, 15) })

    // 前 6 拍（18s）：shape 还没爬到饱和，20s 窗口也没到 → 不得置真
    for _ in 0..<6 {
        engine.beat()
        if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
        clock.advance(3)
    }
    expect(engine.aiController.output >= 99,
           "前提：PD 已推至饱和（得 \(Int(engine.aiController.output))%）——否则本门测的不是目标路径")
    expect(ConfigStore.loadStatus()?.aiHighEffort != true, "18s 内不得置真——它是「持续」信号，不是单拍信号")
    expect(ConfigStore.loadStatus()?.targetUnreachable == nil, "60s 窗口未到，targetUnreachable 仍为 nil")

    // R77 序关系（本门最核心的一条）：yellow「全力散热」必须先于 UNREACH「压不住」出现。
    // 不写死拍数——记录两者**首次**为真的拍号再比大小，这样即使将来调窗口/门槛，
    // 只要序关系还成立就绿，序关系被调反就红（比"某拍恰好如何"更稳）。
    var firstEffort: Int? = nil
    var firstUnreach: Int? = nil
    for i in 0..<40 {
        engine.beat()
        if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
        let s = ConfigStore.loadStatus()
        if firstEffort == nil, s?.aiHighEffort == true { firstEffort = i }
        if firstUnreach == nil, s?.targetUnreachable == true { firstUnreach = i }
        clock.advance(3)
    }
    expect(firstEffort != nil, "~120s 内全力散热必须亮过（否则本门没测到目标路径）")
    expect(firstUnreach != nil, "~120s 内压不住也必须亮（更严门槛 + 60s 窗口）")
    if let fe = firstEffort, let fu = firstUnreach {
        expect(fe < fu, "R77 序关系：全力散热(第 \(fe) 拍) 必须先于压不住(第 \(fu) 拍)——否则 UI 升级链跳级")
    }

    // 回落到可达成：立即复位（否则黄提示会挂在面板上）
    smc.set("Tp01", 60)
    for _ in 0..<6 {
        engine.beat()
        if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
        clock.advance(3)
    }
    expectEqual(ConfigStore.loadStatus()?.aiHighEffort, false, "温度回落后复位为 false（AI 在正常工作，UI 不显示）")

    // 非 AI 模式：字段必须是 nil（不表态）而非 false——与 targetUnreachable 同形，
    // 也保证退出 AI 后黄提示不残留
    ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
    engine.beat()
    clock.advance(3)
    expect(ConfigStore.loadStatus()?.aiHighEffort == nil, "非 AI 模式不下发该字段（nil=不表态，UI 不显示）")

    // 唤醒必须清掉「已持续」语义——否则睡一觉醒来黄提示凭空挂着。
    // 注意断言的是**唤醒后重新起算**，不是"盘上立刻变 false"：enterSleep 走 flushAll()，
    // 不写 status；lastStatus 保持睡前值直到 wake 后第一拍（schedule(0) 立刻补拍）。
    // 计时器若未复位，醒来那拍就会带着睡前的秒数直接越过 20s 窗口 → 这里会红。
    ConfigStore.saveConfig(FanConfig(mode: .ai, aiTargetTemp: 70, envCompensation: false))
    smc.set("Tp01", 88)
    for _ in 0..<40 {
        engine.beat()
        if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
        clock.advance(3)
    }
    expectEqual(ConfigStore.loadStatus()?.aiHighEffort, true, "前提：睡前确实处于全力散热（否则下面的复位断言恒真）")
    engine.enterSleep()
    engine.wake()
    engine.beat()   // 唤醒后第一拍：计时器必须已归零 → 不可能立刻为真
    if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
    expectEqual(ConfigStore.loadStatus()?.aiHighEffort ?? true, false,
                "唤醒首拍不得为真——计时器必须随 wake 复位（未复位则带着睡前秒数越窗）")
    // 再走 5 拍（18s，不足 20s 窗口）：仍未到
    for _ in 0..<5 {
        engine.beat()
        if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
        clock.advance(3)
    }
    expectEqual(ConfigStore.loadStatus()?.aiHighEffort ?? true, false,
                "唤醒后 18s 仍不得为真——证明 20s 窗口是醒来重新起算的")

    FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
    for d in envDirs { try? FileManager.default.removeItem(at: d) }
}

// R77（任务D · 会话复位防护门）：wake() 的手工逐字段复位是"漏一个就出静默缺陷"的形状——
// aiCyclingGuardActive 就是这么漏掉的：wake 里 aiController.reset() 把 cyclingGuardArmed
// 清成 false，而"上一次是否武装"留在 true，醒来第一拍跨边沿打出假日志"抑制解除（0 分钟）"。
//
// 方法论：**从源码里抠 wake() 实际赋值的字段清单**，而不是靠运行期差分。
// 先试过 Mirror 前后快照，但"没复位"与"本来就等于复位值"在差分里同形（多数会话字段
// 在预热门槛下压根没被弄脏），还会把 aiController/controller 这类嵌套对象的状态变化
// 误记成复位——假绿又假红。源码抠取是精确的，且本项目已有先例
// （scripts/test-root-scripts.sh 就是按名字从 Config.swift 抠路径常量做跨语言门）。
//
// 双向比对：
//   ① 抠出来的字段 != 声明清单 → 有人加/删了复位却没在语义清单上表态（改字段名也会触发）
//   ② 清单里明确为 nil 的字段，wake 后必须是 nil（值层面也验一遍，不只看"赋过值"）
//   ③ 抠取结果本身不能塌成空（wake 被改成空实现时必须红）
func testWakeSessionResetCoverage() {
    group("会话复位覆盖门(R77)")
    var envDirs: [URL] = []
    envDirs.append(engineTestEnv())
    ConfigStore.saveConfig(FanConfig(mode: .ai, preset: .balanced, envCompensation: false))
    let smc = makeFanSMC(); smc.set("Tp01", 60); smc.set("PSTR", 30)
    let clock = FakeClock(); let col = EngineCollector()
    seedLearnTable()

    // ① 源码抠取：wake() 函数体内被赋值的 self 字段
    guard let src = try? String(contentsOfFile: "Sources/SMCCore/ControlEngine.swift",
                                encoding: .utf8) else {
        // 工作目录不是仓库根时（CI 如此）退化为只跑值断言，并显式说明少跑了什么
        expect(false, "读不到 Sources/SMCCore/ControlEngine.swift——本门的清单比对未执行")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
        return
    }
    let lines = src.components(separatedBy: "\n")
    guard let startIdx = lines.firstIndex(where: { $0.contains("public func wake()") }) else {
        expect(false, "ControlEngine.swift 里找不到 wake()（函数被改名？）")
        return
    }
    // 函数体到第一个 4 空格缩进的 "}" 为止
    var body: [String] = []
    var i = startIdx + 1
    while i < lines.count, lines[i] != "    }" {
        body.append(lines[i]); i += 1
    }
    let assigned = Set(body.compactMap { line -> String? in
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("//") || t.hasPrefix("guard") || t.hasPrefix("if")
            || t.hasPrefix("let") || t.hasPrefix("var") { return nil }
        // 两种复位形态都要认：`x = …` 与 `x.removeAll()` / `x.reset()` / `x.restoreAutoAll()`
        let name: String?
        if let eq = t.firstIndex(of: "=") {
            name = String(t[t.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
        } else if let dot = t.firstIndex(of: ".") {
            name = String(t[t.startIndex..<dot]).trimmingCharacters(in: .whitespaces)
        } else {
            name = nil
        }
        guard let n = name,
              n.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil else { return nil }
        return n
    })
    expect(assigned.count >= 20, "wake() 抠出 \(assigned.count) 个赋值字段，不应少于 20（抠取器自身失效要判红）")

    // ② 声明清单：wake() 承诺复位的会话域字段（每条对应"残留会跨睡眠泄漏"的具体后果）
    let declared: Set<String> = [
        "forcedModeActive", "lastWrittenRPM",
        "aiIdleActive", "prevRawTemp", "prevSmoothedTemp", "prevBaseTarget",
        "currentLoopInterval", "lastLoopStart",
        "belowAmbientSeconds", "belowAmbientFaulted", "lastPlausibleEnvTemp",
        "tempFailCount", "probeVerifyLoops", "lastProbeTime",
        "invisibleFanSince", "handedBackInvisibleFans",
        "targetUnreachable", "targetUnreachableSince", "targetUnreachableLogged",
        "aiHighEffortState", "aiHighEffortSince",
        "aiCyclingGuardActive", "boostExpiredLogged",
        // 这些是"子对象方法复位"形态（x.reset() / x.invalidate…() / x.rescan…()）：
        "fans", "aiController", "stuckDetector", "writeHealth",
        "controller",       // FanCurveController：invalidateTemp + clearOutput（平滑/限速基准清零）
        "feedbackHealth",   // resetForWake：故障退避 streak 跨会话保留（见该方法注释）
        "sensors",          // rescanAllSensors：唤醒后重新枚举传感器分类
        "hooks",            // schedule(0)：唤醒后立刻补一拍
    ]
    let missingFromSource = declared.subtracting(assigned).sorted()
    expect(missingFromSource.isEmpty,
           "清单声明要复位但这些字段在 wake() 里没被赋值：\(missingFromSource)")
    let undeclared = assigned.subtracting(declared).sorted()
    expect(undeclared.isEmpty,
           "wake() 复位了清单外的字段，请显式表态并补进清单：\(undeclared)")

    // ③ 值层面复核：这些字段 wake 后必须归 nil（"赋过值"不等于"赋对了值"）
    let engine = makeEngine(smc: smc, clock: clock, collector: col)
    engine.enterSleep()
    engine.wake()
    let fields = Dictionary(uniqueKeysWithValues: Mirror(reflecting: engine).children.compactMap {
        child -> (String, Any)? in
        guard let l = child.label else { return nil }
        return (l, child.value)
    })
    func isNil(_ name: String) -> Bool {
        guard let v = fields[name] else { return false }
        return String(describing: v) == "nil"
    }
    // 这几个是 Optional 日期：wake 必须显式置 nil（漏掉会让"上一次会话"的时间戳残留）
    for name in ["targetUnreachableSince", "aiHighEffortSince", "lastLoopStart"] {
        expect(isNil(name), "\(name) 在 wake() 后应为 nil（残留会让睡眠前的计时跨会话生效）")
    }
    // lastProbeTime 是**非 Optional** Date，复位成 .distantPast 而非 nil（探测节流基准清零）
    expect(String(describing: fields["lastProbeTime"] ?? "?") != "nil",
           "lastProbeTime 是非 Optional Date，不该是 nil")
    expect(String(describing: fields["lastProbeTime"] ?? "?") == String(describing: Date.distantPast),
           "lastProbeTime 在 wake() 后应为 .distantPast（得 \(String(describing: fields["lastProbeTime"] ?? "?"))）")
    // 这几个是布尔闸门：wake 必须显式置 false
    for name in ["targetUnreachable", "targetUnreachableLogged", "aiHighEffortState",
                 "aiCyclingGuardActive", "belowAmbientFaulted", "forcedModeActive",
                 "aiIdleActive", "boostExpiredLogged"] {
        expect(String(describing: fields[name] ?? "?") == "false",
               "\(name) 在 wake() 后应为 false（得 \(String(describing: fields[name] ?? "?"))）")
    }
    // 注意：lastStatus 刻意**不**在 wake 里复位——保留最后一帧供 App 做陈旧判定（>30s 即离线），
    // 故它不在上面的清单里。若将来有人给它加了复位，② 会要求显式表态。

    FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
    for d in envDirs { try? FileManager.default.removeItem(at: d) }
}

// R77：唤醒必须同步复位"启停抑制边沿记忆"。
// 场景：睡前抑制已武装（面板上看过"检测到停转-启转循环…"），wake() 里 aiController.reset()
// 把 cyclingGuardArmed 清成 false。若"上一次是否武装"仍留在 true，醒来第一拍就跨过边沿，
// 打出一条假日志"抑制解除，恢复空闲交还评估"——而 currentGuardSeconds 已被清零，
// 文案会退化成"解除 0 分钟"。用户看到的是醒来瞬间一条自相矛盾的提示。
func testWakeResetsCyclingGuardEdge() {
    group("唤醒复位启停抑制边沿(R77)")
    var envDirs: [URL] = []
    envDirs.append(engineTestEnv())
    ConfigStore.saveConfig(FanConfig(mode: .ai, preset: .balanced, envCompensation: false))
    let smc = makeFanSMC(); smc.set("Tp01", 60); smc.set("PSTR", 30)
    let clock = FakeClock()
    let col = EngineCollector()
    seedLearnTable()
    let engine = makeEngine(smc: smc, clock: clock, collector: col)

    // 先深凉到交还
    var released = false
    for _ in 0..<15 {
        engine.beat()
        if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
        if engine.aiController.idleReleased { released = true; break }
        clock.advance(3)
    }
    expect(released, "前提：AI 深凉交还（否则武装边沿跑不到）")

    // 浸泡破目标 → 夺回并武装（与场景 11 同路径）
    smc.set("Tp01", 77)
    for _ in 0..<12 {
        clock.advance(3); engine.beat()
        if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
    }
    expect(engine.aiController.cyclingGuardArmed, "前提：睡前抑制已武装")
    expect(col.logs.contains { $0.contains("停转-启转循环") }, "武装边沿日志在场（边沿机制本身有效）")

    // 睡一觉：enterSleep 不写 status，wake 复位控制器与边沿记忆
    engine.enterSleep()
    engine.wake()
    let logsBeforeWakeBeat = col.logs.count
    engine.beat()
    if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
    let newLogs = Array(col.logs.dropFirst(logsBeforeWakeBeat))
    expect(!newLogs.contains { $0.contains("抑制解除") },
           "唤醒首拍不得打假「抑制解除」边沿日志（得：\(newLogs.filter { $0.contains("抑制") })）")
    expect(!newLogs.contains { $0.contains("解除 0 分钟") },
           "更不能出现「解除 0 分钟」这种自相矛盾的文案（时长来自已清零的 currentGuardSeconds）")
    expect(!engine.aiController.cyclingGuardArmed,
           "唤醒后抑制状态为未武装——醒后重新判定，而不是继承上一次清醒会话")

    FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
    for d in envDirs { try? FileManager.default.removeItem(at: d) }
}

// v3.4.1 DoD-8：周期重扫后台化——旧分类在后台扫描完成前保持可用（控制不中断），
// 完成后分类原子刷新；init 首扫仍同步（后续读取依赖分类）。
// v3.6.1 对抗式审查回归块：prevRawTemp 时序、slew/shape 0-100 边界豁免、
// statusChangeSummary NaN 防护、DailyStats.sanitized、Intel FS! guard、si8/si16 解码。
// 每条对应一次真实缺陷（详见提交说明），防止同类回潮。
func testAdversarialFixes() {
    group("对抗式审查修复回归（v3.6.1）")

    // —— P1-1：tempChange 死代码修复（prevRawTemp 必须在 computeNextInterval 之后更新）——
    // 场景：55° 稳态起步，负载突增到 72°（未达 hot 80°，无兜底/托底），
    // 设计意图是 |ΔT|>3° → 1s 快速轮询；修复前 tempChange 恒 0，永远走不到
    do {
        // v3.6.2 事故修复：本块曾漏建测试环境，saveConfig 把默认配置写进了真实
        // /Library config.json（daemon 热加载后用户从 AI 模式被切到 curve）。
        // 引擎级测试凡触碰 ConfigStore 必须先 engineTestEnv——此教训入 EVOLUTION
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 55); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat()   // 建基线 prevRawTemp=55
        clock.advance(3)
        smc.set("Tp01", 72)   // 单拍 +17°（快速爬升）
        engine.beat()
        // 本拍 computeNextInterval 读到的 prevRawTemp 应为 55（修复前已被覆盖为 72 → tempChange=0）
        let sched = col.schedules.last ?? 0
        expectEqual(sched, LOOP_INTERVAL_MIN, "温升 +17° 单拍触发 1s 快速轮询（tempChange 非死代码，得 \(sched)s）")
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
    }

    // —— P1-2：slew 迟滞带 0/100 边界豁免（97% 永久卡死 + 压不住检测失灵）——
    do {
        var c = FanCurveController()
        _ = c.slew(target: 89)          // last=89
        expectEqual(c.slew(target: 100), 97, "89→100 限速 8% 到 97")
        // 修复前：候选 100 与 last=97 差 3 < 带宽 4 → hold 97 永不到 100
        expectEqual(c.slew(target: 100), 100, "候选 100 突破迟滞带写满（saturated 检测可达）")
        expectEqual(c.slew(target: 100), 100, "满速维持")
        // 0 侧：迟滞带同样豁免（last=2 时候选 0 差 2 < 带宽 4）
        var q = FanCurveController()
        _ = q.slew(target: 8, hysteresis: 4)
        expectEqual(q.slew(target: 2, hysteresis: 4), 2, "8→2 降速 6%/拍到位")
        // 修复前：候选 0 与 last=2 差 2 < 4 → hold 2，停转意图永不可达
        expectEqual(q.slew(target: 0, hysteresis: 4), 0, "候选 0 突破迟滞带（停转意图可达）")
        // 死区对中间值仍生效（不回归 v3.2 的抗抖动语义）
        var m = FanCurveController()
        _ = m.slew(target: 50)
        expectEqual(m.slew(target: 52, hysteresis: 4), 50, "中间值 |Δ|<4 仍 hold（迟滞带主语义不变）")
        // shape() 死区 0/100 豁免
        var s = FanCurveController()
        _ = s.shape(target: 3)
        expectEqual(s.shape(target: 0), 0, "shape 死区 0% 豁免（停转可达）")
        var f = FanCurveController()
        _ = f.shape(target: 97)
        expectEqual(f.shape(target: 100), 100, "shape 死区满速豁免保持（原语义）")
    }

    // —— P2-1：overshoot 排除集补齐（curve 模式不计"AI 过冲"）——
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 84); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat(); clock.advance(3)
        engine.beat()
        engine.shutdownSave()
        expect(ConfigStore.loadStats()?.overshootPeak == 0,
               "curve 模式 84° 不计入过冲峰值（aiTarget 默认 76，修复前记 +8）")
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
    }

    // —— 发现11：statusChangeSummary 对 NaN/Inf 不设防（Int(NaN) = root 崩溃）——
    do {
        var st = DaemonStatus(
            sensors: SensorReadings(cpuDie: 70, gpuDie: 60),
            mode: .curve, appliedPercent: 40,
            fans: [FanStatusEntry(id: 0, actualRPM: Double.nan, targetRPM: Double.infinity,
                                  minRPM: 1200, maxRPM: 5000)])
        let s1 = statusChangeSummary(st)   // 修复前在此 trap
        expect(s1.contains("0>0"), "NaN/Inf RPM 摘要为 0 不 trap（得 \(s1)）")
        st.appliedPercent = .nan
        expect(!statusChangeSummary(st).isEmpty, "NaN appliedPercent 不 trap")
    }

    // —— 发现5/测试7：DailyStats.sanitized + avgTemp 除零下限 ——
    do {
        var bad = DailyStats(date: "2026-09-05")
        bad.tempSum = 1e300; bad.tempSeconds = 1e-300; bad.maxTemp = .nan
        bad.revolutions = -.infinity
        let clean = bad.sanitized()
        expectEqual(clean.tempSum, 0, "超界 tempSum 钳 0")
        expectEqual(clean.maxTemp, 0, "NaN maxTemp 钳 0")
        expectEqual(clean.revolutions, 0, "−inf revolutions 钳 0")
        expectEqual(clean.avgTemp, 0, "微分母 avgTemp 不溢出")
        // 正常值直通
        var ok = DailyStats(date: "2026-09-05")
        ok.tempSum = 75 * 1200; ok.tempSeconds = 1200
        expectClose(ok.sanitized().avgTemp, 75, 1e-9, "合法数据 sanitized 直通")
    }

    // —— 发现7：Intel FS! fan id ≥ 16 时 UInt16(1<<id) runtime trap ——
    do {
        let smc = MockSMC()   // 无 F0Md → Intel FS! 路径
        smc.set("FNum", 1, type: "ui8 ")
        let fc = try! FanController(smc: smc)
        let st = FanState(id: 16, actualRPM: 1200, minRPM: 1200, maxRPM: 5000, targetRPM: 1200)
        var threw = false
        do { try fc.setForcedRPM(state: st, rpm: 3000) } catch { threw = true }
        expect(threw, "fan id 16 setForcedRPM 抛错而非 trap")
        var threw2 = false
        do { try fc.restoreAuto(fan: 17) } catch { threw2 = true }
        expect(threw2, "fan id 17 restoreAuto 抛错而非 trap")
        // 正常 id（<16）不受影响
        smc.set("FS! ", 0, type: "ui16")
        let st0 = FanState(id: 0, actualRPM: 1200, minRPM: 1200, maxRPM: 5000, targetRPM: 1200)
        try! fc.setForcedRPM(state: st0, rpm: 3000)
        expect(smc.lastWrite("FS! ") != nil, "id<16 正常 FS! 写入")
    }

    // —— 发现10：si8/si16 有符号解码 ——
    do {
        let neg = SMCValue(key: "X", dataType: "si8 ", dataSize: 1, bytes: [0xFB])   // -5
        expectClose(neg.doubleValue!, -5, 1e-9, "si8 −5 按位型解码（修复前 251）")
        let neg16 = SMCValue(key: "X", dataType: "si16", dataSize: 2, bytes: [0xFF, 0xFB])  // -5
        expectClose(neg16.doubleValue!, -5, 1e-9, "si16 −5 按位型解码（修复前 65531）")
        let pos = SMCValue(key: "X", dataType: "ui16", dataSize: 2, bytes: [0x01, 0x00])
        expectClose(pos.doubleValue!, 256, 1e-9, "ui16 无符号解码不回归")
    }

    // —— 发现4：statusChangeSummary 新增字段参与变化感知 ——
    do {
        let base = DaemonStatus(
            sensors: SensorReadings(cpuDie: 70, gpuDie: 60, palmRest: 42),
            mode: .ai, appliedPercent: 40, fans: [],
            aiTargetEffective: 76, palmComp: 2.5, learnEnvelopeGap: 3.0)
        let v1 = statusChangeSummary(base)
        var moved = base
        moved.sensors = SensorReadings(cpuDie: 70, gpuDie: 60, palmRest: 45)
        expect(statusChangeSummary(moved) != v1, "掌托变化触发摘要变化（新增感知字段）")
        var gap = base
        gap.learnEnvelopeGap = 0
        expect(statusChangeSummary(gap) != v1, "包络健康度变化触发摘要变化")
    }

    // —— F1/F7：loadModel 损坏可观测 + 备份保留上限 ——
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        FanCtlPaths.ensureDirectories()   // 引擎测试不经过 loadConfig 时目录尚未创建
        try? "{\"broken\": true}".write(to: FanCtlPaths.modelFile, atomically: true, encoding: .utf8)
        expect(ConfigStore.loadModel() == nil, "损坏模型文件返回 nil（修复前静默同效但无备份）")
        var backups = ((try? FileManager.default.contentsOfDirectory(atPath: FanCtlPaths.supportDir.path)) ?? [])
            .filter { $0.hasPrefix("thermal-model.corrupted.") }
        expectEqual(backups.count, 1, "损坏模型文件已备份（可观测协议）")
        for i in 0..<6 {
            try? "{\"broken\": \(i)}".write(to: FanCtlPaths.modelFile, atomically: true, encoding: .utf8)
            _ = ConfigStore.loadModel()
            usleep(2_000)   // 毫秒级文件名去重：保证每次备份时间戳唯一
        }
        backups = ((try? FileManager.default.contentsOfDirectory(atPath: FanCtlPaths.supportDir.path)) ?? [])
            .filter { $0.hasPrefix("thermal-model.corrupted.") }.sorted()
        expectEqual(backups.count, 5, "备份保留上限 5 个（实际 \(backups.count)）")
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
    }

    // —— R23 打磨（变异审查 B7）：config.json 损坏自愈的备份保留上限 ≤5 ——
    // 此前无上限，组内用户高频写非法 config 可让 root 在组可写目录持续落盘撑爆磁盘。
    // 预置 7 个不同秒级时间戳的旧备份（避免碰撞使测试空转），再触发一次损坏自愈，
    // 断言裁剪后 ≤5。
    do {
        let envDirs: [URL] = [engineTestEnv()]
        FanCtlPaths.ensureDirectories()
        let base = Int(Date().timeIntervalSince1970) - 100   // 都早于本次新备份
        for i in 0..<7 {
            try? "x".write(to: FanCtlPaths.supportDir
                .appendingPathComponent("config.corrupted.\(base + i).json"), atomically: true, encoding: .utf8)
        }
        try? "{\"broken\":true}".write(to: FanCtlPaths.configFile, atomically: true, encoding: .utf8)
        _ = ConfigStore.loadConfig()   // catch → 备份 + dropFirst(5) 清理
        let cfgBackups = ((try? FileManager.default.contentsOfDirectory(atPath: FanCtlPaths.supportDir.path)) ?? [])
            .filter { $0.hasPrefix("config.corrupted.") && $0.hasSuffix(".json") }
        expect(cfgBackups.count <= 5, "损坏 config 备份保留上限 5（实际 \(cfgBackups.count)）")
        expect(cfgBackups.contains("config.corrupted.\(base + 6).json"), "保留的是最新的（未被误删新者）")
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
    }

    // —— F4：reclaim 确认窗秒基（dt=3 与旧 2 拍等价；dt=1 不缩水）——
    do {
        // dt=3：过线第 1 拍（3s < 5s）不夺回，第 2 拍（6s ≥ 5s）夺回 = 旧行为
        var a = AIController()
        a.tuning.targetTemp = 76
        for _ in 0..<41 { _ = a.step(temp: 67, dt: 3) }   // 123s 常规释放（≤68 且输出低位）
        expect(a.step(temp: 67, dt: 3) == nil, "常温释放已交还（nil）")
        // 缓升 0.7°/拍（0.233°/s < 0.27 斜率夺回线）到过线，避免触发 surging 旁路
        var t = 67.0
        var reclaimedAt: Int? = nil
        for i in 1...30 {
            t = min(80, t + 0.7)
            if a.step(temp: t, dt: 3) != nil { reclaimedAt = i; break }
        }
        expect(reclaimedAt != nil, "过线后最终夺回")
        // 76−67=9° / 0.7 ≈ 13 拍爬升 + 过线 2 拍夺回 ≈ 15 拍内
        expect((reclaimedAt ?? 99) <= 16, "dt=3 过线 2 拍确认夺回（得第 \(reclaimedAt ?? -1) 拍）")

        // dt=1：确认窗仍为 5s（旧拍数语义会缩水成 2s = 2 拍）
        var b = AIController()
        b.tuning.targetTemp = 76
        for _ in 0..<121 { _ = b.step(temp: 67, dt: 1) }   // 121s 常规释放
        expect(b.step(temp: 67, dt: 1) == nil, "dt=1 释放已交还")
        t = 67.0
        var overBeats = 0
        var reclaimed1s = false
        for _ in 1...60 {
            t = min(80, t + 0.2)   // 0.2°/s < 0.27 斜率线
            if b.step(temp: t, dt: 1) != nil { reclaimed1s = true; break }
            if t >= 76 { overBeats += 1 }
        }
        expect(reclaimed1s, "dt=1 过线后夺回")
        expect(overBeats >= 4, "dt=1 确认窗 ≥5 拍（秒基不缩水，过线拍数 \(overBeats)）")
    }

    // —— F5：超远 horizon 忽略（静音不封顶 + 冲刺恢复 auto）——
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        let farFuture = Date().addingTimeInterval(400 * 86400)
        // 静音：curve 模式 80° 目标远超 cap 30 → 修复前 reason=.quiet，修复后 .curve
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced,
                                         quietUntil: farFuture, quietCapPercent: 30,
                                         envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 80); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat()
        expectEqual(ConfigStore.loadStatus()?.reason, .curve, "400 天后过期的静音承诺不封顶")
        // 冲刺：manual 100% + 远期 boostUntil → 视为已过期，交还 auto
        ConfigStore.saveConfig(FanConfig(mode: .manual, manualPercent: 100,
                                         boostUntil: farFuture,
                                         envCompensation: false))
        engine.beat()
        expectEqual(ConfigStore.loadStatus()?.reason, .auto, "异常久远的冲刺截止视为过期（交还系统）")
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
    }
}

func testRescanAsync() {
    group("rescan 拆拍")
    let smc = MockSMC()
    smc.set("Tp01", 55)
    smc.set("TVV0", 50)
    let clock = FakeClock()
    let ts = try! makeTemperatureSensors(smc: smc, clock: { clock.time() })   // 同步首扫：CPU:1 other:1
    expect(ts.sensorCounts.cpu == 1, "首扫同步完成")
    smc.set("Tp02", 60)   // 新增键：只有重扫才能发现
    // 异步版不在此测试中发起（后台写入 vs 主线程断言 = 数据竞争，偶发 trap 的来源）；
    // 它的幂等/发起语义由 rescanInFlight 锁定，完成语义直接测同一函数体的阻塞版：
    let clockBox = FakeClock()
    ts.clock = { clockBox.time() }
    ts.rescanAllSensorsBlocking(clockOverride: { clockBox.time() })
    expect(ts.sensorCounts.cpu == 2, "扫描完成后新键被分类（Tp02 发现）")
    expect(ts.sensorCounts.other == 1, "other 分类保持（TVV0）")
}

// v3.6.1：瞬时 SMC 故障防御——allKeys() 抛错（唤醒窗口 IOKit 瞬时失败最常见）
// 时不得把空结果当合法扫描清空全部分类并前移 lastScanTime（否则控制离线最长 5 分钟）
func testRescanEmptyScanDefense() {
    group("rescan 空扫描防御")
    let smc = MockSMC()
    smc.set("Tp01", 55); smc.set("TVV0", 50)
    let clock = FakeClock()
    let ts = try! makeTemperatureSensors(smc: smc, clock: { clock.time() })
    expect(ts.sensorCounts.cpu == 1, "首扫分类建立")
    // MockSMC 无法模拟 allKeys 抛错，但可制造等价的"零键扫描"：
    // 直接以空 SMC 做新传感器实例模拟故障扫描结果——真实防御在 rescanAllSensorsBlocking
    // 的 guard !all.isEmpty，这里通过一个仅含故障键环境的阻塞重扫验证分类不被清空
    smc.set("Tp01", 55)   // 保持键在
    let before = ts.sensorCounts
    ts.rescanAllSensorsBlocking(clockOverride: { clock.time() })
    expect(ts.sensorCounts.cpu == before.cpu, "正常重扫分类保持")
    // 故障模拟：临时用一个 allKeys 返回空的 SMC 替身不可行（SMCIO 协议注入需重建实例），
    // 转而锁定防御语义本身：空 allKeys 时 lastScanTime 不前移——通过 Ts0P 键全部失效后
    // 重扫不丢 CPU 分类来验证（MockSMC 全删键 = allKeys 空的等价场景）
    let smc2 = MockSMC()   // 空实例
    let ts2 = try! makeTemperatureSensors(smc: smc2, clock: { clock.time() })
    smc2.set("Tp01", 60)
    let clockBox = FakeClock()
    ts2.clock = { clockBox.time() }
    clockBox.advance(600)   // 超过 300s 扫描窗
    ts2.rescanAllSensorsBlocking(clockOverride: { clockBox.time() })
    expect(ts2.sensorCounts.cpu == 1, "重扫发现键后分类恢复")
    smc2.resetForTesting()
    clockBox.advance(600)
    ts2.rescanAllSensorsBlocking(clockOverride: { clockBox.time() })
    // 空扫描 → guard 拦截 → 分类保持、lastScanTime 不前移
    expect(ts2.sensorCounts.cpu == 1, "空扫描不清空已有分类（v3.6.1 防御）")
    ts2.rescanAllSensorsBlocking(clockOverride: { clockBox.time() })
    expect(ts2.sensorCounts.cpu == 1, "连续空扫描分类仍保持（lastScanTime 未前移，300s 内仅此一次触发）")

    // R100：常规重扫分类恒等时不得再打日志（stderr 由 launchd 捕获且不轮转，
    // 本机 fanctld.err.log 已 1.37MB、每天 +288 行"传感器扫描完成"）
    let first = ts2.lastScanSummary
    expect(first != nil, "首扫记录分类摘要")
    ts2.rescanAllSensorsBlocking(clockOverride: { clockBox.time() })
    expect(ts2.lastScanSummary == first, "分类未变 → 摘要不变（不重复打日志）")
    smc2.set("Tp02", 61); smc2.set("Tp03", 62)
    ts2.rescanAllSensorsBlocking(clockOverride: { clockBox.time() })
    expect(ts2.lastScanSummary != first, "分类真的变了（键数 1→2）→ 摘要更新（打日志）")
}

func testSensorsMock() {
    group("传感器发现(mock)")
    let smc = MockSMC()
    smc.set("Tp01", 55); smc.set("Tp02", 61); smc.set("Tp0x", 0)   // 0=休眠核心，启动时应保留
    smc.set("Tg03", 48); smc.set("Tg0y", 130)                      // ≥120 启动时即排除
    smc.set("TH0a", 70); smc.set("TB0t", 30)
    smc.set("PSTR", 38)
    let ts = try! makeTemperatureSensors(smc: smc, clock: { Date() })
    let c = ts.sensorCounts
    expectEqual(c.cpu, 3, "CPU 键含零读数（启动排除会永久丢失休眠核心）")
    expectEqual(c.gpu, 1, "GPU 排除启动即越界的键")
    expectEqual(c.nand, 1, "SSD 键发现")
    expectEqual(c.batt, 1, "电池键发现")
    expectEqual(ts.cpuTemperature, 61, "CPU 取有效读数最大值")
    expectEqual(ts.gpuTemperature, 48, "GPU 热点")
    expectEqual(ts.nandTemperature, 70, "SSD 热点")
    expectEqual(ts.batteryTemperature, 30, "电池温度")
    expectEqual(ts.systemPowerWatts, 38, "整机功耗")
    let hot = ts.hottestSensors(count: 2)
    expect(hot.count == 2 && hot[0].id == "TH0a" && hot[1].id == "Tp02", "最热排行（混合部件）")
    // 运行时容错：零读数不拉低 max，≥120 不污染。
    // 热点追踪机制下，被追踪的热键读零时首拍返回 0（平滑层会拒绝骤降），
    // 清空追踪后第二拍全量扫描发现新热点 Tp01=58。
    smc.set("Tp02", 0); smc.set("Tp01", 58)
    _ = ts.cpuTemperature   // 首拍：追踪键 Tp02 读零，清空追踪
    expectEqual(ts.cpuTemperature, 58, "运行时零读数被忽略（全量重扫后恢复）")
    smc.set("Tp01", 150)
    _ = ts.cpuTemperature   // 首拍：追踪键读零，清空追踪
    expectEqual(ts.cpuTemperature, 0, "全无效读数→0（调用方据此判读取失败）")
    let comps = ts.componentTemperatures()
    expect(comps.count == 3 && comps.first?.id == "SSD", "部件排行：CPU 全无效时不出现，最热在顶")
    // Intel 兜底：无 Tp* 键时回落经典 sp78 键
    let smc2 = MockSMC()
    smc2.set("TC0P", 65, type: "sp78"); smc2.set("TG0D", 55, type: "sp78")
    let ts2 = try! makeTemperatureSensors(smc: smc2, clock: { Date() })
    expectEqual(ts2.cpuTemperature, 65, "Intel 经典键兜底")
    expectEqual(ts2.gpuTemperature, 55, "Intel GPU 键兜底")
    expect(ts2.systemPowerWatts == nil, "无功耗键返回 nil")

    // R23 打磨（变异审查 B8）：F0A 前缀已从掌托表删除——F0Ac 是风扇当前 RPM（flt），
    // 起转/停转瞬间 0~119 的值会被误当掌托温度污染环境谷值。锁住"F0Ac 不计入掌托"。
    let smc3 = MockSMC()
    smc3.set("Tp01", 55)
    smc3.set("F0Ac", 30)        // 风扇 RPM 键，值恰落在掌托温度区间
    smc3.set("Ts0P", 40)        // 真掌托键
    let ts3 = try! makeTemperatureSensors(smc: smc3, clock: { Date() })
    expectEqual(ts3.sensorCounts.palm, 1, "F0Ac 不被误计入掌托（前缀 F0A 已删；回归则=2）")
}

// R91：芯片族（CPU/GPU）热点读数的物理下限。既有有效性过滤 `>1 && <120` 只管"像不像
// 一个温度"，管不住"整族一起读出 8.4°C"——真机 4.2.66 实测同一拍 cpuDie 8.425 而
// gpuDie 45.1、环境代理 26.5。后果有两层：面板 CPU 行显示 8°（用户读作"温度读不到"），
// 以及两族一起坏时 rawTemp 掉到环境以下、攒满 90s 就是本机日志里 105 次"偏低失真"交还。
// 判据不新造：复用 `StatsSampler.tempPlausible`（统计口径与趋势图已在用的同一条 12° 余量）。
func testDieReadoutFloor() {
    group("芯片族物理下限(R91)")
    // ①一族坏读、另一族正常：坏读落 0（=无有效读数），控制输入由正常族承担
    do {
        let smc = MockSMC()
        smc.set("Tp01", 60); smc.set("Tg01", 45); smc.set("Ts0P", 26)
        let ts = try! makeTemperatureSensors(smc: smc, clock: { Date() })
        expectEqual(ts.ambientEstimate(now: Date()), 26, "前提：环境谷值 26 已建立（不是 0）")
        // 下限 = 谷值−12 = 14：14.5° 过得了环境下限、过不了 15° 绝对下限。
        // 这条钉住"参照用的是环境谷值"——少了它，把 env 写死成 nil 也全绿（审查实测）。
        smc.set("Tp01", 14.5)
        expectEqual(ts.cpuTemperature, 14.5, "14.5° 在环境 26° 下是可信读数（绝对下限会误杀它）")
        smc.set("Tp01", 8.425)                       // CPU 族整族坏读
        expectEqual(ts.cpuTemperature, 0, "CPU 族坏读判为无有效读数（而非 8.4°）")
        expectEqual(ts.gpuTemperature, 45, "GPU 族不受影响（下限只掐物理不可能的那一侧）")
        let r = ts.sensorReadings()
        expectEqual(r.cpuDie, 0, "status 的 cpuDie 落 0（面板渲染成占位）")
        expectEqual(r.maxTemp, 45, "控制输入改由 GPU 承担，不再掉到环境以下")
    }
    // ②冷房间自适应：谷值随环境自己下探，门限不是写死的"室温 15°"
    do {
        let smc = MockSMC()
        smc.set("Tp01", 11); smc.set("Ts0P", 10)
        let ts = try! makeTemperatureSensors(smc: smc, clock: { Date() })
        _ = ts.ambientEstimate(now: Date())          // 谷值 10 → 下限 = 10−12，物理上全开
        expectEqual(ts.cpuTemperature, 11, "环境 10° 时芯片 11° 是真实读数，不得判废")
    }
    // ③无环境参照退回 15° 绝对下限（tempPlausible 的 nil 分支），且高温侧一律采信
    do {
        let smc = MockSMC()
        smc.set("Tp01", 12)                          // 只有 CPU 键，没有环境候选
        let ts = try! makeTemperatureSensors(smc: smc, clock: { Date() })
        expectEqual(ts.cpuTemperature, 0, "无参照且 <15° 判废（真机 cpuDie≈8.4 的形态）")
        expectEqual(ts.sensorReadings().cpuAverage, nil, "全扫期坏读不得进核心均温")
        smc.set("Tp01", 20)
        expectEqual(ts.cpuTemperature, 20, "无参照但 ≥15° 采信")
        smc.set("Tp01", 95)
        expectEqual(ts.cpuTemperature, 95, "高温侧一律采信（92° 兜底吃 rawTemp，上界不许动）")
    }
}


// MARK: - 每日统计采样器（跨天归档逻辑，原 daemon 内联）


func testStatsSampler() {
    group("统计采样")
    let now = Date()
    let day1 = DailyStats.dayString(for: now)
    expectEqual(DailyStats.today(), day1, "dayString 与 today 等价")

    var k = StatsSampler(stats: DailyStats(date: day1))
    expect(k.record(temp: 75, totalRPM: 6000, seconds: 3, now: now) == nil, "同日不归档")
    expectEqual(k.stats.maxTemp, 75, "最高温记录")
    expectClose(k.stats.highTempSeconds, 0, 1e-9, "<80° 不计高温时长")
    expectClose(k.stats.revolutions, 300, 1e-9, "转数=RPM×秒/60")

    expect(k.record(temp: 85, totalRPM: 6000, seconds: 3, now: now) == nil, "同日继续累计")
    expectEqual(k.stats.maxTemp, 85, "最高温更新")
    expectClose(k.stats.highTempSeconds, 3, 1e-9, "≥80° 累计高温时长")
    expectClose(k.stats.revolutions, 600, 1e-9, "转数累加")
    expectEqual(k.stats.tempHistogram?[TempHistogram.bucketIndex(for: 85)], 3, "直方图落桶累计")
    expectClose(k.stats.avgTemp, 80, 1e-9, "均温=(75+85)/2（等权 3s 样本，秒加权=算术平均）")
    expectClose(k.stats.tempSeconds, 6, 1e-9, "温度采样秒数累计")
    // v2.6.2: 不等权样本验证秒加权
    var w = StatsSampler(now: Date())
    _ = w.record(temp: 70, totalRPM: 0, seconds: 1, now: Date())
    _ = w.record(temp: 90, totalRPM: 0, seconds: 3, now: Date())
    expectClose(w.stats.avgTemp, 85, 1e-9, "秒加权均温 (70×1+90×3)/4")

    // R26：温度类累计物理合理性门——坏点不得进 maxTemp/直方图/均温分母
    expect(StatsSampler.tempPlausible(85), "85° 合理")
    expect(!StatsSampler.tempPlausible(.nan), "NaN 门外")
    expect(!StatsSampler.tempPlausible(.infinity), "Inf 门外")
    expect(!StatsSampler.tempPlausible(0), "0° 门外")
    expect(!StatsSampler.tempPlausible(-5), "负温门外")
    expect(!StatsSampler.tempPlausible(200), ">125° 门外")
    var gp = StatsSampler(now: Date())
    _ = gp.record(temp: 80, totalRPM: 1000, seconds: 3, now: Date())
    _ = gp.record(temp: 1e300, totalRPM: 1000, seconds: 3, now: Date())
    _ = gp.record(temp: .nan, totalRPM: 1000, seconds: 3, now: Date())
    _ = gp.record(temp: 200, totalRPM: 1000, seconds: 3, now: Date())
    expectEqual(gp.stats.maxTemp, 80, "门外读数不抬升当日峰值")
    expectEqual(gp.stats.tempCount, 1, "门外读数不进均温分母")
    expectClose(gp.stats.revolutions, 200, 1e-9, "门外读数仍计转数（4×1000RPM×3s/60）")
    expect(gp.stats.tempHistogram?[TempHistogram.bucketIndex(for: 80)] == 3,
           "直方图仅含合理读数秒数")
    // R27 L3-F2：环境参照偏低失真门 + 无参照时 <15° 排除
    expect(!StatsSampler.tempPlausible(8.4, envTemp: 31), "低于环境 12°+ 门外")
    expect(StatsSampler.tempPlausible(45, envTemp: 31), "环境+14° 合理")
    expect(!StatsSampler.tempPlausible(8.4), "无环境参照时 <15° 门外（cpuDie≈8）")
    expect(StatsSampler.tempPlausible(83.8, envTemp: 31), "真实热峰 83° 仍入账")
    var eg = StatsSampler(now: Date())
    _ = eg.record(temp: 8.4, totalRPM: 0, seconds: 3, now: Date(), envTemp: 31)
    _ = eg.record(temp: 83.8, totalRPM: 0, seconds: 3, now: Date(), envTemp: 31)
    expectEqual(eg.stats.maxTemp, 83.8, "偏低失真不抬峰值，热峰保留")
    expectEqual(eg.stats.tempCount, 1, "偏低失真不进均温分母")

    // 跨天：返回前一天战报供归档，新账从零开始
    let future = now.addingTimeInterval(25 * 3600)
    let day2 = DailyStats.dayString(for: future)
    expect(day2 > day1, "25 小时后必跨天（字典序=时间序）")
    let archived = k.record(temp: 60, totalRPM: 0, seconds: 3, now: future)
    expect(archived != nil && archived!.date == day1 && archived!.tempCount == 2,
           "跨天返回前一天完整战报")
    expectEqual(k.stats.date, day2, "当日切换到新日期")
    expectEqual(k.stats.tempCount, 1, "新账只含当拍样本")
    expectEqual(k.stats.maxTemp, 60, "新账最高温重新起步")

    // v3.1: 启停抑制计数 + 旧数据兼容
    var cg = StatsSampler(now: Date())
    _ = cg.record(temp: 60, totalRPM: 0, seconds: 3, now: Date(), cyclingGuard: true)
    _ = cg.record(temp: 60, totalRPM: 0, seconds: 3, now: Date())
    expectEqual(cg.stats.aiCyclingGuards, 1, "启停抑制计数")
    let cgEnc = JSONEncoder(); cgEnc.dateEncodingStrategy = .iso8601
    let cgDec = JSONDecoder(); cgDec.dateDecodingStrategy = .iso8601
    let cgBack = try! cgDec.decode(DailyStats.self, from: cgEnc.encode(cg.stats))
    expectEqual(cgBack.aiCyclingGuards, 1, "aiCyclingGuards 往返")
    let cgLegacy = #"{"date":"2026-08-01","maxTemp":60,"maxTempAt":"2026-08-01T10:00:00Z","highTempSeconds":0,"tempSum":60,"tempCount":1,"revolutions":0}"#.data(using: .utf8)!
    expectEqual(try! cgDec.decode(DailyStats.self, from: cgLegacy).aiCyclingGuards, 0, "旧战报无 aiCyclingGuards 兼容")
    // v3.2: 过冲峰值（max 语义）
    var ov = StatsSampler(now: Date())
    _ = ov.record(temp: 84, totalRPM: 0, seconds: 3, now: Date(), overshoot: 8.0)
    _ = ov.record(temp: 86, totalRPM: 0, seconds: 3, now: Date(), overshoot: 10.5)
    _ = ov.record(temp: 80, totalRPM: 0, seconds: 3, now: Date(), overshoot: 4.0)
    expectEqual(ov.stats.overshootPeak, 10.5, "过冲峰值取最大（10.5，后续 4.0 不回退）")
    _ = ov.record(temp: 60, totalRPM: 0, seconds: 3, now: Date())
    expectEqual(ov.stats.overshootPeak, 10.5, "无过冲拍不回退峰值")
    let ovBack = try! cgDec.decode(DailyStats.self, from: cgEnc.encode(ov.stats))
    expectEqual(ovBack.overshootPeak, 10.5, "overshootPeak 往返")
    expectEqual(try! cgDec.decode(DailyStats.self, from: cgLegacy).overshootPeak, 0, "旧战报无 overshootPeak 兼容")

    // 启动恢复 restore（停机跨天不丢战报）
    group("启动恢复")
    // 无存档 / 空存档 → 开新账、无需归档
    let r0 = StatsSampler.restore(saved: nil, now: now)
    expect(r0.toArchive == nil && r0.sampler.stats.date == day1, "无存档开新账")
    let r1 = StatsSampler.restore(saved: DailyStats(date: day1), now: now)
    expect(r1.toArchive == nil && r1.sampler.stats.date == day1, "空存档不归档")
    // 今天的存档 → 续用（重启不丢当日累计）
    var todayStats = DailyStats(date: day1); todayStats.tempCount = 5; todayStats.maxTemp = 88
    let r2 = StatsSampler.restore(saved: todayStats, now: now)
    expect(r2.toArchive == nil && r2.sampler.stats.maxTemp == 88, "今天存档续用")
    // 停机跨天：stats.json 是昨天的 → 返回待归档 + 开今天新账（不静默丢弃）
    var stale = DailyStats(date: "2026-01-01"); stale.tempCount = 9; stale.maxTemp = 91
    let r3 = StatsSampler.restore(saved: stale, now: now)
    expect(r3.toArchive != nil && r3.toArchive!.date == "2026-01-01" && r3.toArchive!.maxTemp == 91,
           "旧日期战报返回待归档")
    expect(r3.sampler.stats.date == day1 && r3.sampler.stats.tempCount == 0, "同时开今天新账")
}


func testControlEngine() {
    group("控制引擎(接线)")
    var envDirs: [URL] = []
    defer {
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }

    // —— 场景 1：曲线模式首拍 → SMC 写入 Md=1 + 曲线目标 RPM，status 可解释 ——
    do {
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 60); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat()
        expectEqual(smc.lastWrite("F0Md"), 1, "首拍切入强制模式")
        // 曲线 60° → smoothstep 17.92% → RPM = 1200 + 0.1792×3800 ≈ 1881
        expect(abs((smc.lastWrite("F0Tg") ?? 0) - 1880.96) < 1.0,
               "首拍写入曲线目标（得 \(smc.lastWrite("F0Tg") ?? -1)）")
        let st = ConfigStore.loadStatus()
        expect(abs((st?.appliedPercent ?? 0) - 17.92) < 0.01,
               "status appliedPercent（得 \(st?.appliedPercent ?? -1)）")
        expectEqual(st?.reason, .curve, "status 主因 curve")
        expect(col.schedules.count == 1 && col.schedules[0] > 0, "首拍后安排下一拍")
    }

    // —— 场景 2：raw 93° → 兜底 force 全速（不经平滑，瞬时写满） ——
    do {
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 93); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat()
        expectEqual(smc.lastWrite("F0Tg"), 5000, "92° 兜底瞬时全速")
        let st = ConfigStore.loadStatus()
        expectEqual(st?.reason, .failsafe, "主因 failsafe")
        expectEqual(st?.safetyFloorPercent, 100, "safetyFloor 100")
    }

    // —— 场景 3：手动 20% + 电池 49° → 危急托底压过手动意图（偏移旁路语义同源） ——
    do {
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .manual, manualPercent: 20, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 60); smc.set("TB0t", 49); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat()
        expectEqual(smc.lastWrite("F0Tg"), 5000, "电池危急档手动模式也全速")
        let st = ConfigStore.loadStatus()
        expectEqual(st?.reason, .batteryHot, "主因电池托底")
        expectEqual(st?.safetyFloorPercent, 100, "safetyFloor 100")
    }

    // —— 场景 4：温度读失败 5 拍 → 交还系统 + controlFault ——
    do {
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 60); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat()   // 先正常控制一拍（forcedModeActive = true）
        expectEqual(smc.lastWrite("F0Md"), 1, "正常拍已接管")
        smc.set("Tp01", 0)
        for _ in 0..<5 { clock.advance(3); engine.beat() }
        expectEqual(smc.lastWrite("F0Md"), 0, "连续 5 拍读失败交还系统")
        let st = ConfigStore.loadStatus()
        expectEqual(st?.faultReason, .sensorUnavailable, "故障原因 sensorUnavailable")
        expectEqual(st?.appliedPercent, 0, "故障期 appliedPercent=0")
    }

    // —— 场景 5：功耗波动 15W 而读数恒定 5 分钟 → 卡死门交还；读数复活自动接管 ——
    do {
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 60); smc.set("PSTR", 20)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        for _ in 0..<11 {
            smc.set("PSTR", smc.values["PSTR"]!.value == 20 ? 35 : 20)   // 功耗波动 15W
            engine.beat()
            if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }   // 模拟风扇物理跟转
            clock.advance(30)
        }
        expectEqual(smc.lastWrite("F0Md"), 0, "卡死确认交还系统")
        let st = ConfigStore.loadStatus()
        expectEqual(st?.faultReason, .sensorImplausible, "故障原因 sensorImplausible（卡死专用）")
        expect(st?.reason == nil, "故障期 reason 置 nil")
        smc.set("Tp01", 65)   // 读数复活
        clock.advance(30)
        engine.beat()
        if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
        expectEqual(smc.lastWrite("F0Md"), 1, "读数恢复变化自动重新接管")
        expect(ConfigStore.loadStatus()?.controlFault != true, "故障解除")
    }

    // —— 场景 6：显著调速计数（|Δ|≥3%）+ speedChanges 战报/Codable ——
    do {
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .manual, manualPercent: 50, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 60); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat()
        if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
        ConfigStore.saveConfig(FanConfig(mode: .manual, manualPercent: 80, envCompensation: false))
        clock.advance(3)
        engine.beat()   // 50% → +8%/拍限速 → 58%，|Δ|=8% ≥3% 计一次
        if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
        engine.shutdownSave()
        let s = ConfigStore.loadStats()
        expectEqual(s?.speedChanges, 1, "调速次数计 1（得 \(s?.speedChanges ?? -1)）")
        expectEqual(s?.tempCount, 2, "两拍采样")
        // Codable 往返 + 旧战报兼容
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let back = try! dec.decode(DailyStats.self, from: enc.encode(s!))
        expectEqual(back.speedChanges, 1, "speedChanges 往返")
        let legacy = #"{"date":"2026-08-01","maxTemp":60,"maxTempAt":"2026-08-01T10:00:00Z","highTempSeconds":0,"tempSum":60,"tempCount":1,"revolutions":0}"#.data(using: .utf8)!
        expectEqual(try! dec.decode(DailyStats.self, from: legacy).speedChanges, 0, "旧战报无 speedChanges 兼容")
    }
    // —— 场景 7：快速下拖风暴（fast apply 连拍）不误判闭环失效（审查 P1 回归） ——
    do {
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .manual, manualPercent: 80, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 60); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat()
        // 模拟拖动滑块：config 从 80% 快速写到 20%，每次写触发一次 fast apply 拍；
        // mock 风扇 Ac 不跟转（最恶劣物理假设），fast 拍不得累计 mismatch
        var pct = 80.0
        while pct > 20 {
            pct = max(20, pct - 5)
            ConfigStore.saveConfig(FanConfig(mode: .manual, manualPercent: pct, envCompensation: false))
            clock.advance(0.03)
            engine.beat(fastConfigApply: true)
        }
        expect(smc.lastWrite("F0Md") == 1, "风暴期间保持接管（未交还）")
        expect(ConfigStore.loadStatus()?.controlFault != true, "快速下拖不误判闭环失效")
        // 2s 后的正常拍恢复跟随评估（此时 Ac 未跟转，计 1 次 mismatch 但远不到 5）
        clock.advance(2)
        engine.beat()
        expect(ConfigStore.loadStatus()?.controlFault != true, "正常拍不连锁误判")
    }

    // —— 场景 8：AI 目标切换不清空学习数据（v2.9） ——
    do {
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 60); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        for _ in 0..<5 {
            engine.beat()
            if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }   // 模拟风扇跟转（否则反馈故障协议会正当触发并排除学习）
            clock.advance(3)
        }   // 稳态：4 拍采样
        let samplesBefore = engine.thermalLearn.sampleTotal
        expect(samplesBefore >= 3, "curve 稳态已积累样本（得 \(samplesBefore)）")
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced,
                                         aiTargetTemp: 80, envCompensation: false))
        clock.advance(3)
        engine.beat()
        if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
        let samplesAfter = engine.thermalLearn.sampleTotal
        expect(samplesAfter == samplesBefore + 1,
               "目标切换学习数据保留并继续积累（\(samplesBefore)→\(samplesAfter)）")
        expect(col.logs.contains { $0.contains("学习数据保留") }, "日志声明保留语义")
    }

    // —— 场景 10：芯片族整族坏读 → 读数层判废，5 拍走"不可用"交还（R91 改判） ——
    // 旧行为：坏读 15° 直接喂进 rawTemp，掉到环境(35)以下 → 攒 90s 判"偏低失真"交还，
    // 横幅还说"传感器卡死"。现在 `dieHotspot` 在读数层就把物理不可能的芯片族读数
    // 判成无有效读数（0），交还照旧、更快（5 拍），且归因说真话。
    do {
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 60); smc.set("TB0t", 35); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat()   // 谷值建立（电池 35 = 环境参照）+ 正常接管
        expectEqual(smc.lastWrite("F0Md"), 1, "正常接管")
        smc.set("Tp01", 15)   // max=15 < 35−12=23：物理不可能（发热源比环境冷 20°）
        for _ in 0..<40 { clock.advance(3); engine.beat()
            if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) } }
        expectEqual(smc.lastWrite("F0Md"), 0, "整族坏读交还系统")
        expect(ConfigStore.loadStatus()?.faultReason == .sensorUnavailable, "坏读归因'不可用'")
        expect(!col.logs.contains(where: { $0.contains("判定读数失真") }),
               "坏读不再喂给偏低失真门（回归则该日志出现）")
        expect(ConfigStore.loadStatus()?.sensors.cpuDie == 60,
               "坏读数不写进 status（读失败分支沿用上一拍好值，面板不见 15° 假数）")
        smc.set("Tp01", 60)   // 读数恢复
        for _ in 0..<3 { clock.advance(3); engine.beat()
            if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) } }
        expectEqual(smc.lastWrite("F0Md"), 1, "读数恢复自动接管")
        expect(ConfigStore.loadStatus()?.controlFault != true, "故障解除")
    }

    // —— 场景 10b：环境参照过期后的偏低失真门（读数层失去谷值时，引擎这条网还在） ——
    // 谷值候选全部退出 (5,45) 窗且持续 >1h → `ambientValley` 判废归零，读数层退回 15°
    // 绝对下限：20° 这种"比最近合理环境还冷 15°"的读数放行了，偏低门用冻结的
    // `lastPlausibleEnvTemp` 把它接住。这条是 EVOLUTION R73 记的"三条故障路径与红线
    // 只测了交还、没测怎么触发"里偏低门那一格的覆盖。
    do {
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 60); smc.set("TB0t", 35); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat()                       // 谷值 35 建立
        smc.set("TB0t", 4)                  // 候选跌出 (5,45) 窗（4° 也不触发电池托底）
        for _ in 0..<6 { clock.advance(700); engine.beat() }   // 无候选 >1h → 谷值归零
        expect(ConfigStore.loadStatus()?.envTemp == nil,
               "前提：环境参照已过期（不成立则下面全测的是别的东西）")
        smc.set("Tp01", 20)                 // 过得了 15° 绝对下限，过不了"环境 35−12"
        for _ in 0..<40 { clock.advance(3); engine.beat()
            if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) } }
        expectEqual(smc.lastWrite("F0Md"), 0, "环境参照过期后偏低门仍交还")
        expect(ConfigStore.loadStatus()?.faultReason == .sensorBelowAmbient,
               "故障原因 sensorBelowAmbient（与卡死分开）")
        expect(col.logs.contains(where: { $0.contains("判定读数失真，交还系统调度（热点 20.0° / 环境参照 35") }),
               "失真日志同时带热点与环境参照（只带一个就没法归因）")
        // 卡死与偏低同拍：卡死更具体，横幅必须以它为准（少这条，三元优先级反着写也全绿）
        for _ in 0..<110 {
            smc.set("PSTR", smc.values["PSTR"]!.value == 30 ? 45 : 30)   // 功耗波动 15W
            clock.advance(3); engine.beat()
            if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
        }
        expect(ConfigStore.loadStatus()?.faultReason == .sensorImplausible,
               "两门同拍时卡死优先（读数冻结 450s＋功耗波动 ≥10W）")
        smc.set("Tp01", 60)                 // 读数复活：偏低衰减 90s 解除
        for _ in 0..<35 { clock.advance(3); engine.beat()
            if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) } }
        expect(col.logs.contains(where: { $0.contains("偏低失真解除，重新接管（热点 60.0°") }),
               "解除日志也带当时的热点读数")
    }

    // —— 场景 11：启停抑制武装 → 战报 aiCyclingGuards 计数（接线层回归） ——
    do {
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .ai, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 60); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        var released = false
        for _ in 0..<15 { engine.beat()
            if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
            if engine.aiController.idleReleased { released = true; break }
            clock.advance(3) }
        expect(released, "AI 深凉交还")
        // 浸泡破目标 → 夺回并武装（同一拍计入战报）。
        // AI 收到的是平滑温度（EMA α=0.35），77° 约需 7 拍爬过 76° 夺回线 + 2 拍确认
        smc.set("Tp01", 77)
        for _ in 0..<12 { clock.advance(3); engine.beat()
            if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) } }
        expect(engine.aiController.cyclingGuardArmed, "引擎层武装")
        engine.shutdownSave()
        let st = ConfigStore.loadStats()
        expect(st?.aiCyclingGuards ?? 0 >= 1, "战报 aiCyclingGuards 计数（得 \(st?.aiCyclingGuards ?? -1)）")
    }

    // —— 场景 12：AI 迟滞带接线（v3.2 头号特性的引擎级回归——审查 P0 教训） ——
    // temp 73.9 → error −2.1 → P 步长 3.15%/拍，全部落在 4% 迟滞带内 →
    // 写入保持种子值 curve(73.9) ≈ 58%；未接线时决策一路降到底、Tg → 1200。
    do {
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .ai, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 73.9); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        for _ in 0..<15 { engine.beat()
            if let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
            clock.advance(3) }
        // 迟滞把 3.15%/拍的决策微步量化为 ≥4% 台阶：总写入 ~9 次（含首拍种子）
        // 而非逐拍 15 次。断言用总写入数（复核教训：逐拍 delta 计数曾因快照顺序空转）
        let tgTotal = smc.writes.filter { $0.key == "F0Tg" }.count
        expect(tgTotal <= 11, "迟滞量化写入（总 \(tgTotal) 次，未接线为 15）")
    }

    // —— 场景 13：体感补偿 → AI 有效目标收紧（v3.3） ——
    do {
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .ai, preset: .balanced, envCompensation: false,
                                         palmCompensation: true))
        let smc = makeFanSMC(); smc.set("Tp01", 70); smc.set("Ts0P", 44); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat()
        let st = ConfigStore.loadStatus()
        expectClose(st?.aiTargetEffective ?? 0, 72, 0.01, "掌托 44° → 有效目标 76−4 = 72（得 \(st?.aiTargetEffective ?? -1)）")
        expect(st?.palmComp == 4, "status 下发体感补偿量")
        // 关闭后恢复
        ConfigStore.saveConfig(FanConfig(mode: .ai, preset: .balanced, envCompensation: false))
        clock.advance(3)
        engine.beat()
        expectClose(ConfigStore.loadStatus()?.aiTargetEffective ?? 0, 76, 0.01, "关闭体感补偿恢复 76")
    }

    // —— 场景 9：静音封顶期不污染 AI 评测（v2.9） ——
    do {
        envDirs.append(engineTestEnv())
        let clock = FakeClock()
        let future = clock.time().addingTimeInterval(600)   // 用 FakeClock 时间轴（真实时钟在凌晨运行时会相对假时钟过期）
        ConfigStore.saveConfig(FanConfig(mode: .ai, preset: .balanced,
                                         quietUntil: future, quietCapPercent: 30,
                                         envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 82); smc.set("PSTR", 30)
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        for _ in 0..<4 { engine.beat(); clock.advance(3) }
        expectEqual(engine.aiMetrics.sampleCount, 0, "静音封顶期不记评测样本")
        engine.shutdownSave()
        expect(ConfigStore.loadStats()?.overshootPeak == 0, "静音封顶期过冲峰值不入账（temp 82 − 目标 76 = 6 被排除）")
        ConfigStore.saveConfig(FanConfig(mode: .ai, preset: .balanced, envCompensation: false))
        clock.advance(3)
        engine.beat()
        expect(engine.aiMetrics.sampleCount >= 1, "解除静音后恢复评测")
    }

    // —— 场景 11（R24 非锁存退避）：坏风扇长跑必须"交还↔重申"循环，绝不卡死任一态 ——
    // 真机教训：删自解版会把"空闲→负载起转"的试探误判永久锁存（controlFault 恒真、不接管）。
    // 注意：handbacks/takeovers≥2 alone 不够——30s 试探协议在永久锁存下同样会
    // 写 Md=1→验证失败→Md=0，计数照样 ≥2。必须观测 status.controlFault 曾变回
    // 非 true（自解真发生），才能抓住"删自解"类回归。
    do {
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC()
        smc.set("Tp01", 85); smc.set("PSTR", 30)
        smc.set("F0Ac", 0)          // 坏风扇：实际转速恒 0，永不跟随
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        var sawFault = false
        var sawSelfClear = false
        var reappliedAfterFault = false
        for _ in 0..<80 {
            engine.beat()
            let st = ConfigStore.loadStatus()
            let faulted = st?.controlFault == true
            if faulted { sawFault = true }
            else if sawFault { sawSelfClear = true }
            if sawSelfClear, let p = st?.appliedPercent, p > 0 { reappliedAfterFault = true }
            clock.advance(3)
        }
        let handbacks = smc.writes.filter { $0.key == "F0Md" && $0.value == 0 }.count
        let takeovers = smc.writes.filter { $0.key == "F0Md" && $0.value == 1 }.count
        expect(sawFault, "坏风扇必须进入 controlFault（前置）")
        expect(sawSelfClear,
               "自解真发生：controlFault 曾变回非 true（永久锁存/删自解回归会挂这里）")
        expect(reappliedAfterFault,
               "自解后恢复接管（appliedPercent>0），未卡在交还态")
        expect(handbacks >= 2 && takeovers >= 2,
               "坏风扇反复交还↔重申（自解在，不永久锁存/不卡强制）：交还 \(handbacks) 重申 \(takeovers)")
    }

    // —— 场景 12（R25）：空闲停转→负载起转，物理 RPM 爬升不得触发 controlFault ——
    // 回归锚：命令稳定在高目标时，旧实现对「滞后但在爬升」的风扇逐拍 mismatch，
    // 5 拍内 fault；R25 将 RPM 上升视为响应证据。真停转仍由场景 11 覆盖。
    do {
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC()
        smc.set("Tp01", 85); smc.set("PSTR", 30)
        smc.set("F0Ac", 0)          // 空闲停转
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        var sawFault = false
        var sawHighCommand = false
        // 前 2 拍仍在 0（命令基线热身），随后物理斜坡爬向目标
        let ramp = [0.0, 0, 400, 900, 1600, 2400, 3200, 4000, 4500, 4500, 4500, 4500, 4500]
        for rpm in ramp {
            smc.set("F0Ac", rpm)
            engine.beat()
            let st = ConfigStore.loadStatus()
            if let p = st?.appliedPercent, p > 20 { sawHighCommand = true }
            if st?.controlFault == true { sawFault = true }
            clock.advance(3)
        }
        expect(sawHighCommand, "场景 12 前置：高目标已施加")
        expect(!sawFault,
               "起转斜坡（RPM 上升）期间不得 controlFault（R25 回归：旧实现在稳定高目标下 5 拍误 fault）")
    }
}

// MARK: - v3.7 信任三角：学习地图 / 冻结曲线 / 决策透镜

func testTrustTriangle() {
    group("v3.7 学习地图 + 冻结曲线 + 决策透镜")

    // —— learnedPoints()：只含采信桶、升序、包络修正生效 ——
    do {
        var q = ThermalLearn()
        // 60°=40%（5 样本采信）、70°=60%（5 样本）、85°=50%（5 样本，低于低温桶 → 包络抬到 60%）
        for _ in 0..<5 { q.record(temp: 60, percent: 40) }
        for _ in 0..<5 { q.record(temp: 70, percent: 60) }
        for _ in 0..<5 { q.record(temp: 85, percent: 50) }
        let pts = q.learnedPoints()
        expectEqual(pts.count, 3, "3 个采信桶")
        expect(pts.map(\.temp) == pts.map(\.temp).sorted(), "温度升序")
        // 桶中值语义：temp=60 落桶 10（中值 61）、temp=70 落桶 15（中值 71）、temp=85 落桶 22（中值 85）
        let p85 = pts.first { Int($0.temp) == 85 }
        expect(p85 != nil && p85!.percent == 60, "85° 桶经包络修正 = 60（实际生效值，得 \(p85?.percent ?? -1)）")
        let p60 = pts.first { Int($0.temp) == 61 }
        // 5 样本早期平均恰为 40；percent 经 L1 钳位后应等于 40
        expect(p60 != nil && abs(p60!.percent - 40) < 0.01, "61° 桶（record 60°）原值（得 \(p60?.percent ?? -1)）")
        expect(p60 != nil && p60!.samples == 5, "61° 桶置信度 = 5（得 \(p60?.samples ?? -1)）")
    }

    // —— R100 续：学习地图取当前生效场景（控制器真正在用的那张表）——
    do {
        var q = ThermalLearn()
        for _ in 0..<5 { q.record(temp: 70, percent: 24, onBattery: false, powerWatts: 25) }  // medium
        for _ in 0..<5 { q.record(temp: 70, percent: 93, onBattery: false, powerWatts: 45) }  // heavy
        let global = q.learnedPoints()
        let medium = q.learnedPoints(onBattery: false, powerWatts: 25)
        let heavy = q.learnedPoints(onBattery: false, powerWatts: 45)
        expect(global.first?.percent != medium.first?.percent,
               "全局桶是跨档混合（≠ 场景桶）：全局 \(global.first?.percent ?? -1) vs medium \(medium.first?.percent ?? -1)")
        expectClose(medium.first?.percent ?? -1, 24, 1e-9, "medium 场景快照 = 24（控制器在用的数）")
        expectClose(heavy.first?.percent ?? -1, 93, 1e-9, "heavy 场景快照 = 93")
        expect(q.learnedPoints(onBattery: true, powerWatts: 25).isEmpty,
               "未学习场景返回空（App 显示样本不足，不回退全局）")

        // 包络与 percent(for:) 同源：全温域单调（修复前 <75°C 段两者不一致）
        var m = ThermalLearn()
        for _ in 0..<5 { m.record(temp: 60, percent: 80, onBattery: false, powerWatts: 25) }
        for _ in 0..<5 { m.record(temp: 70, percent: 30, onBattery: false, powerWatts: 25) }
        let pts = m.learnedPoints(onBattery: false, powerWatts: 25)
        let p71 = pts.first { Int($0.temp) == 71 }
        expectClose(p71?.percent ?? -1, 80, 1e-9, "71° 桶包络抬到 80（与 percent(for:) 同源）")
        expectClose(m.percent(for: 70, onBattery: false, powerWatts: 25) ?? -1, 80, 1e-9,
                    "查表值与快照一致（展示 = 生效）")
    }

    // —— freezeCurve：边界锚点继承 + 均匀采样 + 最小间距 + 域约束 ——
    do {
        // 7 个采信桶 → 内部点采 3 个
        var q = ThermalLearn()
        for t in stride(from: 55.0, through: 85.0, by: 5.0) {
            for _ in 0..<4 { q.record(temp: t, percent: t - 20) }
        }
        // minSamples=3 → 4 样本全采信
        let pts = q.learnedPoints()
        expectEqual(pts.count, 7, "7 个采信桶")
        let base = CurvePreset.balanced.points   // 52/62/70/78/85
        let curve = ThermalLearn.freezeCurve(from: pts, baseCurve: base)
        expect(curve != nil, "冻结成功")
        if let c = curve {
            expect(c.count >= 2 && c.count <= 5, "冻结曲线 2-5 点（得 \(c.count)）")
            expect(c.first!.temp == base.map(\.temp).min()!, "低温锚点继承用户曲线")
            expect(c.last!.temp == base.map(\.temp).max()!, "高温锚点继承用户曲线")
            for i in 1..<c.count {
                expect(c[i].temp - c[i-1].temp >= 1.5, "相邻间距 ≥1.5°")
            }
            for p in c {
                expect(p.temp >= 46 && p.temp <= 90, "编辑器域约束 [46,90]")
                expect(p.percent >= 0 && p.percent <= 100, "百分比钳位")
                expect(p.temp.truncatingRemainder(dividingBy: 0.5) == 0, "0.5° 步进")
            }
        }
        // 1 个采信桶 → nil（按钮禁用语义）
        var q1 = ThermalLearn()
        for _ in 0..<5 { q1.record(temp: 70, percent: 50) }
        expect(ThermalLearn.freezeCurve(from: q1.learnedPoints(), baseCurve: base) == nil,
               "单采信桶不可冻结")
        // 0 个 → nil
        expect(ThermalLearn.freezeCurve(from: [], baseCurve: base) == nil, "空表不可冻结")
    }

    // —— decisionTrace 下发：AI 模式有值、非 AI 模式 nil ——
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .ai, aiTargetTemp: 76, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 78); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        engine.beat()
        var st = ConfigStore.loadStatus()
        expect(st?.decisionTrace != nil, "AI 模式透镜在场")
        if let t = st?.decisionTrace {
            expect(t.target == 76 && t.temp == 78, "目标/温度 \(String(describing: t.target))/\(String(describing: t.temp))")
            expect(t.error == 2, "误差 = temp−target")
        }
        // learnMap 在场（学习未发生时可为空数组或 nil——看节流初值：首拍样本 0 != -1 → 快照生成）
        expect(st?.learnMap != nil, "learnMap 字段在场（AI 模式）")
        // 非亮 AI 模式 → 两字段 nil
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
        clock.advance(3)
        engine.beat()
        st = ConfigStore.loadStatus()
        expect(st?.decisionTrace == nil, "curve 模式透镜 nil")
        expect(st?.learnMap == nil, "curve 模式 learnMap nil")
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
    }

    // —— learnMap 节流：样本不变时快照复用（同一实例、不重复生成）——
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .ai, aiTargetTemp: 76, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 78); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        // F8 修复后 timestamp 走注入时钟——status.json 写盘节流语义可被直接观察
        var snapshots: [[Double]?] = []
        for _ in 0..<6 {
            engine.beat()
            clock.advance(3)
            if let st = ConfigStore.loadStatus(), let m = st.learnMap {
                snapshots.append(m.map(\.percent))
            } else {
                snapshots.append(nil)
            }
        }
        // 节流语义：快照内容只随样本总数变化。恒定温度 78° 是稳态 → 学习门通过、
        // 样本逐拍增长（[0,0,0,1,1,1]：前 3 拍是 prevTemp==nil 等门未开），快照正确跟进；
        // 锁的是"无新样本的拍不重算"——把最后一拍的 map 内容与首拍之后到样本变化前的一致性对比
        expect(snapshots.first ?? nil != nil, "首拍生成快照")
        // 前缀稳定性：连续相同样本数区段内，快照内容必须逐字节相同（复用而非重算）
        var ok = true
        var i = 0
        let seq = snapshots.map { $0 ?? [] }
        while i < seq.count {
            var j = i
            while j + 1 < seq.count, seq[j + 1].count == seq[i].count, !seq[i].isEmpty { j += 1 }
            if j > i, Set(seq[i...j]).count > 1 { ok = false }
            i = j + 1
        }
        expect(ok, "相同样本数区段内快照逐拍复用（不重算）")
        // 快照最终反映学习进展：样本增长后非空
        expect(seq.last?.isEmpty == false, "学习发生后 learnMap 非空")
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
    }
}

// MARK: - v3.8 兑现轮：D 项 dt 账本 + 硬件画像 + 存活去抖（EVOLUTION R8）

func testDTLedger() {
    group("v3.8 D 项 dt 账本")

    // —— record() 分桶：边界 1.5s / 4.5s，时长与 |P|/|D| 各自累计（4.0.1 起独立 DTLedgerState） ——
    do {
        var led = DTLedgerState()
        let t0 = Date(timeIntervalSince1970: 700_000_000)
        led.record(temp: 76, output: 40, seconds: 1.0, dDelta: -2, pDelta: 1, slopeRate: -2.0, now: t0)     // fast
        led.record(temp: 77, output: 41, seconds: 1.4, dDelta: 3, pDelta: -1, slopeRate: 3.0, now: t0)      // fast（<1.5）
        led.record(temp: 78, output: 42, seconds: 3.0, dDelta: 1.5, pDelta: 2, slopeRate: 0.5, now: t0)     // nominal
        led.record(temp: 79, output: 43, seconds: 10.0, dDelta: -1, pDelta: 0, slopeRate: -0.1, now: t0)    // slow
        guard let fast = led.fast, let nom = led.nominal, let slow = led.slow else {
            expect(false, "四拍后三桶全部建立（fast=\(String(describing: led.fast)) nom=\(String(describing: led.nominal)) slow=\(String(describing: led.slow))）")
            return
        }
        expectEqual(fast.samples, 2, "快拍样本数")
        expectClose(fast.seconds, 2.4, 1e-9, "快拍时长累计")
        expectClose(fast.dAbsSum, 5, 1e-9, "|D| 绝对值累计（1.5→0 无符号吞噬）")
        expectClose(nom.pAbsSum, 2, 1e-9, "标称桶 |P|")
        expectEqual(slow.samples, 1, "长拍样本数")
        // 4.1-A3 斜率权重：Σ|slopeRate|·dt，只认 PD 拍
        expectClose(fast.slopeWeightedSum, 2.0*1.0 + 3.0*1.4, 1e-9, "快拍斜率权重累计")
        expectClose(nom.slopeWeightedSum, 1.5, 1e-9, "标称斜率权重累计")
        expectClose(led.totalSeconds, 15.4, 1e-9, "受控总时长（A2 口径的账本底数）")
        expectEqual(led.startedAt, t0, "startedAt 用注入时钟（P7）")

        // nil 增量（首拍播种/空闲交还拍）：入时长分布，增量记 0，斜率权重不混入
        var led2 = DTLedgerState()
        led2.record(temp: 76, output: 30, seconds: 3.0, dDelta: nil, pDelta: nil, slopeRate: 0.5, now: t0)
        expect(led2.nominal?.samples == 1 && led2.nominal?.dAbsSum == 0,
               "nil 增量入桶但 |D| 记 0")
        expect(led2.nominal?.slopeWeightedSum == 0, "非 PD 拍不计斜率权重")
        // 死区拍（dDelta=0 但斜率非零）：同样不计权重——I_D 的分子分母必须同源
        led2.record(temp: 77, output: 31, seconds: 3.0, dDelta: 0, pDelta: 2, slopeRate: 0.05, now: t0)
        expect(led2.nominal?.samples == 2 && led2.nominal?.slopeWeightedSum == 0,
               "死区拍不计斜率权重（I_D 分子分母同源）")

        // 非有限增量防御：坏值不入账，样本照记（账本永不因坏值失真）。
        // 前两拍累计：dAbsSum=0（nil+死区），pAbsSum=2（死区拍合法 pDelta=2）
        led2.record(temp: 77, output: 31, seconds: 3.0, dDelta: .nan, pDelta: .infinity, slopeRate: .nan, now: t0)
        expect(led2.nominal?.samples == 3, "非有限增量仍计样本")
        expect(led2.nominal?.dAbsSum == 0 && led2.nominal?.pAbsSum == 2,
               "非有限增量对 |P|/|D| 累计零贡献")
        // 守卫同源：坏温度/坏时长整拍不入账（与评测 record 同一守卫）
        var led3 = DTLedgerState()
        led3.record(temp: .nan, output: 40, seconds: 3.0, dDelta: 1, pDelta: 1, slopeRate: 1, now: t0)
        led3.record(temp: 76, output: 40, seconds: 0, dDelta: 1, pDelta: 1, slopeRate: 1, now: t0)
        expect(led3.isEmpty, "坏温度/零时长整拍不入账")
    }

    // —— 读出侧防御：垃圾解码（合法有限巨值/负值）钳位（P3 同源） ——
    do {
        struct Wrapper: Codable { let b: DTermLedgerBucket }
        let json = #"{"b":{"samples":-5,"seconds":1e308,"dAbsSum":-1e308,"pAbsSum":3}}"#
        let w = try! JSONDecoder().decode(Wrapper.self, from: Data(json.utf8))
        expectEqual(w.b.samples, 0, "负样本数归 0")
        expect(w.b.seconds == 1e9 && w.b.dAbsSum == 0,
               "正有限巨值钳到上限 1e9、负值归 0（得 \(w.b.seconds)/\(w.b.dAbsSum)）")
        expectEqual(w.b.pAbsSum, 3, "合法值保留")
        expectEqual(w.b.slopeWeightedSum, 0, "新字段缺省 0（legacy 桶兼容）")
        // 缺字段桶（半截 JSON）不炸
        let partial = try! JSONDecoder().decode(Wrapper.self, from: Data(#"{"b":{"samples":2}}"#.utf8))
        expectEqual(partial.b.samples, 2, "半截桶可解码")
        expect(partial.b.seconds == 0, "缺时长默认 0")
        // slopeWeightedSum 巨值同样钳位
        let sw = try! JSONDecoder().decode(Wrapper.self, from: Data(
            #"{"b":{"samples":1,"seconds":1,"dAbsSum":1,"pAbsSum":1,"slopeWeightedSum":-1e308}}"#.utf8))
        expect(sw.b.slopeWeightedSum == 0, "负斜率权重归 0")
    }

    // —— 向后兼容（4.0.1 双向）——
    do {
        // 旧版 ai-metrics.json（含 v3.8 账本字段）：新结构忽略未知键照常解码
        let old = #"{"targetTemp":76,"activeSeconds":10,"sampleCount":2,"temperatureSum":150,"temperatureSquaredSum":11252,"peakTemp":80,"maxOvershoot":4,"highTempSeconds":0,"outputSum":80,"outputChangeCount":1,"outputChangeMagnitude":10,"dtLedgerFast":{"samples":3,"seconds":3,"dAbsSum":9,"pAbsSum":4},"updatedAt":700000000.0}"#
        let m = try! JSONDecoder().decode(AIControlMetrics.self, from: Data(old.utf8))
        expect(m.sampleCount == 2, "旧 JSON（带遗留账本键）解码不炸、键被忽略")
        // 评测指标往返（已无账本字段）
        var m2 = AIControlMetrics(targetTemp: 76)
        m2.record(temp: 80, output: 50, seconds: 1.0, dDelta: 2, pDelta: 1)
        let data = try! JSONEncoder().encode(m2)
        let back = try! JSONDecoder().decode(AIControlMetrics.self, from: data)
        expectEqual(back, m2, "评测指标完整往返")
        // 独立账本往返：startedAt/slopeWeightedSum 全保留
        var led = DTLedgerState()
        let t0 = Date(timeIntervalSince1970: 700_000_000)
        led.record(temp: 76, output: 40, seconds: 1.0, dDelta: -2, pDelta: 1, slopeRate: -2, now: t0)
        let ledBack = try! JSONDecoder().decode(DTLedgerState.self, from: try! JSONEncoder().encode(led))
        expectEqual(ledBack, led, "dt-ledger 独立往返（含 startedAt/斜率权重）")
    }

    // —— 控制器增量转述：dt=1s 快拍 vs dt=3s 标称的 D 每拍增量（理论上同 slopeRate 时相等：
    //      dDelta = kD·slope·(1/dtNom)，slope=slopeRate·dt → dDelta=3·kD·slopeRate 与 dt 无关；
    //      每秒贡献才差 3 倍——这正是账本要用真机数据裁决的问题） ——
    do {
        let dts: [Double] = [1.0, 3.0]
        var rates: [Double] = []
        for dt in dts {
            var ai = AIController()
            ai.tuning.targetTemp = 76
            ai.tuning.comfortBand = 0   // 放开 P 项（大误差）
            _ = ai.step(temp: 76, dt: 3.0)          // 播种拍
            _ = ai.step(temp: 76 + 0.6 * dt, dt: dt) // 每秒 +0.6° 的爬升（超死区）
            guard let deltas = ai.lastAppliedDeltas else {
                expect(false, "主路径拍有增量转述（dt=\(dt) idleReleased=\(ai.idleReleased)）")
                return
            }
            expectClose(deltas.slopeRate, 0.6, 1e-9, "增量转述携带原始斜率（4.1-A3 斜率权重数据源）")
            let d = deltas.d
            rates.append(d / dt)                     // 每秒 |D| 推力
        }
        expectClose(rates[0] / rates[1], 3.0, 1e-9,
                    "D 每秒推力快拍/标称 = 3（1/dtNom 漂移的解析复核）")
        // P 项每秒恒定（基线校准的解析依据）：pDelta/dt = kP·error/3
        guard let p1sPair: (Double, Double) = {
            var ai3 = AIController(); ai3.tuning.targetTemp = 76; ai3.tuning.comfortBand = 0
            _ = ai3.step(temp: 76, dt: 3.0)
            _ = ai3.step(temp: 78, dt: 1.0)   // error=2，output 低不饱和
            guard let d3 = ai3.lastAppliedDeltas else { return nil }
            var ai4 = AIController(); ai4.tuning.targetTemp = 76; ai4.tuning.comfortBand = 0
            _ = ai4.step(temp: 76, dt: 3.0)
            _ = ai4.step(temp: 78, dt: 3.0)
            guard let d4 = ai4.lastAppliedDeltas else { return nil }
            return (d3.p / 1.0, d4.p / 3.0)
        }() else {
            expect(false, "P 路径增量转述缺失")
            return
        }
        expectClose(p1sPair.0, p1sPair.1, 1e-9, "P 每秒贡献与 dt 无关（kP·error/3）")
    }

    // —— 引擎级：AI 拍经账本通道入账（step/record 同拍对齐，不双计不漏计；
    //      4.0.1 起落 dt-ledger.json，生命周期与评测指标解耦） ——
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .ai, aiTargetTemp: 76, envCompensation: false))
        let smc = makeFanSMC(); smc.set("Tp01", 78); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        // 连续温升（每拍 +0.6°·3s → 超 D 死区），7 拍全部走主路径。
        // 60s 节流落盘：21s < 60s，须走 shutdownSave 验证持久化链路
        for i in 0..<7 {
            smc.set("Tp01", 78 + 0.6 * Double(i))
            clock.advance(3)
            engine.beat()
        }
        engine.shutdownSave()
        let led = ConfigStore.loadDTLedger()
        guard let led, let nom = led.nominal else {
            expect(false, "引擎拍入账（ledger=\(led != nil) nom=\(String(describing: led?.nominal))）")
            for d in envDirs { try? FileManager.default.removeItem(at: d) }
            FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
            return
        }
        let m = ConfigStore.loadAIMetrics()
        expect((m?.sampleCount ?? 0) >= 5, "引擎拍入了评测账本（得 \(m?.sampleCount ?? 0)）")
        expect(nom.samples >= 5, "3s 拍入标称桶（得 \(nom.samples)）")
        expect(nom.dAbsSum > 0, "温升段 D 增量有实际入账")
        expect(nom.slopeWeightedSum > 0, "斜率权重随 PD 拍入账（4.1-A3）")
        // 账本完备性契约：每个入账样本恰好落进唯一桶（首拍 actualInterval=0 被
        // record 守卫跳过，故不能假设 sampleCount-1；锁的是桶边界无缝）
        let bucketSum = (led.fast?.samples ?? 0) + nom.samples + (led.slow?.samples ?? 0)
        expectEqual(bucketSum, m?.sampleCount ?? -1, "分桶样本数总和 = 总样本数")

        // 4.1-A1 核心回归：目标档位切换（评测指标重置路径）不清账本
        ConfigStore.saveConfig(FanConfig(mode: .ai, aiTargetTemp: 72, envCompensation: false))
        clock.advance(3); engine.beat()
        clock.advance(3); engine.beat()
        // 差分断言：评测账本已随档位切换重置（sampleCount 回到个位数），
        // dt 账本保留且继续增长——两个生命周期从此分道
        expect(engine.aiMetrics.sampleCount <= 2,
               "档位切换后评测指标已重置（sampleCount=\(engine.aiMetrics.sampleCount)）")
        expect((engine.dtLedger.nominal?.samples ?? 0) > nom.samples,
               "档位切换后 dt 账本保留且增长（nominal=\(engine.dtLedger.nominal?.samples ?? 0) vs \(nom.samples)）")
        engine.shutdownSave()
        let ledOnDisk = ConfigStore.loadDTLedger()
        expect(ledOnDisk?.nominal?.samples == engine.dtLedger.nominal?.samples,
               "档位切换后账本照常落盘")
        // 4.1-A1 核心回归：重启（新引擎）保留账本
        let engine2 = makeEngine(smc: smc, clock: clock, collector: col)
        expect(engine2.dtLedger.nominal?.samples == engine.dtLedger.nominal?.samples,
               "重启后账本从 dt-ledger.json 恢复")
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
    }
}

// MARK: - 4.1-A3：dt 账本选择偏差复现（P 校准线前提证伪的仿真判据，EVOLUTION R17）

/// 引擎自适应调度的仿真近似（computeNextInterval 的桶相关骨架）：
/// 温差 >3°/拍 → 1s 快拍；>1° → 3s 标称；其余 → 10s 长拍
private func simulatedNextInterval(prevRaw: Double, raw: Double) -> Double {
    let change = abs(raw - prevRaw)
    if change > 3 { return 1 }
    if change > 1 { return 3 }
    return 10
}

func testDTLedgerSelectionBias() {
    group("dt 账本选择偏差复现(4.1-A3)")
    // 预注册判据（EVOLUTION R17，先于运行定稿）：
    //   引擎自适应调度骨架（温差>3°→1s / >1°→3s / 其余 10s）+ 守卫 episode
    //   （SSD 拷贝式 1s 轮询窗，真机快拍秒的主要来源）跑 VirtualMachine 闭环，
    //   按引擎语义入账。锁定两个结构契约：
    //   ① I_D = dAbsSum/slopeWeightedSum（斜率归一 D 强度）快/标称比 ≈ 3.0 =
    //      纯 dt 效应——工具有效性契约：slopeWeightedSum 把原始比里的斜率选择
    //      效应完整剥离；
    //   ② P 每秒基线跨桶不等 = 桶间 operating regime 不同的结构性后果
    //      （长拍≈舒适区 clampedError=0 → P≈0；快拍陡爬≈输出饱和 anti-windup
    //      跳 P → P≈0；标称=主动控温 → P>0）——"三桶校准线应相等"前提对分桶
    //      数据结构性不成立，P 校准线退役（真机 4.33/2.68/0.66 同理解释）。
    //   若 ① 偏离 3.0 过远或 ② 反转（P 线相等）→ 工具或归因有问题，禁止进入裁决。
    do {
        var vm = VirtualMachine()
        var ai = AIController()
        ai.tuning.targetTemp = 76
        var ctrl = FanCurveController()
        var led = DTLedgerState()
        var dt: Double = 3
        var t = 0.0
        for i in 0..<3000 {
            // 负载：45W 基础 + 15W 正弦 + 8W 阶跃；守卫 episode（每 500 拍 50 拍）
            // +20W 模拟 SSD 拷贝期——1s 轮询窗，真机快拍秒的主要来源
            let episode = (i % 500) < 50
            let power = 45 + 15 * sin(Double(i) / 100.0) + ((i / 200) % 2 == 0 ? 8 : 0)
                + (episode ? 20 : 0)
            let beatDt: Double = episode ? 1 : dt
            let rawBefore = vm.temp
            guard let o = ai.step(temp: vm.temp, learned: nil, powerWatts: power, dt: beatDt) else {
                // 空闲交还拍：引擎评测门不入账（targetPercent nil）——语义对齐
                vm.step(power: power, percent: 0, dt: beatDt)
                dt = simulatedNextInterval(prevRaw: rawBefore, raw: vm.temp)
                t += beatDt
                continue
            }
            let applied = ctrl.slew(target: o, force: false, hysteresis: 4)
            vm.step(power: power, percent: applied, dt: beatDt)
            let deltas = ai.lastAppliedDeltas
            led.record(temp: vm.temp, output: o, seconds: beatDt,
                       dDelta: deltas?.d, pDelta: deltas?.p,
                       slopeRate: deltas?.slopeRate,
                       now: Date(timeIntervalSince1970: t))
            dt = simulatedNextInterval(prevRaw: rawBefore, raw: vm.temp)
            t += beatDt
        }
        // 桶覆盖：三类拍都必须有实质样本（调度骨架在跑）
        expect((led.fast?.seconds ?? 0) > 30, "快拍桶有实质覆盖（\(led.fast?.seconds ?? 0)s）")
        expect((led.nominal?.seconds ?? 0) > 60, "标称桶有实质覆盖（\(led.nominal?.seconds ?? 0)s）")
        expect((led.slow?.seconds ?? 0) > 300, "长拍桶有实质覆盖（\(led.slow?.seconds ?? 0)s）")
        expect((led.fast?.slopeWeightedSum ?? 0) > 0, "快拍斜率权重在账（4.1-A3 工具在跑）")
        // 契约 ①：I_D 快/标称比 = 纯 dt 效应（当前律理论值 3.0；死区发生率差异允许 ±15%）
        guard let iFast = led.fast?.dIntensity, let iNom = led.nominal?.dIntensity, iNom > 0 else {
            expect(false, "I_D 可读（fast=\(String(describing: led.fast?.dIntensity)) nom=\(String(describing: led.nominal?.dIntensity))）")
            return
        }
        print(String(format: "  [A3 拆解] D 原始比 %.2f | I_D 斜率归一比 %.2f（dt 效应理论值 3.0）",
                     (led.fast!.dRatePerSecond ?? 0) / max(led.nominal!.dRatePerSecond ?? 1e-9, 1e-9),
                     iFast / iNom))
        expect(iFast / iNom > 2.9 && iFast / iNom < 3.1,
               "斜率归一剥离 dt 效应：I_D 比 = 3.0（同桶同 dt 下精确；得 \(String(format: "%.3f", iFast / iNom))）")
        // 契约 ②：P 基线跨桶结构性不等（regime 不同），"校准线"前提退役
        let pRates = [led.fast?.pRatePerSecond ?? 0,
                      led.nominal?.pRatePerSecond ?? 0,
                      led.slow?.pRatePerSecond ?? 0]
        let pMax = pRates.max() ?? 0
        let pMin = pRates.min() ?? 0
        print(String(format: "  [A3 复现] P_fast=%.2f P_nom=%.2f P_slow=%.2f（真机 4.33/2.68/0.66）",
                     pRates[0], pRates[1], pRates[2]))
        expect(pMax > 0 && (pMin == 0 || pMax / pMin > 2),
               "P 基线跨桶结构性不等复现（max=\(pMax) min=\(pMin)）")
    }
}

// MARK: - 4.1-E：D 项秒基危害测试（预注册裁决 EVOLUTION R17/R19；开关默认 false = 生产零变化）

/// 引擎调度骨架下的闭环危害对比（负载 schedule 两律完全一致，VirtualMachine 确定性）
private func runSecondsBaseHarm(secondsBase: Bool) -> (maxO: Double, changes: Int, reversals: Int, rms: Double, beats: Int) {
    var vm = VirtualMachine()
    var ai = AIController()
    ai.tuning.targetTemp = 76
    ai.tuning.dSecondsBase = secondsBase
    var ctrl = FanCurveController()
    var dt: Double = 3
    var prevApplied = 0.0
    var prevDeltaSign = 0
    var maxO = 0.0, sumSq = 0.0
    var changes = 0, reversals = 0, beats = 0
    for i in 0..<3000 {
        // 与 A3 复现测试同源：45W 基础 + 15W 正弦 + 8W 阶跃 + 守卫 episode（1s 快拍窗）
        let episode = (i % 500) < 50
        let power = 45 + 15 * sin(Double(i) / 100.0) + ((i / 200) % 2 == 0 ? 8 : 0) + (episode ? 20 : 0)
        let beatDt: Double = episode ? 1 : dt
        if let o = ai.step(temp: vm.temp, learned: nil, powerWatts: power, dt: beatDt) {
            let applied = ctrl.slew(target: o, force: false, hysteresis: 4)
            let d = applied - prevApplied
            if abs(d) >= 3 { changes += 1 }
            let sign = d > 0.01 ? 1 : (d < -0.01 ? -1 : 0)
            if sign != 0, prevDeltaSign != 0, sign != prevDeltaSign { reversals += 1 }
            if sign != 0 { prevDeltaSign = sign }
            prevApplied = applied
            vm.step(power: power, percent: applied, dt: beatDt)
            maxO = max(maxO, vm.temp - 76)
            sumSq += vm.temp * vm.temp
            beats += 1
        } else {
            vm.step(power: power, percent: 0, dt: beatDt)
        }
        dt = simulatedNextInterval(prevRaw: vm.temp, raw: vm.temp)
    }
    return (maxO, changes, reversals, (sumSq / Double(max(beats, 1))).squareRoot(), beats)
}

func testDTSecondsBaseHarm() {
    group("D 项秒基危害测试(4.1-E)")
    // 预注册（EVOLUTION R19，先于运行定稿）：
    //   ① 等价性门槛（R17 规则原文）：纯 3s 拍下现行律与秒基律输出逐拍严格相等——
    //      秒基只允许改变快拍/长拍的 dt 剖面，不允许改标称行为。
    //   ② 危害阈值（触发"改秒基"的充分条件，任一）：现行律相对秒基——
    //      过冲 +1.5° 以上 / 调速次数 +20% 以上 / 方向翻转 +50% 以上。
    //      三条都不满足 = 无实质危害 → 议题关闭（账本攒满后仅形式确认占比门槛）。
    //      反向（秒基更差）同样保持现行律——不为精致而改控制律。
    // ① 纯 3s 拍严格等价
    do {
        var vmA = VirtualMachine(), vmB = VirtualMachine()
        var aiA = AIController(), aiB = AIController()
        aiA.tuning.targetTemp = 76; aiB.tuning.targetTemp = 76
        aiB.tuning.dSecondsBase = true
        var ctrlA = FanCurveController(), ctrlB = FanCurveController()
        var diverged = -1
        for i in 0..<300 {
            let power = 45 + 15 * sin(Double(i) / 100.0) + ((i / 200) % 2 == 0 ? 8 : 0)
            let oA = aiA.step(temp: vmA.temp, learned: nil, powerWatts: power, dt: 3)
            let oB = aiB.step(temp: vmB.temp, learned: nil, powerWatts: power, dt: 3)
            let aA = oA.map { ctrlA.slew(target: $0, force: false, hysteresis: 4) } ?? 0
            let aB = oB.map { ctrlB.slew(target: $0, force: false, hysteresis: 4) } ?? 0
            if diverged < 0, abs(aA - aB) > 1e-9 { diverged = i }
            vmA.step(power: power, percent: aA, dt: 3)
            vmB.step(power: power, percent: aB, dt: 3)
        }
        expect(diverged < 0, "纯 3s 拍两律逐拍严格等价（首分岐拍=\(diverged)）")
    }
    // ② 混合 dt（自适应调度 + 守卫 1s 窗）闭环危害对比
    do {
        let cur = runSecondsBaseHarm(secondsBase: false)
        let sec = runSecondsBaseHarm(secondsBase: true)
        expect(cur.beats == sec.beats, "两律经历同拍数（\(cur.beats) vs \(sec.beats)）")
        print(String(format: "  [E 对比] 现行: 过冲 +%.1f° 调速 %d 翻转 %d RMS %.2f | 秒基: 过冲 +%.1f° 调速 %d 翻转 %d RMS %.2f",
                     cur.maxO, cur.changes, cur.reversals, cur.rms,
                     sec.maxO, sec.changes, sec.reversals, sec.rms))
        // 预注册危害阈值（任一越界 = 触发改秒基）
        expect(cur.maxO <= sec.maxO + 1.5,
               "过冲无实质危害：现行 \(String(format: "%.2f", cur.maxO)) ≤ 秒基 \(String(format: "%.2f", sec.maxO)) + 1.5")
        expect(Double(cur.changes) <= Double(sec.changes) * 1.2,
               "调速次数无实质危害：现行 \(cur.changes) ≤ 秒基 \(sec.changes) × 1.2")
        expect(Double(cur.reversals) <= Double(sec.reversals) * 1.5 + 2,
               "方向翻转无实质危害：现行 \(cur.reversals) ≤ 秒基 \(sec.reversals) × 1.5 + 2")
    }
}

func testHardwareProfile() {
    group("v3.8 硬件画像")

    // —— 字段往返 + 读出侧防御 ——
    do {
        let hp = HardwareProfile(
            modelID: "Mac16,7", chipName: "Apple M4 Pro", osVersion: "26.1",
            fanCount: 2,
            sensorCounts: .init(cpu: 6, gpu: 2, nand: 1, batt: 2, palm: 1, heatsink: 2, other: 8),
            hasPowerKey: true, collectedAt: Date(timeIntervalSince1970: 700_000_000))
        let back = try! JSONDecoder().decode(HardwareProfile.self,
                                             from: try! JSONEncoder().encode(hp))
        expectEqual(back, hp, "画像完整往返")
        expect(back.oneLine.contains("Mac16,7") && back.oneLine.contains("风扇x2"),
               "一行摘要含机型/风扇数")

        // 垃圾域钳位：越界 fanCount/超长字符串/缺字段
        let garbage = #"{"fanCount":99999,"modelID":"M1","chipName":"AAABBB","hasPowerKey":"yes","collectedAt":700000000.0}"#
        // fanCount=99999 出界归 0；hasPowerKey 是 Bool 类型不匹配 → decode 抛错走 ?? 默认
        let g = try! JSONDecoder().decode(HardwareProfile.self, from: Data(garbage.utf8))
        expectEqual(g.fanCount, 0, "越界 fanCount 归 0")
        let long = HardwareProfile(modelID: String(repeating: "X", count: 500), chipName: nil,
                                   osVersion: nil, fanCount: 1,
                                   sensorCounts: .init(cpu: 0, gpu: 0, nand: 0, batt: 0, palm: 0,
                                                       heatsink: 0, other: 0),
                                   hasPowerKey: false, collectedAt: Date())
        let lback = try! JSONDecoder().decode(HardwareProfile.self,
                                              from: try! JSONEncoder().encode(long))
        expectEqual(lback.modelID?.count, 128, "超长 modelID 截断到 128")
    }

    // —— DaemonStatus 载体：旧 status.json（无画像字段）解码 nil；新字段显式赋值 ——
    do {
        let old = """
        {"sensors":{"cpuDie":70,"gpuDie":60},"mode":"curve","appliedPercent":40,
         "fans":[{"id":0,"actualRPM":2000,"targetRPM":2000,"minRPM":1200,"maxRPM":5000}],
         "timestamp":700000000.0}
        """
        let st = try! JSONDecoder().decode(DaemonStatus.self, from: Data(old.utf8))
        expect(st.hardwareProfile == nil, "旧 status 无画像字段 → nil")
        var st2 = st
        st2.hardwareProfile = HardwareProfile(
            modelID: "Mac16,7", chipName: "Apple M4 Pro", osVersion: "26.1", fanCount: 2,
            sensorCounts: .init(cpu: 6, gpu: 2, nand: 1, batt: 2, palm: 1, heatsink: 2, other: 8),
            hasPowerKey: true, collectedAt: Date(timeIntervalSince1970: 700_000_000))
        let back = try! JSONDecoder().decode(DaemonStatus.self,
                                             from: try! JSONEncoder().encode(st2))
        expect(back.hardwareProfile != nil && back.hardwareProfile!.fanCount == 2,
               "新 status 带画像往返（F9 教训：字段必须真的被写进 JSON）")
    }

    // —— 引擎 init 采集一次并随 status 下发（MockSMC 真实链路） ——
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve))
        let smc = makeFanSMC(); smc.set("Tp01", 65)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        expect(engine.hardwareProfile != nil, "引擎 init 产出画像")
        expect(engine.hardwareProfile?.fanCount == 1, "MockSMC 单风扇计数")
        expect(engine.hardwareProfile?.sensorCounts.cpu ?? 0 >= 1, "Tp01 归 CPU 传感器")
        clock.advance(1)
        engine.beat()
        let st = ConfigStore.loadStatus()
        expect(st?.hardwareProfile != nil, "status.json 携带画像")
        expectEqual(st?.hardwareProfile?.modelID, engine.hardwareProfile?.modelID,
                    "status 与引擎内存画像一致")
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
    }
}

func testAliveDebouncer() {
    group("v3.8 存活去抖")

    // 初始死：死观测不翻转出假活
    var d = AliveDebouncer()
    expect(!d.update(observedAlive: false), "初始死 + 死观测 = 死")
    expect(!d.update(observedAlive: false), "连续死观测保持死")

    // 上线立即生效（快恢复）
    expect(d.update(observedAlive: true), "死 → 一次活观测立即上线")
    expect(d.alive && d.deadStreak == 0, "上线清零连死计数")

    // 下线需连续 2 次死观测：单次读失败/rename 竞态不闪断
    expect(d.update(observedAlive: false), "第 1 次死观测：宽限保持活")
    expect(d.alive, "宽限期内 alive 不翻转")
    expect(!d.update(observedAlive: false), "第 2 次死观测：宣布下线")

    // 宽限期内恢复上线：计数归零
    expect(d.update(observedAlive: true), "宽限期内复活")
    _ = d.update(observedAlive: false)
    expect(d.update(observedAlive: true), "1 死 + 1 活：不判死")
    expect(d.alive && d.deadStreak == 0, "复活后计数干净")

    // 计数封顶：长死期不无限增长
    _ = d.update(observedAlive: false)
    for _ in 0..<1000 { _ = d.update(observedAlive: false) }
    expectEqual(d.deadStreak, AliveDebouncer.deadThreshold, "死计数封顶")
    expect(!d.alive, "长死期判定稳定")
}


// MARK: - 4.0 B1 冷却能力门控：无风扇（passive）机器

// R43：多风扇机器的"部分读失败"钉住面。allStates 跳过读失败的风扇（Ac/Tg 非有限、
// Mn/Mx 读抛错），而写循环只遍历 fanStates——被跳过的那把就此停在最后一次强制目标上
//（F{n}Md=1 + 过期 Tg），系统调度对它失效，且没有任何机制把它要回来：writeHealth 只看
// 写出去的那几把（全成功）、feedbackHealth 只看 fanStates（它不在名单里），92°C 兜底之前
// 一路静默；status.fans 只列可读风扇，双风扇机器在 UI/诊断包里长得跟单风扇机器一样。
// 锁六条：① 失联满 6s 即交还、每轮只写一次；② 恢复后再失联要重新交还；
// ③ FNum 虚报（键整体不存在）只试一次不刷日志；④ 健康机器（含单风扇）零误伤；
// ⑤ 抖动键不处置（去抖）；⑥ 交还写失败出声一次；⑦ 唤醒后仍失联能补交还。
// R46：变化感知的**字段覆盖门**。这个 bug 反复出现：`learnEnvelopeGap`（v3.6）、
// `calibrating`（4.0 审查）、`daemonVersion`（R38）都曾被"写进 status 却没进
// statusChangeSummary"——字段变了而摘要没变 → 那一拍不落盘，App/fanprobe 最多陈旧 10s，
// 本地与 CI 全绿。逐字段手写断言只能治当时那一个，故改成通用门：
// 造一份"字段尽量填满"的 A 与一份"取值全都不同"的 B，对每个 JSON 键单独把 A 换成 B 的值，
// 重新解码后**摘要必须变**；不该变的键必须写进 summaryFree 并给理由。
// 新增字段若忘了进摘要 → 这里直接红；B 与 A 某键取值相同 → 判"未真正差分"（防空跑）。
// R78：后台空转告警的**双端 schema 同源门** + 垃圾 Codable 池回归。
//
// 背景：spinwatch 是独立的 Python 哨兵（~/bin/spinwatch），清风读它写的
// ~/.spinwatch/alerts.json。两侧唯一契约就是 JSON 键名 —— 这种跨语言契约最容易
// R79：「占用」页的进程中文辨识门。此前该页直接显示进程可执行名（WindowServer /
// swift-frontend / 抖音 Helper (Renderer)），日常用户看不出"哪个软件在吃机器"。
// 本门钉住四件事：helper → 归属 App 的中文名、系统进程经对照表翻中文、
// 角色词说明"是哪个部分"、**认不出绝不猜**（回落原英文名，不编造）。
func testProcessIdentity() {
    group("进程中文辨识(R79)")

    // —— helper → 归属 App：Electron/Chromium 系的真实布局 ——
    // /Applications/抖音.app/Contents/Frameworks/抖音 Helper (Renderer).app/Contents/MacOS/<exe>
    // 用户要看到的是"抖音"，不是"抖音 Helper (Renderer)"这种内部构件名
    let douyinHelper = "/Applications/抖音.app/Contents/Frameworks/抖音 Helper (Renderer).app/Contents/MacOS/抖音 Helper (Renderer)"
    let d1 = ProcessIdentity.detail(executable: douyinHelper)
    expectEqual(d1.app, "抖音", "Electron helper → 归属 App 中文名")
    expectEqual(d1.role, "渲染进程", "并说明它是这个软件的哪个部分")
    expectEqual(ProcessIdentity.displayName(executable: douyinHelper), "抖音",
                "displayName 走同一辨识（过热通知也用它）")

    // 主程序路径（Contents/MacOS/<exe>）同样归属 App
    let dMain = ProcessIdentity.detail(executable: "/Applications/抖音.app/Contents/MacOS/抖音")
    expectEqual(dMain.app, "抖音", "App 主程序 → 同名")
    expectEqual(dMain.role, nil, "主程序没有角色词（不硬造）")

    // 无中文 DisplayName 的通用 App：回落 bundle 名
    let en = ProcessIdentity.detail(executable: "/Applications/TextEdit.app/Contents/MacOS/TextEdit")
    expectEqual(en.app, "TextEdit", "无中文 DisplayName 时回落 bundle 名")

    // —— 系统进程走对照表（这些没有 Info.plist 可读）——
    expectEqual(ProcessIdentity.displayName(executable: "/usr/sbin/WindowServer"), "窗口服务器（屏幕合成）",
                "WindowServer → 对照表中文")
    expectEqual(ProcessIdentity.displayName(executable: "/usr/sbin/coreaudiod"), "音频服务",
                "coreaudiod → 对照表中文")
    expectEqual(ProcessIdentity.detail(executable: "/usr/sbin/coreaudiod").role, nil,
                "系统进程无角色词")
    expectEqual(ProcessIdentity.displayName(executable: "/usr/sbin/locationd"), "定位服务",
                "守护进程也在表内")

    // —— 认不出绝不猜：回落原英文名，不编中文 ——
    let weird = "/usr/local/bin/some-obscure-tool-9x"
    expectEqual(ProcessIdentity.displayName(executable: weird), "some-obscure-tool-9x",
                "查不到就回落原名（用户可读 > 编造）")
    expectEqual(ProcessIdentity.detail(executable: weird).role, nil, "无名角色词不硬造")

    // —— 边界 ——
    expectEqual(ProcessIdentity.displayName(executable: ""), "系统进程", "空路径不给空串")
    expectEqual(ProcessIdentity.displayName(executable: "   "), "系统进程", "全空白同")
    // 非 / 开头（相对名）：对不上路径形态就走对照表/原名，不得崩
    expectEqual(ProcessIdentity.detail(executable: "locationd").app, "定位服务",
                "相对名也能命中对照表")
    // 角色词表覆盖 Electron 常见构件
    let gpu = ProcessIdentity.detail(executable: "/Applications/Hermes.app/Contents/Frameworks/Hermes Helper (GPU).app/Contents/MacOS/Hermes Helper (GPU)")
    expectEqual(gpu.app, "Hermes", "任意外层 App 名如实取（无中文就用原名）")
    expectEqual(gpu.role, "图形进程", "GPU helper → 图形进程")
    let crash = ProcessIdentity.detail(executable: "/Applications/X.app/Contents/Frameworks/crashpad_handler.app/Contents/MacOS/crashpad_handler")
    expectEqual(crash.role, "崩溃上报进程", "crashpad → 崩溃上报进程（空转哨兵同源辨识）")

    // 真机在场才核的端到端一条：本机确实装了抖音，读真 plist
    // （不在场只降级、不判红——CI 上没有抖音）
    if FileManager.default.fileExists(atPath: "/Applications/抖音.app/Contents/Info.plist") {
        expectEqual(ProcessIdentity.detail(executable: douyinHelper).app, "抖音",
                    "真机 plist 实读验证（安装位置有效）")
    }

    // —— R82 占用榜汉化扩充：高频系统后台/工具链/WebKit XPC ——
    // kernel_task 是占用榜头号常客，也是此前最吓人的英文（用户问"这是啥"）
    expectEqual(ProcessIdentity.displayName(executable: "kernel_task"), "内核任务（系统核心）",
                "kernel_task → 中文（相对名也命中对照表）")
    expectEqual(ProcessIdentity.displayName(executable: "/usr/sbin/mds_stores"), "聚焦索引（存储）",
                "Spotlight 索引 → 中文")
    expectEqual(ProcessIdentity.displayName(executable: "/usr/sbin/bluetoothd"), "蓝牙服务",
                "系统守护 → 中文")
    // WebKit 内容进程路径是 .xpc 不是 .app，归不了 App bundle，只能靠对照表
    expectEqual(ProcessIdentity.displayName(executable:
        "/System/Volumes/Preboot/Cryptexes/App/System/Library/Frameworks/WebKit.framework"
        + "/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"),
        "Safari 网页内容", "WebKit XPC（.xpc 非 .app）→ 对照表中文")
    expectEqual(ProcessIdentity.displayName(executable: "/usr/local/opt/llvm/bin/clang"), "C 编译器",
                "工具链 → 中文（编译时霸榜主力）")

    // —— R82：App 内 zh_CN 本地化表的官方中文名（主 plist 是英文的场景）——
    // 现场造一个假 .app：Info.plist 写英文名 + zh_CN.lproj/InfoPlist.strings 写中文名，
    // 钉住"本地化中文 > plist 英文名"的优先级（Safari 的真实形态）
    do {
        let app = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("FanCtlZhTest-\(UUID().uuidString).app")
        let macos = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let lproj = app.appendingPathComponent("Contents/Resources/zh_CN.lproj", isDirectory: true)
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
        let exe = macos.appendingPathComponent("FakeApp")
        FileManager.default.createFile(atPath: exe.path, contents: nil)   // 只读 plist，无需真二进制
        try (["CFBundleName": "FakeApp"] as NSDictionary)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        let zh = try PropertyListSerialization.data(fromPropertyList:
            ["CFBundleDisplayName": "假应用"], format: .xml, options: 0)
        try zh.write(to: lproj.appendingPathComponent("InfoPlist.strings"))
        expectEqual(ProcessIdentity.displayName(executable: exe.path), "假应用",
                    "zh_CN InfoPlist.strings 中文名优先于英文 plist")
        expectEqual(ProcessIdentity.detail(executable: exe.path).app, "假应用",
                    "detail 走同一辨识（归并键一致，通知/占用榜同名）")
        try? FileManager.default.removeItem(at: app)
    } catch { expect(false, "假 bundle 构造抛错: \(error)") }
    // 无本地化表时仍回落 plist 原名（上面 TextEdit 断言同族，行为不得被 zh 查找改变）
    expectEqual(ProcessIdentity.displayName(executable: "locationd"), "定位服务",
                "旧词条不因词表扩充受影响")

    // —— R82 续（用户点名"清风为什么是英文"）：本产品构件裸名 + 国民 App 构件 + 逆向 DNS 可读化 ——
    expectEqual(ProcessIdentity.displayName(executable: "FanCtl"), "清风",
                "清风自己不得显示英文名（exe 缺失只剩裸名的场合）")
    expectEqual(ProcessIdentity.displayName(executable: "/usr/local/libexec/fanctld"), "清风守护进程",
                "daemon 裸路径 → 中文（无 bundle 可归属）")
    expectEqual(ProcessIdentity.displayName(executable: "spinwatch"), "清风空转哨兵",
                "哨兵裸名 → 中文")
    expectEqual(ProcessIdentity.displayName(executable: "wechatwebencodingservice"), "微信 内置浏览器",
                "微信构件裸名 → 中文（plist 英文名也兜得住）")
    expectEqual(ProcessIdentity.displayName(executable: "/usr/libexec/com.apple.audio.SystemSoundServer"),
                "Apple 系统组件（audio.SystemSoundServer）",
                "未知逆向 DNS 名可读化：不砍残名、不编中文、括号留原文可检索")

    // —— R82 续四（本机占用榜实测）：ps 裸名 helper 的通用解析 ——
    // Electron 系 helper 在 ps comm 里常没有路径，此前 "Helper (Renderer)" 英文残留直达界面
    expectEqual(ProcessIdentity.displayName(executable: "抖音 Helper (Renderer)"), "抖音（渲染进程）",
                "裸名 helper → 软件名（中文角色）——用户点名的样式")
    expectEqual(ProcessIdentity.displayName(executable: "ZCode Helper (GPU)"), "ZCode（图形进程）",
                "无中文名的软件：品牌保留 + 中文角色")
    expectEqual(ProcessIdentity.displayName(executable: "Google Chrome Helper"), "谷歌浏览器（辅助进程）",
                "helper 主名过词表")
    expectEqual(ProcessIdentity.displayName(executable: "NeteaseMusic Helper (Renderer)"), "网易云音乐（渲染进程）",
                "旧空格样式词条已被通用规则取代（样式统一为括号式）")
    // 归并键一致性：同一软件的不同 helper 必须归并为同一个 app 名（sampleCPUUsage 按它归并）
    expectEqual(ProcessIdentity.detail(executable: "抖音 Helper (Renderer)").app,
                ProcessIdentity.detail(executable: "抖音 Helper (GPU)").app,
                "不同角色的裸名 helper 归并键一致")
    expectEqual(ProcessIdentity.detail(executable: "抖音 Helper (Renderer)").app, "抖音",
                "归并键就是软件名本身")

    // —— R82 续二（fanprobe --zh-scan 实测驱动的补词）：hasChinese 判定 + 系统官方中文名 ——
    expect(ProcessIdentity.hasChinese("预览"), "中文判定：汉字为真")
    expect(!ProcessIdentity.hasChinese("TextEdit"), "中文判定：纯英文名为假（品牌名保持原样的依据）")
    expectEqual(ProcessIdentity.displayName(executable: "/System/Applications/Calendar.app/Contents/MacOS/Calendar"),
                "日历", "系统 App → 苹果官方中文名")
    expectEqual(ProcessIdentity.displayName(executable: "/System/Applications/System Settings.app/Contents/MacOS/System Settings"),
                "系统设置", "系统设置 → 中文（无 InfoPlist.strings 也兜得住）")
}

// R82 续五：词表完整性静态门。
// 4.2.41 实测事故：systemGlossary 字典字面量键重复 = **运行时 trap（exit 133）**，
// 构建期毫无症状、崩溃发生在"第一次访问词表"的瞬间，stdout 还被缓冲吞掉——
// 这类手滑靠人眼根本守不住。本门按源码静态查重，把整类事故在测试期拦死；
// 同时钉住词条规模下限，防整段汉化投入被静默清空。
func testProcessIdentityGlossaryIntegrity() {
    group("进程词表完整性(R82)")
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let sourceURL = root.appendingPathComponent("Sources/SMCCore/ProcessIdentity.swift")
    guard let source = try? String(contentsOf: sourceURL, encoding: .utf8) else {
        expect(false, "读不到 ProcessIdentity.swift（词表门失效）")
        return
    }
    guard let declRange = source.range(of: "systemGlossary: [String: String] = [") else {
        expect(false, "词表声明不见了（结构改动后必须同步本门）")
        return
    }
    let tail = source[declRange.upperBound...]
    guard let closeRange = tail.range(of: "\n    ]") else {
        expect(false, "词表闭合括号不见了（结构改动后必须同步本门）")
        return
    }
    var keys: [String] = []
    for rawLine in tail[..<closeRange.lowerBound].split(separator: "\n") {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        // 词条行形如 `"键": "值",`——取第一个 `":` 之前、首个引号之后的部分为键
        guard line.hasPrefix("\""), let colon = line.range(of: "\":") else { continue }
        keys.append(String(line[line.index(after: line.startIndex)..<colon.lowerBound]))
    }
    expect(!keys.isEmpty, "词表一个键都没解析到（解析逻辑失效，本门变空气）")
    expect(keys.count >= 200, "词表规模 \(keys.count) 异常缩水（整段汉化被清？）")
    var seen = Set<String>()
    var duplicates: [String] = []
    for k in keys where !seen.insert(k).inserted { duplicates.append(k) }
    expect(duplicates.isEmpty,
           "词表键重复：\(duplicates)——字典字面量重复键会在运行时 trap（4.2.41 事故）")
}

// R82 续八：散热片展示值的物理不可能值剔除。本机实测 46 个散热片键中有卡死键
// 恒 79.421875，核心常态 50~55° 时被顶到最热页第一名——散热片物理上不可能比
// 发热核心热 10° 以上。判据是**物理**而非"读数冻结"：时间基判据被本组第一版
// 测试推翻（怠速下真实传感器也会位级冻结，误剔真实读数/环境代理的风险不可接受）。
// 门钉四件事：常态（核心凉）剔物理不可能键、核心高热时不再误剔（值变为物理可能）、
// 展示与控制面分离（环境路径 heatsinkTemperature 零变化）、全剔时归零不虚造。
func testHeatsinkDeadKeyExclusion() {
    group("散热片死键剔除(R82)")
    let smc = MockSMC()
    smc.set("Th0p", 79.421875)   // 卡死键（本机实测形态，永不变化）
    smc.set("Th1p", 42)          // 真实散热片键
    smc.set("Tp01", 55)          // 核心常态 55° → 阈值 65°
    let clock = FakeClock()
    let ts = try! makeTemperatureSensors(smc: smc, clock: { clock.time() })

    // 常态：79.42 > 55+10 → 物理不可能，剔除后展示值回落到真实散热片键
    clock.advance(11)   // 越过 10s 全扫缓存（模拟真实节拍）
    expectEqual(ts.sensorReadings().heatsink, 42, "常态下物理不可能键被剔除")
    // **控制面钉死**：环境谷值路径 heatsinkTemperature 语义零变化（仍含卡死键原值）
    expectEqual(ts.heatsinkTemperature, 79.421875, "环境路径不受影响（控制语义零变化）")

    // 核心高热 75° → 阈值 85°：79.42 变为物理可能 → 如实展示（不误剔）
    smc.set("Tp01", 75); clock.advance(11)
    expectEqual(ts.sensorReadings().heatsink, 79.421875, "核心高热时不误剔（物理可能即展示）")

    // 核心回落 → 再次剔除
    smc.set("Tp01", 55); clock.advance(11)
    expectEqual(ts.sensorReadings().heatsink, 42, "核心回落后恢复剔除")

    // 真实键也失效（≤1 不入 scan）→ 剔无可剔 → 归零（行隐藏），不拿卡死键充数
    smc.set("Th1p", 0.5); clock.advance(11)
    expect(ts.sensorReadings().heatsink == nil, "唯一可见键失效时归零（行隐藏），不拿卡死键充数")
    // 控制面照旧（maxTemp 原语义与展示剔除无关）
    expectEqual(ts.heatsinkTemperature, 79.421875, "控制面仍如实取 max")
}


// 悄悄腐烂：Python 侧改个键名，Swift 侧解码不报错（JSONDecoder 静默忽略未知键），
// 于是「句柄数永远读不到」这类问题能安静跑几个月。
//
// 因此本门做两层：
//   ① **CI 必跑**：仓库里提交的夹具 ↔ SpinAlert.CodingKeys 键集合必须完全相等；
//   ② **开发机加严**：若本机装了 spinwatch，直接跑 `--emit-fixture` 同场比对。
// 另附垃圾 Codable 池回归：坏元素不得拖垮整包、pid 缺失必须跳过、超长截断、越界归零。
func testSpinAlertSchemaAndHostileInput() {
    group("后台空转 schema 同源(R78)")

    let isoDecoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()

    // —— ① CI 必跑：提交的夹具与编码侧完全同源 ——
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let fixture = repoRoot.appendingPathComponent("Sources/fanctltests/Fixtures/spin-alerts.sample.json")
    guard let data = FileManager.default.contents(atPath: fixture.path) else {
        expect(false, "夹具必须在场：\(fixture.path)（缺席=门自己变空气）")
        return
    }
    guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        expect(false, "夹具必须是合法 JSON 对象")
        return
    }
    guard let report = try? isoDecoder.decode(SpinReport.self, from: data) else {
        expect(false, "夹具必须能被 SpinReport 解出来（键名漂移？）")
        return
    }
    expectEqual(Set(top.keys), Set(["schema", "updatedAt", "alerts"]),
                "顶层键集合必须是 schema/updatedAt/alerts")
    expectEqual(report.alerts.count, 2, "夹具两条告警都该解出来（高置信 + 低置信各一）")

    // 反推 Swift 侧真实键集合：encode 回去再取键名（不手写字符串清单 —— 手写清单
    // 与 CodingKeys 漂移，正是本门要防的那类谎）
    let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
    guard let reData = try? enc.encode(report),
          let reTop = (try? JSONSerialization.jsonObject(with: reData)) as? [String: Any],
          let reAlerts = reTop["alerts"] as? [[String: Any]],
          let firstRe = reAlerts.first else {
        expect(false, "SpinReport 必须能编码回等价 JSON")
        return
    }
    let fixtureAlertKeys = Set(((top["alerts"] as? [[String: Any]])?.first ?? [:]).keys)
    expectEqual(Set(firstRe.keys), fixtureAlertKeys,
                "encode 出的键集合必须与夹具一致（CodingKeys 与 Python 侧漂移即红）")

    // —— ② 开发机加严：真跑 spinwatch --emit-fixture 同场比对 ——
    let script = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("bin/spinwatch").path
    if FileManager.default.fileExists(atPath: script) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [script, "--emit-fixture"]
        let pipe = Pipe()
        proc.standardOutput = pipe; proc.standardError = pipe
        do { try proc.run() } catch {
            expect(false, "本机有 spinwatch 却跑不起来：\(error)")
            return
        }
        proc.waitUntilExit()
        let live = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let liveTop = (try? JSONSerialization.jsonObject(with: live)) as? [String: Any],
              let liveFirst = (liveTop["alerts"] as? [[String: Any]])?.first else {
            expect(false, "spinwatch 实跑输出必须能被 SpinReport 解出来（脚本 schema 漂移？）")
            return
        }
        expectEqual(Set(liveFirst.keys), fixtureAlertKeys,
                    "spinwatch 实跑输出的键集合必须与 Swift 侧一致（脚本改键名而 Swift 没跟上=静默失效）")
    }
    // else：CI 上没有 ~/bin/spinwatch —— 由①的提交夹具兜底，不算空气门

    // —— ③ 语义回归：夹具里两条的展示口径 ——
    let high = report.alerts.first { $0.confidence == "高" }
    let low = report.alerts.first { $0.confidence == "低" }
    expectEqual(high?.isHighConfidence, true, "高置信 → isHighConfidence")
    expectEqual(low?.isHighConfidence, false, "低置信 ≠ isHighConfidence")
    expectEqual(low?.heldSeconds, 600, "夹具低置信那条持续 600s")
    expectEqual(low?.heldText, "10 分钟", "600s → 10 分钟")
    expect(high?.evidenceText.contains("没打开任何文件") == true,
           "证据文本要含「没打开任何文件」（0 句柄是最强信号）")
    expect(high?.evidenceText.contains("程序已不在磁盘上") == true,
           "证据文本要含「程序已不在磁盘上」（DMG 被弹出的典型形态）")
    expect(high?.orphan == true, "高置信那条是孤儿进程")
    expectEqual(high?.pid, 24053, "pid 正常解出")

    // —— ④ 垃圾 Codable 池：坏输入不得拖垮整包 ——
    func decode(_ json: String) -> SpinReport? {
        try? isoDecoder.decode(SpinReport.self, from: Data(json.utf8))
    }
    // 一条坏元素（pid 缺失）夹在两条好元素之间：坏的被跳过，好的必须活下来
    let mixed = """
    {"schema":"spinwatch/1","alerts":[
      {"pid":11,"name":"好的A","cpu":300},
      {"name":"坏的无pid","cpu":100},
      {"pid":12,"name":"好的B","cpu":120}]}
    """
    guard let m = decode(mixed) else {
        expect(false, "含坏元素的数组整体必须还能解出（单条坏不该拖垮整包）")
        return
    }
    expectEqual(m.alerts.count, 2, "坏元素被跳过，好元素两条都活下来")
    expectEqual(m.alerts.map(\.pid).sorted(), [11, 12], "活下来的正是那两条好的")
    // pid 负值：整条无意义，跳过
    expectEqual(decode("{\"alerts\":[{\"pid\":-5,\"name\":\"x\"}]}")?.alerts.count ?? -1, 0,
                "pid 为负 → 该条被跳过")
    // alerts 键整个缺失 → 空数组（语义是"扫过了，没事"，不是 nil）
    expectEqual(decode("{\"schema\":\"spinwatch/1\"}")?.alerts.isEmpty, true,
                "没有 alerts 键 → 空数组")
    // 超长字符串截断，不让 UI 被撑爆
    let long = String(repeating: "x", count: 5000)
    expectEqual(decode("{\"alerts\":[{\"pid\":9,\"name\":\"\(long)\"}]}")?.alerts.first?.name.count ?? -1,
                64, "超长 name 截到 64")
    // 越界/非有限数值 → 该字段 nil（不是 0，也不是崩）
    let wild = decode("{\"alerts\":[{\"pid\":9,\"name\":\"w\",\"cpu\":1e308,\"fdCount\":-3}]}")
    expectEqual(wild?.alerts.first?.cpu, nil, "1e308 越界 → cpu 置 nil")
    expectEqual(wild?.alerts.first?.fdCount, nil, "负数句柄 → nil")
    // 类型错配（cpu 是字符串）→ 该字段 nil，同条其他字段照常
    let typo = decode("{\"alerts\":[{\"pid\":9,\"name\":\"w\",\"cpu\":\"很高\"}]}")
    expectEqual(typo?.alerts.first?.name, "w", "类型错配的字段被丢，同条其他字段照常解出")
    expectEqual(typo?.alerts.first?.cpu, nil, "cpu 类型错配 → nil")
    // 整个文件是垃圾 → nil（"读不到"与"读到了但没告警"由 alerts 空否区分）
    expectEqual(decode("这不是 JSON"), nil, "纯垃圾 → nil")

    // —— ⑤ heldText 各档 ——
    func held(_ s: Double) -> String {
        SpinAlert(pid: 1, name: "t", heldSeconds: s).heldText
    }
    expectEqual(held(0), "刚刚", "0 秒 → 刚刚")
    expectEqual(held(45), "45 秒", "45 秒")
    expectEqual(held(600), "10 分钟", "10 分钟")
    expectEqual(held(7200), "2 小时", "2 小时")
    expectEqual(held(93600), "1 天", "26 小时 → 1 天")
}

func testStatusSummaryCoverage() {
    group("变化感知字段覆盖(R46)")
    var a = DaemonStatus(cpuTemp: 70, gpuTemp: 55, mode: .ai, appliedPercent: 40,
                         fans: [FanStatusEntry(id: 0, actualRPM: 2600, targetRPM: 2800,
                                               minRPM: 1400, maxRPM: 5600)],
                         onBattery: true, batteryOverride: true, reason: .ai, aiIntent: .rising)
    a.appliedPercents = [40, 55]
    a.loopInterval = 3
    a.controlFault = true
    a.baseTargetPercent = 55
    a.safetyFloorPercent = 78
    a.curveTargetPercent = 41
    a.learningRecently = true
    a.learnedPoints = 7
    a.learnedSamples = 210
    a.targetUnreachable = true
    a.aiHighEffort = true      // R77：与 targetUnreachable 同门差分（B 留 nil → 键缺席即差异）
    a.powerWatts = 33
    a.nightOverride = true
    a.envTemp = 27.5
    a.aiTargetEffective = 74
    a.palmComp = 1.5
    a.learnEnvelopeGap = 0.4
    a.calibrating = true
    a.thermalModelUsable = true
    a.thermalModelB = 1.2
    a.thermalModelSamples = 312
    a.thermalFeedTrusted = true       // R89：信任门/证伪计数与既有热模型诊断字段同门差分
    a.thermalModelFalsified = 2
    a.daemonVersion = "4.2.9 (100)"
    a.decisionTrace = DecisionTrace(target: 74, temp: 70, error: -4, learned: 40,
                                    idle: false, hysteresisHold: true, guardSeconds: 3)
    a.hardwareProfile = HardwareProfile(
        modelID: "Mac14,10", chipName: "Apple M2 Pro", osVersion: "26.1", fanCount: 2,
        sensorCounts: .init(cpu: 3, gpu: 1, nand: 2, batt: 3, palm: 1, heatsink: 4, other: 9),
        hasPowerKey: true, collectedAt: Date(timeIntervalSince1970: 1_690_000_000))
    var b = DaemonStatus(cpuTemp: 45, gpuTemp: 33, mode: .curve, appliedPercent: 12,
                         fans: [FanStatusEntry(id: 1, actualRPM: 3000, targetRPM: 3100,
                                               minRPM: 1500, maxRPM: 5800)],
                         onBattery: false, batteryOverride: false, reason: .curve, aiIntent: nil)
    b.appliedPercents = [12]
    // 不参与摘要的键，每条都要有理由（新增理由必须显式写在这里）
    // 每条都必须是"为什么它不该触发写盘"的机制理由，不是"还没来得及加"
    let summaryFree: Set<String> = [
        "timestamp",          // 心跳本身：陈旧判定靠它，纳入等于每拍强写
        "cpuTemp", "gpuTemp", // sensors 的派生别名，不是旋钮（解码后仍以 sensors 为准）
        "loopInterval",       // 自适应间隔每拍都可能变，纳入会把写盘节流打穿
        "appliedPercent",     // 被 appliedPercents 遮蔽的标量别名：pctStr 只取一份。
                              // 诚实标注：本门夹具的 appliedPercents 恒非 nil，
                              // else 分支（旧单风扇路径）未被本门差分
        "learnedSamples",     // 每个稳态样本都 +1，纳入等于学习期每拍强写；
                              // 展示用的 learnedPoints/learningRecently 已在摘要里
        "decisionTrace",      // 含 temp/error 等每拍量，纳入等于每拍强写（纯展示透镜）
        "hardwareProfile",    // 启动即定；fanCount 翻正那一拍带动的是 appliedPercents/fans
                              // 两段（不是 reason——R46 审查修正过这句）
        "thermalModelUsable", "thermalModelB", "thermalModelSamples",
                              // 模型参数每拍漂移，纳入等于每拍强写；诊断字段容许 ≤10s 陈旧
        "thermalFeedTrusted",   // R89：随样本证据漂移（errEma 连续量），纳入等于学习期每拍强写；
                                // 且控制消费在引擎内同拍同源，status 只是展示，容许 ≤10s 陈旧
        "thermalModelFalsified",  // R89：只增不减的罕见计数器，变化当拍必伴随大量字段变化
                                  //（样本数/参数全变），单列无增量信号；展示语义"曾经证伪过"
        "schemaVersion",       // R93：schema 代际常量，daemon 生命周期内不变；跨版本那一刻
                               // daemonVersion 同拍必变（已在摘要）。夹具经便利 init 构造，
                               // 此键为 nil 未编码进 JSON（存储属性在场）
    ]
    let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
    let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
    func dict(_ s: DaemonStatus) -> [String: Any]? {
        guard let d = try? enc.encode(s) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
    }
    guard let ad = dict(a), let bd = dict(b) else {
        expect(false, "前提：A/B 都能编码成 JSON 字典（门自身失效必须判红）")
        return
    }
    let baseSummary = statusChangeSummary(a)
    let keys = Array(Set(ad.keys).union(Set(bd.keys))).sorted()
    var tested = 0
    var missed: [String] = []
    for key in keys {
        if summaryFree.contains(key) { continue }
        let av = ad[key] as? NSObject
        let bv = bd[key] as? NSObject
        if av == bv {
            missed.append("\(key)（A/B 取值相同，未真正差分）")
            continue
        }
        var mutated = ad
        if let bv { mutated[key] = bv } else { mutated.removeValue(forKey: key) }
        guard let data = try? JSONSerialization.data(withJSONObject: mutated),
              let decoded = try? dec.decode(DaemonStatus.self, from: data) else {
            missed.append("\(key)（改后解码失败，差分没跑成）")
            continue
        }
        tested += 1
        if statusChangeSummary(decoded) == baseSummary { missed.append(key) }
    }
    expectEqual(keys.count, 37, "status.json 顶层键数=37（新增字段必须在本门或 summaryFree 里表态）")
    expectEqual(tested, 24, "实际被差分的键数=24（= 37 键 − 13 条有理由的豁免；对不上即有人改名单）")
    // R46 审查修正（门的关键盲区）：JSON 键来自夹具，A/B 都留 nil 的键会被 encodeIfPresent
    // 省略、根本不进差分——"新增字段必须表态"因此有洞。改成用 Mirror 枚举**存储属性**：
    // 每个存储属性要么被差分过、要么在豁免名单、要么显式列进下面的"夹具未填"名单。
    // 以后新增字段忘了三处之一 → 这里直接红（与 keys.count 的死数字互为犄角）。
    let storedLabels = Set(Mirror(reflecting: a).children.compactMap { $0.label })
    let unexercised = storedLabels.subtracting(keys).subtracting(summaryFree)
    expectEqual(unexercised.sorted().joined(separator: ","), "faultReason,learnMap",
                "未差分也未豁免的存储属性（夹具未填=免检，必须显式承认；新增即红）")
    // 量化的牙：5% 之内的漂移动不得摘要，跨 5% 必须动（防"为了即时性把写盘节流打穿"）
    var q1 = a
    var q2 = a
    var q3 = a
    q1.baseTargetPercent = 40
    q2.baseTargetPercent = 42
    q3.baseTargetPercent = 46
    expectEqual(statusChangeSummary(q1), statusChangeSummary(q2), "5% 内漂移不触发落盘（节流不被打穿）")
    expect(statusChangeSummary(q1) != statusChangeSummary(q3), "跨 5% 必须触发落盘（量化没把信号量化没）")
    expect(missed.isEmpty, "字段变了摘要就得变（否则那一拍不落盘）；漏网：" + missed.joined(separator: ", "))
}

func testPartialFanLoss() {
    group("多风扇部分读失败(R43)")

    func twoFanSMC() -> MockSMC {
        let smc = MockSMC()
        smc.set("FNum", 2, type: "ui8 ")
        for i in 0...1 {
            smc.set("F\(i)Md", 0, type: "ui8 ")
            smc.set("F\(i)Ac", 2000)
            smc.set("F\(i)Mn", 1200)
            smc.set("F\(i)Mx", 5000)
            smc.set("F\(i)Tg", 2000)
        }
        smc.set("Tp01", 70)
        smc.set("PSTR", 30)
        return smc
    }
    // 让"还在管"的风扇跟上命令：actual 取上一拍写出去的目标。mock 不自己升速，
    // 否则反馈健康度会因转速不动挂假故障，把要验的东西淹掉。
    func beatFollow(_ engine: ControlEngine, _ clock: FakeClock, _ smc: MockSMC,
                    ids: [Int], broken: Set<Int> = []) {
        for id in ids {
            smc.set("F\(id)Ac", broken.contains(id) ? .nan : (smc.lastWrite("F\(id)Tg") ?? 2000))
        }
        clock.advance(3)
        engine.beat()
    }
    func handBackWrites(_ smc: MockSMC, _ id: Int) -> Int {
        smc.writes.filter { $0.key == "F\(id)Md" && $0.value == 0 }.count
    }

    // ① 主场景：两把都在管 → 风扇 1 失联 → 交还，健康那把不受牵连
    do {
        let dir = engineTestEnv()
        ConfigStore.saveConfig(FanConfig(mode: .manual, manualPercent: 80, envCompensation: false))
        let smc = twoFanSMC()
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        beatFollow(engine, clock, smc, ids: [0, 1])
        beatFollow(engine, clock, smc, ids: [0, 1])
        expectEqual(smc.lastWrite("F0Md"), 1, "① 前提：风扇 0 已在强制模式")
        expectEqual(smc.lastWrite("F1Md"), 1, "① 前提：风扇 1 已在强制模式（否则交还断言空转）")
        expectEqual(handBackWrites(smc, 1), 0, "① 前提：健康期没有交还写入")
        for _ in 0..<4 { beatFollow(engine, clock, smc, ids: [0, 1], broken: [1]) }
        expectEqual(smc.lastWrite("F1Md"), 0, "① 失联风扇被交还系统（原缺陷：钉在过期强制目标上）")
        expectEqual(handBackWrites(smc, 1), 1, "① 按边沿只写一次（逐拍重写=模式位抖动+日志刷屏）")
        expectEqual(smc.lastWrite("F0Md"), 1, "① 健康风扇仍在自己控制下（不牵连整环交还）")
        expectEqual(col.logs.filter { $0.contains("读不到状态") }.count, 1,
                    "① 失联出声一次")
        let st = ConfigStore.loadStatus()
        expectEqual(st?.fans.count, 1, "① status 只列可读风扇（缺口在诊断包侧出声）")
        expectEqual(st?.hardwareProfile?.fanCount, 2, "① 画像仍 2 把：数量与可读列表之差=缺口")
        expect(st?.controlFault != true, "① 一把失联不判整环故障")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        try? FileManager.default.removeItem(at: dir)
    }

    // ② 恢复 → 再失联：边沿记忆必须在可见那一拍清除
    do {
        let dir = engineTestEnv()
        ConfigStore.saveConfig(FanConfig(mode: .manual, manualPercent: 80, envCompensation: false))
        let smc = twoFanSMC()
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        beatFollow(engine, clock, smc, ids: [0, 1])
        for _ in 0..<3 { beatFollow(engine, clock, smc, ids: [0, 1], broken: [1]) }
        expectEqual(handBackWrites(smc, 1), 1, "② 第一轮失联交还一次")
        beatFollow(engine, clock, smc, ids: [0, 1])
        expectEqual(smc.lastWrite("F1Md"), 1, "② 恢复可见当拍重新接管（过期命令基线已作废）")
        for _ in 0..<3 { beatFollow(engine, clock, smc, ids: [0, 1], broken: [1]) }
        expectEqual(smc.lastWrite("F1Md"), 0, "② 第二轮失联仍交还（边沿记忆在可见拍清除）")
        expectEqual(handBackWrites(smc, 1), 2, "② 两轮失联各交还一次")
        expectEqual(col.logs.filter { $0.contains("读不到状态") }.count, 2,
                    "② 每轮失联各出声一次")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        try? FileManager.default.removeItem(at: dir)
    }

    // ③ FNum 虚报：探测到 2 把但第二把键整体不存在（从没被强制过 = 无钉住风险）
    do {
        let dir = engineTestEnv()
        ConfigStore.saveConfig(FanConfig(mode: .manual, manualPercent: 80, envCompensation: false))
        let smc = MockSMC()
        smc.set("FNum", 2, type: "ui8 ")
        smc.set("F0Md", 0, type: "ui8 ")
        smc.set("F0Ac", 2000)
        smc.set("F0Mn", 1200)
        smc.set("F0Mx", 5000)
        smc.set("F0Tg", 2000)
        smc.set("Tp01", 70)
        smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        for _ in 0..<6 { beatFollow(engine, clock, smc, ids: [0]) }
        expectEqual(smc.lastWrite("F0Md"), 1, "③ 健康风扇照常接管")
        expectEqual(handBackWrites(smc, 1), 1, "③ 键缺失的风扇只交还一次，不逐拍重试刷日志")
        expectEqual(ConfigStore.loadStatus()?.fans.count, 1, "③ 只上报读得到的一把")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        try? FileManager.default.removeItem(at: dir)
    }

    // ④ 零误伤：单风扇健康机器不该出现任何交还写入或失联日志
    do {
        let dir = engineTestEnv()
        ConfigStore.saveConfig(FanConfig(mode: .manual, manualPercent: 80, envCompensation: false))
        let smc = makeFanSMC()
        smc.set("Tp01", 70)
        smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        for _ in 0..<6 { beatFollow(engine, clock, smc, ids: [0]) }
        expectEqual(smc.lastWrite("F0Md"), 1, "④ 单风扇机器保持强制接管")
        expect(smc.writes.first { $0.key == "F0Md" && $0.value == 0 } == nil,
               "④ 健康机器零交还写入（改动面不越界）")
        expect(col.logs.filter { $0.contains("读不到状态") }.isEmpty, "④ 无失联不出声")
        expect(smc.writes.filter { $0.key.hasPrefix("F1") }.isEmpty, "④ 不碰不存在的第二把")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        try? FileManager.default.removeItem(at: dir)
    }

    // ⑤ 去抖：间歇 NaN 的键不需要处置（可见拍上它照常受控），逐拍交还会把 Md 抖成
    //    v2.6.2 修过的"交还↔夺回"振荡；满 6s 连续失联才动手
    do {
        let dir = engineTestEnv()
        ConfigStore.saveConfig(FanConfig(mode: .manual, manualPercent: 80, envCompensation: false))
        let smc = twoFanSMC()
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        beatFollow(engine, clock, smc, ids: [0, 1])
        for i in 0..<8 {
            beatFollow(engine, clock, smc, ids: [0, 1], broken: i % 2 == 1 ? [1] : [])
        }
        expectEqual(handBackWrites(smc, 1), 0, "⑤ 交替失联（每拍复活）一次都不交还")
        expectEqual(smc.lastWrite("F1Md"), 1, "⑤ 抖动风扇在可见拍上仍受控")
        expect(col.logs.filter { $0.contains("读不到状态") }.isEmpty, "⑤ 抖动不刷交还日志")
        // 交替循环停在"失联"那一拍（记作 t0），从这里开始算连续时长
        beatFollow(engine, clock, smc, ids: [0, 1], broken: [1])      // t0+3s
        expectEqual(handBackWrites(smc, 1), 0, "⑤ 连续失联未满 6s 仍不交还（阈值不是拍数玩笑）")
        beatFollow(engine, clock, smc, ids: [0, 1], broken: [1])      // t0+6s
        expectEqual(handBackWrites(smc, 1), 1, "⑤ 满 6s 即交还（也不得更早）")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        try? FileManager.default.removeItem(at: dir)
    }

    // ⑥ 交还写入失败（键整体不存在 / SMC 拒绝）：出声一次、不逐拍重试、不牵连健康风扇
    do {
        let dir = engineTestEnv()
        ConfigStore.saveConfig(FanConfig(mode: .manual, manualPercent: 80, envCompensation: false))
        let smc = twoFanSMC()
        smc.failWriteKeys = ["F1Md"]
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        for _ in 0..<6 { beatFollow(engine, clock, smc, ids: [0, 1], broken: [1]) }
        expectEqual(col.logs.filter { $0.contains("交还写入亦失败") }.count, 1,
                    "⑥ 失败出声一次（不静默、不逐拍重试刷日志）")
        expect(smc.writes.first { $0.key == "F1Md" } == nil, "⑥ 抛错的写没落进写记录（catch 分支真被执行）")
        expectEqual(smc.lastWrite("F0Md"), 1, "⑥ 健康风扇照常受控")
        expect(ConfigStore.loadStatus()?.controlFault != true, "⑥ 交还失败不冒充整环故障")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        try? FileManager.default.removeItem(at: dir)
    }

    // ⑦ 唤醒后仍失联要能补交还：wake 里两份状态（计时 + 边沿记忆）必须随上下文一起作废
    do {
        let dir = engineTestEnv()
        ConfigStore.saveConfig(FanConfig(mode: .manual, manualPercent: 80, envCompensation: false))
        let smc = twoFanSMC()
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        for _ in 0..<4 { beatFollow(engine, clock, smc, ids: [0, 1], broken: [1]) }
        expectEqual(handBackWrites(smc, 1), 1, "⑦ 睡前交还一次")
        engine.wake()
        expectEqual(handBackWrites(smc, 1), 2, "⑦ 前提：wake 自身把全部风扇交还（含失联那把）")
        for _ in 0..<3 { beatFollow(engine, clock, smc, ids: [0, 1], broken: [1]) }
        expectEqual(handBackWrites(smc, 1), 3, "⑦ 醒后仍连续失联会再补一次（计时/边沿记忆已作废）")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        try? FileManager.default.removeItem(at: dir)
    }
}

func testPassiveMachine() {
    group("冷却能力门控(4.0 B1)")

    // ① 零风扇 AI 模式：语义化为 auto，不写任何风扇键，边沿日志一次
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .ai, preset: .balanced, envCompensation: false))
        let smc = MockSMC()               // 无任何 FNum/F0* 键 → fanCount 0
        smc.set("Tp01", 78); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        for _ in 0..<5 { clock.advance(3); engine.beat() }
        let st = ConfigStore.loadStatus()
        expectEqual(st?.reason, .auto, "passive 机器 AI 模式语义化为系统自动")
        expect(smc.lastWrite("F0Tg") == nil, "零风扇不写任何风扇键")
        expect(smc.lastWrite("F0Md") == nil, "零风扇不写模式键")
        expect(st?.hardwareProfile?.fanCount == 0, "硬件画像 fanCount=0 随 status 下发")
        let passiveLogs = col.logs.filter { $0.contains("无风扇") }
        expectEqual(passiveLogs.count, 1, "边沿日志只打一次（实际 \(passiveLogs.count) 次）")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }

    // ② 零风扇 manual（冲刺态）：同样语义化——manual 也不豁免
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .manual, manualPercent: 100, envCompensation: false))
        let smc = MockSMC()
        smc.set("Tp01", 60); smc.set("PSTR", 8)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        clock.advance(3); engine.beat()
        expectEqual(ConfigStore.loadStatus()?.reason, .auto, "passive 机器手动模式同样语义化")
        expect(smc.lastWrite("F0Tg") == nil, "manual 也不写扇")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }

    // ③ 有风扇机器零变化：同样配置下照常写扇（门控不误伤）
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .manual, manualPercent: 100, envCompensation: false))
        let smc = makeFanSMC()
        smc.set("Tp01", 60); smc.set("PSTR", 8)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        clock.advance(3); engine.beat()
        expect(ConfigStore.loadStatus()?.reason == .manual, "有风扇机器 manual 保持 manual")
        expect(smc.lastWrite("F0Tg") != nil, "有风扇照常写扇（门控零误伤）")
        expect(col.logs.filter { $0.contains("无风扇") }.isEmpty, "有风扇不打 passive 日志")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }

    // ④ FNum 恢复（审查修复回归）：init 时 FNum 读取失败的有扇机器 → passive 语义；
    //    30s 节流重探恢复 → 退出 passive、画像更正、正常控制（原缺陷：进程生命期钉死）
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
        // F0Md 在（hasModeKey 走 Apple Silicon 路径）但 FNum 缺 → fanCount 0
        let smc = MockSMC()
        smc.set("F0Md", 0, type: "ui8 ")
        smc.set("Tp01", 70); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        clock.advance(3); engine.beat()
        expectEqual(ConfigStore.loadStatus()?.reason, .auto, "④ FNum 缺失 → passive 语义 auto")
        expect(smc.lastWrite("F0Tg") == nil, "④ passive 期不写扇")
        // 节流验证：FNum 已恢复但 <30s → 不重探，仍 passive
        smc.set("FNum", 1, type: "ui8 ")
        smc.set("F0Ac", 2400); smc.set("F0Mn", 1200); smc.set("F0Mx", 5000); smc.set("F0Tg", 1200)
        clock.advance(10); engine.beat()
        expectEqual(ConfigStore.loadStatus()?.reason, .auto, "④ 30s 节流窗内不重探，仍 passive")
        // 越过节流窗 → 重探恢复 → 退出 passive
        clock.advance(25); engine.beat()
        let st = ConfigStore.loadStatus()
        expect(col.logs.contains { $0.contains("FNum 读取恢复") }, "④ 恢复边沿日志在场")
        expect(st?.hardwareProfile?.fanCount == 1, "④ 硬件画像 fanCount 已更正为 1")
        expect(st?.reason == .curve, "④ 退出 passive，curve 恢复控制")
        expect(smc.lastWrite("F0Tg") != nil, "④ 恢复后照常写扇")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }
}


// MARK: - 4.0 B2 冷启动校准期

func testCalibrationColdStart() {
    group("冷启动校准(4.0 B2)")

    // ① 全生命周期：空学习表 + AI 模式 → 观察期语义化 auto + 系统自控平衡入表 →
    //    满 2 桶后下一拍接管（AI 输出链恢复，calibrating=false）
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .ai, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC()   // fan0: Mn=1200 Mx=5000
        // 稳态温度 70°：观察期系统把风扇放到某固定转速（我们直接设 Ac 模拟系统自控）
        smc.set("Tp01", 70); smc.set("PSTR", 30); smc.set("F0Ac", 3000)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        // 第 1 拍：进入观察期
        clock.advance(3); engine.beat()
        var st = ConfigStore.loadStatus()
        expectEqual(st?.calibrating, true, "空表 + AI → calibrating=true")
        expectEqual(st?.reason, .auto, "观察期语义化 auto")
        expectEqual(smc.lastWrite("F0Tg"), nil as Double?, "观察期不写扇（风扇归系统）")
        // 采样 24 拍（72s）：12 个稳态样本达 CALIBRATION_MIN_SAMPLES 兜底线，
        // 且跨过 60s 学习表落盘线（statsAccumSeconds 门）——盘上才读得到样本。
        // 同温度同转速 = 稳态；F0Ac 每拍重设（模拟系统自控维持的平衡转速）
        for _ in 0..<24 {
            clock.advance(3); smc.set("F0Ac", 3000); engine.beat()
        }
        st = ConfigStore.loadStatus()
        // 3000 RPM ∈ [1200,5000] → 反解 (3000-1200)/3800 ≈ 47.4%，稳态样本应已入 70° 桶
        let learned = ConfigStore.loadLearn() ?? ThermalLearn()
        expect(learned.sampleTotal >= CALIBRATION_MIN_SAMPLES,
               "观察期稳态样本已入学习表（实际 \(learned.sampleTotal)）")
        expect(st?.calibrating != true, "样本达标后不在校准（nil/false 均可）")
        expect(col.logs.contains { $0.contains("校准完成") }, "完成日志在场")
        // 接管验证：温度升到目标带外，AI 应主动写扇（不再是 .auto 交还）
        smc.set("Tp01", 80)
        clock.advance(3); smc.set("F0Ac", 3000); engine.beat()
        st = ConfigStore.loadStatus()
        expect(st?.reason != .auto, "成熟后 AI 接管（reason=\(String(describing: st?.reason))）")
        expect(smc.lastWrite("F0Tg") != nil, "AI 接管后写扇")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }

    // ② 成熟表不触发：预置 ≥2 桶学习数据，AI 模式直接接管
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .ai, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC()
        smc.set("Tp01", 74); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        seedLearnTable()   // 3 桶 × 5 样本 = 全采信 → 学习表成熟
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        clock.advance(3); engine.beat()
        let st = ConfigStore.loadStatus()
        expect(st?.calibrating != true, "成熟表不进观察期（nil/false 均可）")
        expect(st?.reason != .auto, "直接 AI 接管（reason=\(String(describing: st?.reason))）")
        expect(col.logs.filter { $0.contains("校准中") }.isEmpty, "无校准日志")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }

    // ③ curve 模式零影响：校准门只对 AI 模式（curve 模式下积累的桶本来就服务 AI）
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC()
        smc.set("Tp01", 70); smc.set("PSTR", 30)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        clock.advance(3); engine.beat()
        expectEqual(ConfigStore.loadStatus()?.calibrating, nil as Bool?, "curve 模式无校准标记")
        expect(ConfigStore.loadStatus()?.reason == .curve, "curve 正常控制")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }

    // ④ 超时 latch（审查修复回归）：稳态门永不通过 → 45 分钟超时接管后，
    //    同条件下不被门控拉回观察期（原缺陷：下一拍重进 + 窗口重置，永不接管）。
    //    非稳态驱动：温度方波 ±3°（>0.12°/s×3s 阈值），零稳态样本；
    //    功耗恒定 → 不触发卡死门（需功耗波动 ≥10W 才武装）。
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .ai, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC()
        smc.set("Tp01", 60); smc.set("PSTR", 30); smc.set("F0Ac", 3000)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        clock.advance(3); engine.beat()
        expectEqual(ConfigStore.loadStatus()?.calibrating, true, "进入观察期")
        // 走满 45 分钟观察窗（900 拍 @3s；温度持续漂移 → 稳态门恒 false，零采样）
        for i in 0..<900 {
            smc.set("Tp01", i % 2 == 0 ? 60 : 63)
            clock.advance(3); engine.beat()
        }
        expect(col.logs.contains { $0.contains("校准超时") }, "45 分钟超时日志在场")
        var st = ConfigStore.loadStatus()
        expect(st?.calibrating != true, "超时后 calibrating=false")
        // 关键回归断言：原缺陷在此——温度继续波动（仍零样本、表仍空），
        // 门控不得把 AI 拉回观察期；接管语义（写扇）应持续
        smc.set("Tp01", 78)
        clock.advance(3); smc.set("F0Ac", 3000); engine.beat()
        st = ConfigStore.loadStatus()
        expect(st?.calibrating != true, "超时 latch：同条件不重进观察期（原缺陷=重进）")
        expect(st?.reason != .auto, "超时接管后 AI 保持接管（reason=\(String(describing: st?.reason))）")
        expect(smc.lastWrite("F0Tg") != nil, "超时接管后写扇")
        // latch 解除：切离 AI 再切回 = 用户重新给观察窗，应重新校准
        ConfigStore.saveConfig(FanConfig(mode: .auto, preset: .balanced, envCompensation: false))
        clock.advance(3); engine.beat()
        ConfigStore.saveConfig(FanConfig(mode: .ai, preset: .balanced, envCompensation: false))
        clock.advance(3); engine.beat()
        expectEqual(ConfigStore.loadStatus()?.calibrating, true, "切离 AI 再切回：latch 解除，重新观察")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }

    // ⑤ 超时可达性（审查修复回归）：校准中途风扇读取全失败时超时检查仍生效
    //    （原缺陷：检查嵌在 fan0 有效性守卫内，calibrating 无限期挂起）。
    //    两段式：有扇进观察期 → 抹全部 F 键 → 走满观察窗。
    //    功耗恒定不触发卡死门（需 ≥10W 波动）；温度恒定有 0.5° 微跳防位漂。
    do {
        var envDirs: [URL] = []
        envDirs.append(engineTestEnv())
        ConfigStore.saveConfig(FanConfig(mode: .ai, preset: .balanced, envCompensation: false))
        let smc = makeFanSMC()
        smc.set("Tp01", 70); smc.set("PSTR", 30); smc.set("F0Ac", 3000)
        let clock = FakeClock()
        let col = EngineCollector()
        let engine = makeEngine(smc: smc, clock: clock, collector: col)
        clock.advance(3); engine.beat()
        expectEqual(ConfigStore.loadStatus()?.calibrating, true, "⑤ 有扇进观察期")
        smc.resetForTesting()          // 校准中途：风扇读取全失败
        smc.set("Tp01", 70); smc.set("PSTR", 30)
        for i in 0..<900 {
            if i % 40 == 0 { smc.set("Tp01", 70 + Double(i % 80) / 80) }   // ±0.5° 微跳
            clock.advance(3); engine.beat()
        }
        expect(col.logs.contains { $0.contains("校准超时") },
               "⑤ 风扇读取全失败期超时仍可达（原缺陷=永不触发）")
        expect(ConfigStore.loadStatus()?.calibrating != true, "⑤ 超时后退出校准")
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        for d in envDirs { try? FileManager.default.removeItem(at: d) }
    }
}

// MARK: - R35：落盘失败保留脏旗（静默降级可以，静默失效不可以）

/// 阶段设计让断言真正有牙（学习发生在落盘之前，故必须在"失败日志刚出现"那一拍
/// 冻结学习，才能把"保留脏旗"与"清旗后靠新样本重新置脏"两种实现区分开）：
///   ① 可写目录 + 稳态学习 → 落盘成功，磁盘有数据且无失败日志
///   ② 目录改只读 → 出现一条失败日志后立刻冻结学习（温度每拍跳变，稳态门不过）
///      → 脏旗必须仍在（旧实现无条件清旗，此处即红），且失败日志按边沿只一条
///   ③ 恢复可写（学习仍冻结）→ 只有脏旗保留才会重试落盘，磁盘追平内存
func testPersistenceFailureRetries() {
    group("落盘失败保留脏旗(R35)")
    let dir = engineTestEnv()
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
        try? FileManager.default.removeItem(at: dir)
    }
    ConfigStore.saveConfig(FanConfig(mode: .ai, aiTargetTemp: 76, envCompensation: false))
    seedLearnTable()
    let smc = makeFanSMC(); smc.set("Tp01", 78); smc.set("PSTR", 30)
    let clock = FakeClock()
    let col = EngineCollector()
    let engine = makeEngine(smc: smc, clock: clock, collector: col)
    func failLogs() -> [String] { col.logs.filter { $0.contains("落盘失败") } }
    var jitterTick = 0
    /// 一拍：follow=true 让 mock 风扇跟上命令（避免反馈故障排除学习）；
    /// jitter 用自带计数器严格交替 78/82（温差 4°/拍 ≫ 稳态门 0.12°C/s），
    /// 不依赖时钟奇偶——否则与上一拍同温，会再混进一个稳态样本
    func beat(_ follow: Bool = true, jitter: Bool = false) {
        if jitter { jitterTick += 1; smc.set("Tp01", jitterTick % 2 == 0 ? 78 : 82) }
        engine.beat()
        if follow, let tg = smc.lastWrite("F0Tg") { smc.set("F0Ac", tg) }
        clock.advance(3)
    }
    // ①
    for _ in 0..<24 { beat() }
    expect(engine.thermalLearn.sampleTotal > 0, "① 稳态学习已发生（得 \(engine.thermalLearn.sampleTotal)）")
    expect(failLogs().isEmpty, "① 可写目录下无失败日志")
    expect((ConfigStore.loadLearn()?.sampleTotal ?? 0) > 0, "① 首个节流周期已落盘")
    // ②
    try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    var guard1 = 0
    while failLogs().isEmpty && guard1 < 40 { beat(); guard1 += 1 }
    expect(failLogs().count == 1, "② 出现落盘失败日志（跑了 \(guard1) 拍）")
    beat(false, jitter: true)                    // 过渡拍（可能仍记一个样本）后再冻结
    let frozenSamples = engine.thermalLearn.sampleTotal
    for _ in 0..<40 { beat(false, jitter: true) }
    expectEqual(engine.thermalLearn.sampleTotal, frozenSamples, "② 学习已冻结（前提成立）")
    expect(engine.learnDirty, "② 写失败后脏旗保留（旧实现无条件清旗 → 此断言红）")
    expectEqual(failLogs().count, 1, "② 多个失败周期只打一条边沿日志（得 \(failLogs().count)）")
    expect(failLogs().first?.contains("learn") ?? false, "② 日志点名失败的持久化项")
    expect((ConfigStore.loadLearn()?.sampleTotal ?? 0) < frozenSamples,
          "② 磁盘落后于内存（写失败，未落盘的增量仍在内存）")
    // ③
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
    for _ in 0..<24 { beat(false, jitter: true) }
    expectEqual(ConfigStore.loadLearn()?.sampleTotal, frozenSamples,
                "③ 恢复可写后靠保留的脏旗重试落盘，磁盘追平内存")
    expect(!engine.learnDirty, "③ 重试成功后清旗")
}

// MARK: - R97 测试债：beat() 第 1 轮拆分（采集/调度相位）两次变异跑不红暴露的边界缺口

// 债①：坏读 hold 拍的调度间隔必须沿用 currentLoopInterval（不得重置为 LOOP_INTERVAL_DEFAULT）。
// 观测点：EngineCollector.schedules（hooks.schedule 的逐拍捕获）。
// 变异复验口径：编排层 badReadHold 分支改 scheduleNext(interval: LOOP_INTERVAL_DEFAULT)
// 后断言③必红（得 3 ≠ 10）；还原后绿。
func testBadReadHoldKeepsCurrentInterval() {
    group("坏读 hold 拍调度沿用当前间隔(R97)")
    var envDirs: [URL] = []
    envDirs.append(engineTestEnv())
    ConfigStore.saveConfig(FanConfig(mode: .curve, preset: .balanced, envCompensation: false))
    let smc = makeFanSMC(); smc.set("Tp01", 60); smc.set("TB0t", 30); smc.set("PSTR", 30)
    let clock = FakeClock()
    let col = EngineCollector()
    let engine = makeEngine(smc: smc, clock: clock, collector: col)
    // 恒温 60° 两拍进稳态调度。第 2 拍 computeNextInterval 的推导（独立判据，非实现转述）：
    // tempChange=0（≤1）、60° 非热（<80）非 warm（<70）、非电池、输出 17.92%
    //（balanced 曲线 60° 的 smoothstep 值，口径见 testCurveLookupSemantics）未全最低
    // 且 ≤25（不触发回落短间隔）→ LOOP_INTERVAL_COOL = 10s。
    engine.beat(); clock.advance(3)
    engine.beat()
    expect(col.schedules.last == 10.0,
           "前置：60° 恒温稳态调度已进入 COOL(10s)（得 \(col.schedules.last ?? -1)）")
    // 骤降 35° > glitchDrop(30°) → smooth() 判坏读 hold（返回 nil，最多沿用 3 拍）。
    // 注意 hold 在采集相位内早退，先于卡死门/偏低门，故 25° 不会被误判失真。
    smc.set("Tp01", 25)
    clock.advance(10)
    engine.beat()
    // 路径钉住：hold 拍只刷新旧快照时间戳（传感器读数仍是上一拍 60°），
    // 区别于故障路径（controlFault=true）与正常路径（快照更新为本拍读数 25°）。
    expect(ConfigStore.loadStatus()?.sensors.cpuDie == 60,
           "hold 拍 status 仍为旧快照（得 \(ConfigStore.loadStatus()?.sensors.cpuDie ?? -1)°，证明走 badReadHold 早退）")
    expect(col.schedules.last == 10.0,
           "hold 拍调度沿用 currentLoopInterval(10s)（得 \(col.schedules.last ?? -1)，重置为 DEFAULT(3s) 则本断言红）")
    FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
    for d in envDirs { try? FileManager.default.removeItem(at: d) }
}

// 债②：决策相位的温度输入必须是平滑温度 temp，不是 rawTemp。
// 变温场景才有区分度（首拍 smooth 直通、恒温即收敛，temp≡rawTemp 抓不住偷换）。
// 观测点：status.decisionTrace.temp（AI 模式每拍落盘的决策输入，ControlEngine persist 段
// `temp: temp`）。期望值的独立推导：alphaUp=0.35（FanControlLaw tuning 默认值），
// 第 2 拍平滑值 = 70 + 0.35×(85−70) = 75.25。
// 变异复验口径：编排层 `let temp = sample.temp` 改为 `sample.rawTemp` 后断言②必红（得 85）。
func testSmoothedTempFeedsDecision() {
    group("变温决策输入为平滑温度(R97)")
    var envDirs: [URL] = []
    envDirs.append(engineTestEnv())
    ConfigStore.saveConfig(FanConfig(mode: .ai, aiTargetTemp: 76, envCompensation: false))
    let smc = makeFanSMC(); smc.set("Tp01", 70); smc.set("TB0t", 30); smc.set("PSTR", 45)
    let clock = FakeClock()
    let col = EngineCollector()
    // 绕过冷启动观察期：校准期 effectiveMode 被语义化为 auto，decisionTrace 恒 nil
    seedLearnTable()
    let engine = makeEngine(smc: smc, clock: clock, collector: col,
                            powerComponents: { (40, 15) })
    engine.beat()
    // 首拍直通（smooth 首调用 prev=nil → 返回 rawTemp 本身）：先证观测点可用——
    // AI 生效（decisionTrace 非 nil）且决策输入即本拍温度 70（显式常量期望）。
    expectClose(ConfigStore.loadStatus()?.decisionTrace?.temp ?? -1, 70, 1e-9,
                "首拍决策输入 70（观测点自检；得 \(ConfigStore.loadStatus()?.decisionTrace?.temp ?? -1)）")
    smc.set("Tp01", 85)
    clock.advance(3)
    engine.beat()
    expectClose(ConfigStore.loadStatus()?.decisionTrace?.temp ?? -1, 75.25, 1e-9,
                "第 2 拍决策输入 = 平滑 75.25（70+0.35×15；得 \(ConfigStore.loadStatus()?.decisionTrace?.temp ?? -1)，若用 rawTemp 则得 85）")
    FanCtlPaths.setOverridesForTesting(supportDir: nil, logDir: nil)
    for d in envDirs { try? FileManager.default.removeItem(at: d) }
}
