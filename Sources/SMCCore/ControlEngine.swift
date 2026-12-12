import Foundation
import Dispatch

// MARK: - 控制引擎（fanctld 主循环的每拍状态机，daemon 与测试共用）
//
// 此前主循环是 fanctld main.swift 的顶层脚本 + ~40 个全局变量：纯函数虽已提取到
// SMCCore 并被 fanctltests 覆盖，但"接线"（force 旁路/排除条件/故障协议/边沿日志）
// 零测试覆盖——v2.6/v2.7 的 bug 几乎全部出在这一层。本类型把全部主循环状态与
// 每拍逻辑收拢为可注入的引擎：SMC 用 SMCIO 协议注入 MockSMC，文件 IO 走 ConfigStore
// （FanCtlPaths.setOverridesForTesting 重定向到临时目录），时间/日志/调度/电源/功耗
// 采样以 Hooks 闭包注入。fanctltests 用 FakeClock + MockSMC 真实跑拍、断言 SMC 写入
// 序列——引擎测试覆盖的就是被执行的那份代码。
//
// main.swift 只保留壳层：SMC 初始化、root 守卫、信号、看门狗、文件监控、睡眠注册、
// 定时器与日志函数，全部通过 Hooks/公开方法与引擎交互。

// 自适应循环间隔边界（秒）与写入节流（原 fanctld 顶层常量，随引擎迁入）
public let RPM_DEADBAND = 40.0           // 目标变化小于此值不重写，减少 SMC 写入
public let REASSERT_LOOPS = 20           // 每 N 循环强制重写一次（防睡眠唤醒后 SMC 复位强制模式）
// R43：一把风扇连续失联满这么久才交还系统调度（去抖，见 beat 内注释；默认 3s 拍约 2 拍）
public let FANLOSS_HANDBACK_SECONDS: TimeInterval = 6.0

public let LOOP_INTERVAL_MIN: TimeInterval = 1.0
public let LOOP_INTERVAL_DEFAULT: TimeInterval = 3.0

/// 4.0 B2 校准成熟桶数：观察期把系统自控平衡写进学习表，≥2 个采信桶（各 ≥3 样本）
/// 即可接管；负载期桶由 AI 控制期自身补齐——校准只负责"起步不从公式种子猜"
public let CALIBRATION_MATURE_BUCKETS = 2
/// 观察期稳态样本兜底（温度单点徘徊、桶数迟迟不到 2 时的接管路径）
public let CALIBRATION_MIN_SAMPLES = 12
/// 观察期超时（秒）
public let CALIBRATION_MAX_SECONDS: TimeInterval = 45 * 60
public let LOOP_INTERVAL_STABLE: TimeInterval = 5.0
public let LOOP_INTERVAL_COOL: TimeInterval = 10.0
public let LOOP_INTERVAL_IDLE: TimeInterval = 20.0

/// 单拍种类（R97，R96 方案 A 第 4 条）：fastApply = 拖滑块/配置即写触发的即效拍。
/// 阶段函数统一从 kind 推导语义分叉（不推进 dt 基准/故障门不计时/不跑统计/调度固定
/// 2s 跟进拍），不再各自接收 fastConfigApply: Bool——Bool 只留在 beat() 入口边界
/// 并在此推导一次，防 Bool/枚举双轨漂移。
enum BeatKind {
    case normal
    case fastApply
    var isFastApply: Bool { self == .fastApply }
}

/// 采集相位产物（R97 方案 A 第 1 轮）：ok = 本拍输入快照；三个故障/降级分支只携带
/// 判定结果——降级落盘 + 调度是编排决策，留在 beat()（R96 风险点 2 修正：早退路径
/// 实为三条，含 smooth 坏读 hold，方案表原文漏数）。
enum SampleOutcome {
    case ok(Sample)
    case tempFail
    case badReadHold
    case sensorFault(ControlFaultReason)
}

/// 本拍输入快照：采集相位的全部下游消费字段。temp 是 controller.smooth() 的输出——
/// 决策相位（曲线查表/学习查表/评测记账）以平滑温度为准；valleyEnv（谷值环境，物理
/// 量测）与 envTemp（生效环境 = override ?? 谷值）分开携带，学习/统计相位两者都用。
struct Sample {
    let readings: SensorReadings
    let rawTemp: Double
    let temp: Double
    let onBattery: Bool
    let powerWatts: Double?
    let valleyEnv: Double?
    let envTemp: Double?
    let nightActive: Bool
}

/// 决策相位产物（R97 方案 A 第 2 轮）：管线决策本体 + AI 管线产物 + 影子四候选 +
/// 下游相位消费的衍生标量。hysteresisHold/overshootNow 在执行/学习相位才赋值，
/// 不属于本结构（留编排层 var）；envOff/nandTemp/battTemp/aiIdleNow 无下游消费，
/// 收在 computeDecision 内部。
struct BeatDecision {
    let decision: FanPipeline.Decision
    let reason: ControlReason   // aiIdle 覆盖后的主因
    let aiPercent: Double?
    let aiIntent: AIIntent?
    let curveTargetPercent: Double?
    let learnedNow: Double?
    let shadowModelNow: Double?
    let shadowTableNow: Double?
    let shadowModelTarget: Double?
    let shadowTableTarget: Double?
    let palmComp: Double
    let aiTargetEff: Double
    let quietActive: Bool
    let guardArmedThisBeat: Bool
}

/// 执行相位·写产物（R99 方案 A 第 3a 轮）：写循环/故障试探/交还子分支的局部量回传。
/// writtenRPM 仅供统计相位拼 FanStatusEntry；appliedPercent(s) 会被交还子分支清零，
/// 故出入都必须过函数；appliedWriteSucceeded 是影子采样门（只认"真写下去"的拍）。
struct FanWriteResult {
    let writtenRPM: [Int: Double]
    let appliedPercent: Double
    let appliedPercents: [Double]
    let appliedWriteSucceeded: Bool
}

public final class ControlEngine {

    // MARK: - 环境注入（生产由 main.swift 接线，测试用 Mock/Fake）

    public struct Hooks {
        /// 当前时间（beat 内所有时间语义的单一来源，测试注入 FakeClock）
        public let now: () -> Date
        /// 日志（生产接 log()，测试收集到内存）
        public let log: (String) -> Void
        /// 安排下一拍（0 = 立即；生产接主队列定时器，引擎只负责算间隔）
        public let schedule: (TimeInterval) -> Void
        /// 是否电池供电
        public let onBattery: () -> Bool
        /// 分项功耗当前值（powermetrics 采样器）
        public let powerComponents: () -> (cpu: Double?, gpu: Double?)
        /// 分项功耗采样间隔自适应
        public let setPowerInterval: (TimeInterval) -> Void
        /// R38：产生 status 的 daemon 版本串（fanctld 传入编译期常量）。nil = 调用方未注入
        /// （测试与快照工具），字段就不落盘——与"旧 daemon 没这字段"同形，不造假
        public let daemonVersion: String?

        public init(now: @escaping () -> Date,
                    log: @escaping (String) -> Void,
                    schedule: @escaping (TimeInterval) -> Void,
                    onBattery: @escaping () -> Bool,
                    powerComponents: @escaping () -> (cpu: Double?, gpu: Double?),
                    setPowerInterval: @escaping (TimeInterval) -> Void,
                    daemonVersion: String? = nil) {
            self.now = now
            self.log = log
            self.schedule = schedule
            self.onBattery = onBattery
            self.powerComponents = powerComponents
            self.setPowerInterval = setPowerInterval
            self.daemonVersion = daemonVersion
        }
    }

    public let hooks: Hooks
    public let fans: FanActuating
    public let sensors: TemperatureSensors

    // MARK: - 主循环状态（自 main.swift 逐字段迁入，语义不变）

    public private(set) var config: FanConfig
    public private(set) var lastConfigMTime: Date   // ConfigWatch 事件去重读（跨模块）
    var controller = FanCurveController()
    public private(set) var aiController = AIController()
    /// v3.8 硬件画像：init 采集一次（慢变量），随每拍 status 下发
    public private(set) var hardwareProfile: HardwareProfile?
    public private(set) var thermalLearn: ThermalLearn
    public private(set) var aiMetrics: AIControlMetrics
    // 4.0.1（4.1-A1）：dt 账本独立于评测指标——生命周期 = 控制律版本，用户切换
    // 目标档位不再清零。落盘 dt-ledger.json（60s 节流 + 睡眠/退出全量落盘）
    public private(set) var dtLedger: DTLedgerState
    // 第一性原理 Phase 1：影子前馈账本。只读测量（不参与任何控制决策/写入），
    // 生命周期同 dt-ledger：跨启动、跨目标档累计，控制律结构变更时手动删文件重攒。
    public private(set) var shadowFF: ShadowFFLedger
    var aiMetricsUserTarget: Double? = nil   // 评测的用户目标基准（有效目标随环境/夜间漂移，不能用作重置判据）
    var thermalModel: ThermalModel
    // public private(set)：落盘重试语义需要被引擎测试观察（同 thermalLearn/aiMetrics 惯例）
    public private(set) var learnDirty = false
    public private(set) var modelDirty = false
    public private(set) var dtLedgerDirty = false
    public private(set) var shadowFFDirty = false
    // R35：落盘失败的边沿日志标志（静默降级可以，静默失效不可以）
    var persistenceFailedLogged = false
    var envCompLogged = false
    var lastAIOutput: Double? = nil
    var lastAIIntent: AIIntent? = nil
    // R89 L5 元学习：热模型前馈信任的边沿记忆（nil = 尚未表态，首拍不日志）
    var lastFeedTrust: Bool? = nil
    var prevSmoothedTemp: Double? = nil
    var prevBaseTarget: Double? = nil
    var lastLearnAt: Date? = nil
    var prevRawTemp: Double = 0
    var aiIdleActive = false
    var lastWrittenRPM: [Int: Double] = [:]
    var forcedModeActive = false
    var writeHealth = WriteHealth()
    var feedbackHealth = FanFeedbackHealth()
    var tempFailCount = 0
    var loopCount = 0
    var lastOnBattery: Bool? = nil
    var failsafeActive = false
    var ssdGuardActive = false
    var ssdCriticalActive = false
    var batteryGuardActive = false
    var batteryCriticalActive = false
    var currentLoopInterval: TimeInterval = LOOP_INTERVAL_DEFAULT
    var statsAccumSeconds: Double = 0
    var lastLoopStart: Date? = nil
    var lastStatusSummary: String = ""
    var forceWriteCounter: Int = 0
    var lastStatusWrite: Date = .distantPast
    var lastStatus: DaemonStatus?
    var targetUnreachable = false
    var targetUnreachableSince: Date? = nil
    var targetUnreachableLogged = false
    // R77：AI 全力散热（targetUnreachable 的前置弱信号）。时长计时器必须活在 daemon 里——
    // 此前 App 自己计时，UI 进程一重启就归零，"持续 20s"实际测不准；且阈值与 daemon 分叉。
    // 这里只做"是否已满 20s"的边沿状态，落盘值见 status 组装处。
    var aiHighEffortState = false
    var aiHighEffortSince: Date? = nil
    var boostExpiredLogged = false
    var passiveModeLogged = false
    // 4.0 B2 冷启动校准：非持久化状态——学习表是真状态，重启后自然续上/结束；
    // calibrationSamples 只计本观察期新采样本（重置学习数据时同步清零）
    var calibrating = false
    var calibratingStartedAt: Date? = nil
    var calibrationSamples = 0
    // 4.0 审查修复：超时 latch——45 分钟超时接管后，同条件下顶部门控不再自动
    // 拉回观察期。原缺陷：超时置 calibrating=false，但下一拍 calibrationDue 仍为
    // true（条件未变）→ 立即重进并把 45 分钟窗口重置，"超时接管"实为"窗口重置"，
    // 稳态样本永不增长的负载形态下 AI 永不接管、日志每 45 分钟自相矛盾一对。
    // 解除时机：离开 AI 模式（用户重新选择 = 重新给观察窗）或重置学习数据。
    var calibrationTimedOut = false
    var horizonWarned: Set<String> = []   // v3.6.2（F5）：异常久远截止时间只告警一次
    var lastProbeTime = Date.distantPast
    var probeVerifyLoops = 0
    // R43：失联风扇的处置状态。invisibleFanSince = "从何时起一直读不到"（去抖计时），
    // handedBackInvisibleFans = 已交还的边沿记忆（恢复可见即清除）——见 beat 内注释
    var invisibleFanSince: [Int: Date] = [:]
    var handedBackInvisibleFans: Set<Int> = []
    var stuckDetector = StuckSensorDetector()       // v2.8 传感器卡死一致性门
    var belowAmbientSeconds = 0.0                    // v3.0 读数偏低门（秒制，累计钳顶 90）
    var belowAmbientFaulted = false                  // 偏低门锁存：≥90s 触发、衰减到 0 才解除
    var lastPlausibleEnvTemp: Double? = nil         // 读数偏低期谷值会被"贴近芯片"检查判 nil，保留最近合理值
    var aiCyclingGuardActive = false                // 启停循环抑制边沿日志
    var prevStatsAppliedPercent: Double? = nil      // 调速次数统计的上一拍输出
    // v3.7（P3 节流）：学习地图快照只在样本数变化时重算重发，其余拍复用——
    // 否则 status 变化感知会打穿节流（每次学习都触发写盘）；同时避免每拍编码 28 桶
    var lastLearnMapSamples = -1
    var lastLearnMap: [ThermalLearn.LearnedPoint]? = nil
    var statsKeeper: StatsSampler

    // MARK: - 看门狗心跳（跨线程读：主队列写、watchdog 队列读，锁保护）

    private let watchdogLock = NSLock()
    private var heartbeatValue = DispatchTime.now()
    private var suspended = false

    /// 看门狗心跳（watchdog 线程读）
    public func heartbeat() -> DispatchTime {
        watchdogLock.lock(); defer { watchdogLock.unlock() }
        return heartbeatValue
    }
    /// 看门狗判挂死依据之一：主循环是否声明挂起（watchdog 线程读）
    public var isSuspendedForSleep: Bool {
        watchdogLock.lock(); defer { watchdogLock.unlock() }
        return suspended
    }
    private func touchHeartbeat() {
        watchdogLock.lock()
        heartbeatValue = DispatchTime.now()
        watchdogLock.unlock()
    }

    // MARK: - 初始化（含启动清洗/衰减/战报恢复，原 main.swift 启动段迁入）

    public init(fans: FanActuating, sensors: TemperatureSensors, hooks: Hooks) {
        self.fans = fans
        self.sensors = sensors
        self.hooks = hooks
        self.config = ConfigStore.loadConfig().sanitized()
        self.lastConfigMTime = ConfigStore.configModificationDate() ?? .distantPast
        self.thermalLearn = ConfigStore.loadLearn() ?? ThermalLearn()
        let cfgUserTarget = config.aiTargetTemp ?? 76
        self.aiMetrics = ConfigStore.loadAIMetrics() ?? AIControlMetrics(targetTemp: cfgUserTarget,
                                                                         userTargetTemp: cfgUserTarget)
        // 4.0.1（4.1-A1）：dt 账本独立加载（不随下方评测指标重置判据清零）
        self.dtLedger = ConfigStore.loadDTLedger() ?? DTLedgerState()
        // 第一性原理 Phase 1：影子账本同哲学——独立加载，不参与任何重置判据
        self.shadowFF = ConfigStore.loadShadowFF() ?? ShadowFFLedger()
        // 评测账本跨启动重置判据：持久化的"用户目标"（v2.9 起单独存，
        // targetTemp 已改为随环境/夜间漂移的有效目标，不能再用作比对）
        let savedUserTarget = aiMetrics.userTargetTemp ?? aiMetrics.targetTemp
        if abs(savedUserTarget - cfgUserTarget) > 0.5 {
            self.aiMetrics = AIControlMetrics(targetTemp: cfgUserTarget, userTargetTemp: cfgUserTarget)
        }
        self.aiMetricsUserTarget = cfgUserTarget
        self.thermalModel = ConfigStore.loadModel() ?? ThermalModel()
        // R30：b 贴地时重置辨识（预测本已 nil，不改控制；见 ThermalModel.resetIfUnusable）
        var modelResetReason: String?
        if thermalModel.resetIfUnusable(reason: &modelResetReason) {
            if let msg = modelResetReason { hooks.log(msg) }
            modelDirty = true
        }

        // 启动时清洗历史污染数据——阈值随启动时的环境估计修正（v2.9）：
        // 原判据隐含 25°C 室温，热带/夏季重载下 65°/55% 是合法物理，
        // 旧实现在每次启动时把它清零重学，学习永远无法稳定。
        // 用户显式设置 envTempOverride 时不信任代理，清洗与其余 envOff 同口径
        let startupEnv = config.envTempOverride ?? sensors.ambientEstimate(now: hooks.now())
        let cleanedBuckets = thermalLearn.sanitizeCorruptedBuckets(envTemp: startupEnv)
        if cleanedBuckets > 0 {
            learnDirty = true
            hooks.log("热经验学习: 清洗 \(cleanedBuckets) 个污染桶"
                + (startupEnv.map { String(format: "（环境 %.0f°C，阈值已随环境修正）", $0) } ?? "（低温<75°C 但学到>80%输出，疑似手动模式残留）"))
        }
        // 启动时时间衰减：超过 14 天未更新的桶样本数减半（时钟走注入单一来源，P7）
        let decayedBuckets = thermalLearn.decayStaleBuckets(now: hooks.now())
        if decayedBuckets > 0 {
            learnDirty = true
            hooks.log("热经验学习: 衰减 \(decayedBuckets) 个过时桶（>14天未更新，样本数减半）")
        }
        // 每日统计：停机跨天先归档旧战报
        let restored = StatsSampler.restore(saved: ConfigStore.loadStats(), now: hooks.now())
        if let stale = restored.toArchive {
            ConfigStore.archiveDay(stale)
            hooks.log("归档停机前战报: \(stale.date)")
        }
        self.statsKeeper = restored.sampler
        // v3.8 硬件画像：启动采集一次（慢变量，进程内不变），随 status 下发。
        // 单源失败各自降级，画像照常产出——陌生机器 issue 的"这台机器长什么样"
        self.hardwareProfile = HardwareProfile.collect(fans: fans, sensors: sensors,
                                                       now: hooks.now())
        hooks.log("硬件画像: \(hardwareProfile?.oneLine ?? "采集失败")")
    }

    // MARK: - 睡眠/唤醒/退出交接（原 SleepHandler 内联逻辑迁入）

    /// 系统入睡（主队列调用）：交还调度 + 落盘全部学习/统计状态
    public func enterSleep() {
        setSuspended(true)
        if forcedModeActive {
            fans.restoreAutoAll()
            forcedModeActive = false
            lastWrittenRPM.removeAll()
            hooks.log("系统入睡：已交还自动调度")
        }
        flushAll()
    }

    /// 系统唤醒（主队列调用）：清理残留状态、重扫传感器、立即跑一拍
    public func wake() {
        setSuspended(false)
        fans.invalidateFanLimits()   // v3.4.1：唤醒重读风扇 Mn/Mx（固件可能重置）
        fans.restoreAutoAll()
        controller.invalidateTemp()
        controller.clearOutput()
        aiController.reset()
        forcedModeActive = false
        lastWrittenRPM.removeAll()
        aiIdleActive = false
        prevRawTemp = 0
        prevSmoothedTemp = nil
        prevBaseTarget = nil
        currentLoopInterval = LOOP_INTERVAL_DEFAULT
        lastLoopStart = nil
        stuckDetector.reset()
        writeHealth.reset()          // R35：睡前的闭环故障锁存/基线属上一段清醒会话
        feedbackHealth.resetForWake()  // R35 审查：故障退避 streak 跨会话保留（见该方法注释）
        belowAmbientSeconds = 0
        belowAmbientFaulted = false
        lastPlausibleEnvTemp = nil
        // 唤醒残留状态清理（v2.8 审查 P3）：故障计数/试探期/压不住/冲刺超时日志
        // 都属于"上一次清醒会话"的上下文，带着它们进入新会话会误触发或漏报
        tempFailCount = 0
        probeVerifyLoops = 0
        lastProbeTime = .distantPast
        // R43：失联计时与边沿记忆属于"上一次清醒会话"——wake 上方已 restoreAutoAll 把
        // 全部风扇（含不可见的）交还过一遍，留着旧记忆会让醒后仍失联的那把不再补交还
        invisibleFanSince.removeAll()
        handedBackInvisibleFans.removeAll()
        targetUnreachable = false
        targetUnreachableSince = nil
        targetUnreachableLogged = false
        // R77：全力散热计时器同理——"已持续 20s"的语义不能跨过一次睡眠
        aiHighEffortState = false
        aiHighEffortSince = nil
        // R77：启停抑制边沿记忆同步复位。上面已 aiController.reset()（把 cyclingGuardArmed
        // 置 false），但"上一次是否武装"若留在 true，醒来第一拍就会打出一条假边沿日志
        // "抑制解除，恢复空闲交还评估"，且文案时长取自 currentGuardSeconds（已被 reset 清零）
        // → 出现"解除 0 分钟"这种自相矛盾的日志。抑制针对的是上一次清醒会话的循环，
        // 醒后本就该重新判定，故对齐到"未武装"。
        aiCyclingGuardActive = false
        boostExpiredLogged = false
        sensors.rescanAllSensors()
        hooks.schedule(0)
        hooks.log("系统唤醒：重新接管")
    }

    /// 退出前落盘（SIGTERM/看门狗外的正常退出路径）
    public func shutdownSave() {
        flushAll()
    }

    /// 全量落盘（入睡/退出共用）。R35：返回值不再被丢弃——失败时置脏旗让主循环
    /// 下个节流周期重试并记一条日志（进程随后可能被 launchd 拉起，静默丢数不可接受）
    private func flushAll() {
        var failed: [String] = []
        if !ConfigStore.saveStats(statsKeeper.stats) { failed.append("stats") }
        if !ConfigStore.saveLearn(thermalLearn) { learnDirty = true; failed.append("learn") }
        if !ConfigStore.saveModel(thermalModel) { modelDirty = true; failed.append("model") }
        if !ConfigStore.saveAIMetrics(aiMetrics) { failed.append("ai-metrics") }
        if !ConfigStore.saveDTLedger(dtLedger) { dtLedgerDirty = true; failed.append("dt-ledger") }
        if !ConfigStore.saveShadowFF(shadowFF) { shadowFFDirty = true; failed.append("shadow-ff") }
        if !failed.isEmpty {
            hooks.log("落盘失败(\(failed.joined(separator: ", ")))：数据保留待重试")
        }
    }

    private func setSuspended(_ value: Bool) {
        watchdogLock.lock()
        suspended = value
        if !value { heartbeatValue = DispatchTime.now() }   // 唤醒即重置心跳，防误判挂死
        watchdogLock.unlock()
    }

    // MARK: - 每拍主逻辑（原 runControlLoop 逐行迁入）

    /// v3.6.2（F5）：截止时间卫生。App 正常只写 15/30 分钟；超过 24h 的 horizon
    /// 只可能来自手改/损坏的 config.json——不忽略会把静音封顶/冲刺全速钉死数年。
    /// 冲刺侧由调用方把"异常"并入过期路径（恢复 auto），静音侧视为未设置。
    private func saneHorizon(_ date: Date?, label: String) -> Date? {
        guard let d = date else { return nil }
        // 判据本体在 OverlayWindow（daemon/App/MCP 三入口同源，R85），这里只多一句一次性告警
        if OverlayWindow.effective(until: d, now: hooks.now()) == nil {
            if !horizonWarned.contains(label) {
                horizonWarned.insert(label)
                hooks.log("\(label)截止时间异常久远（\(d)），已忽略——正常写入 ≤30 分钟")
            }
            return nil
        }
        return d
    }

    public func beat(fastConfigApply: Bool = false) {
        touchHeartbeat()   // 看门狗心跳：主队列仍在处理事件即为存活信号
        if isSuspendedForSleep { return }
        // R97：Bool 只停留在入口边界，阶段函数一律收 kind（单轨推导，防双轨漂移）。
        // beat() 体内未抽取相位的 fastConfigApply 直读留待第 2/3 轮随抽取一并切换。
        let kind: BeatKind = fastConfigApply ? .fastApply : .normal
        let loopStart = hooks.now()
        // 计算本拍实际经过时间（正常拍）。fastConfigApply 不推进时间基准，
        // 因此 AI dt 和统计采样反映的是真实控制周期，不受配置抖动干扰。
        let actualInterval: TimeInterval
        if !fastConfigApply {
            if let last = lastLoopStart {
                let elapsed = loopStart.timeIntervalSince(last)
                // 钳制：睡眠唤醒/时钟跳变后 elapsed 可能极大，限制到合理范围。
                // R77：改用 FanDt 单一定义——此前这里钳到 20s，而注释里写的"AIController 内部
                // 另有 [0.5,15] 钳制"正是那处静默漂移（15 会把 °C/s 与 P/D 增量口径放宽 25%）。
                // 现在三处（引擎/AI/LearningGate）同源；非有限值退回标称 3s 而不是把 NaN 传下去。
                actualInterval = FanDt.clamped(elapsed)
            } else {
                actualInterval = currentLoopInterval
            }
            lastLoopStart = loopStart
        } else {
            actualInterval = currentLoopInterval
        }
        if !fastConfigApply { loopCount += 1 }

        // AI 热经验重置请求
        applyPendingLearnReset()

        // 1. 热加载配置
        let mtime = ConfigStore.configModificationDate() ?? .distantPast
        if mtime != lastConfigMTime {
            lastConfigMTime = mtime
            let newConfig = ConfigStore.loadConfig().sanitized()
            if newConfig != config {
                // 任何模式切换都重置 shape() 状态：
                // shape() 的 maxStepDown=6%/拍 是为同模式内的平滑过渡设计的，
                // 模式切换时旧 lastAppliedPercent 会拖累新目标（如 manual 100% → curve 30%，
                // shape 每拍只降 6%，需 12 拍≈36s 才到位）。clearOutput 让新模式从目标值直接起步。
                if newConfig.mode != config.mode {
                    controller.clearOutput()
                    hooks.log("模式切换 \(config.mode.rawValue)→\(newConfig.mode.rawValue)，重置 shape() 状态")
                }
                if newConfig.mode == .ai && config.mode != .ai {
                    aiController.reset()
                    lastAIOutput = nil
                    lastAIIntent = nil
                    aiIdleActive = false
                }
                // AI 目标温度变化：只重置评测指标（aiMetricsUserTarget 基准在下个评测拍生效），
                // 不清空学习数据（v2.9）。物理依据："稳住温度 T 需要多少风量"是散热系统
                // 的静态属性，与目标设定无关——闭环平衡点上输出与温度一一对应；
                // 目标变化只改变 ±4° 学习采样窗口。旧实现清空全部热经验（含 curve 模式
                // 积累的、与目标无关的数据），用户在 72/76/80 档位间切换一次就损失数周学习。
                if let oldTarget = config.aiTargetTemp, let newTarget = newConfig.aiTargetTemp,
                   abs(oldTarget - newTarget) > 0.5 {
                    hooks.log("AI 目标温度变化 \(oldTarget)→\(newTarget)，评测指标将在下次 AI 评测时重置（学习数据保留）")
                }
                config = newConfig
                hooks.log("配置已更新: mode=\(config.mode.rawValue) manual=\(Int(config.manualPercent))%"
                    + (config.fanOffsets != nil ? " offsets=\(config.fanOffsets!)" : "")
                    + (config.aiTargetTemp != nil ? " target=\(Int(config.aiTargetTemp!))°C" : ""))
            }
        }

        // 冲刺超时兜底：App 崩溃/退出后 config 保持 manual 100% 无限持续
        // （冲刺结束时间只存在 App 的 UserDefaults，daemon 读不到）。
        // boostUntil 过期 → 本拍起视为 auto 交还系统，直到 App 恢复并写入新配置。
        // 不修改 config 本身：App 重启后 init 仍能按 UserDefaults 恢复冲刺前状态。
        var effectiveConfig = config
        // 判据本体走 OverlayWindow（三入口同源）；仍调一次 saneHorizon 是为了保留
        // "冲刺截止时间异常久远"那句一次性告警——判据搬家不该顺带弄丢诊断信息。
        _ = saneHorizon(config.boostUntil, label: "冲刺")
        let boostExpired = OverlayWindow.boostExpired(config: config, now: hooks.now())
        if boostExpired, config.mode == .manual {
            effectiveConfig.mode = .auto
            if !boostExpiredLogged {
                hooks.log("冲刺超时已过，交还系统调度（等待 App 恢复）")
                boostExpiredLogged = true
            }
        } else {
            boostExpiredLogged = false
        }

        // 4.0 冷却/校准门控（统一"AI 不可信门"）：两种情况把控制语义化为 auto——
        //   a) 无风扇机器（passive，如 MacBook Air）：曲线/AI/手动均无物理对象；
        //   b) 冷启动校准期：用户选 AI 但学习表未成熟（无采信桶且本观察期样本
        //      < 12）——先观察系统自控的实际平衡写进学习表，成熟后下一拍接管
        //      （AI 播种链 learned 优先，从经验起步而非公式种子猜）。
        // 不修改 config 本身（App 模式选择保留用户意志）；各打一次边沿日志。
        let passiveMachine = detectPassiveMachine()
        // 超时 latch 解除时机：离开 AI 模式（用户重新选择 = 重新给观察窗），
        // 或本就无扇可校准（passive 门接管语义）。AI 在选期间 latch 恒保持。
        updateCalibrationState(configMode: effectiveConfig.mode, passiveMachine: passiveMachine)
        if passiveMachine || calibrating {
            if passiveMachine, effectiveConfig.mode != .auto {
                effectiveConfig.mode = .auto
                if !passiveModeLogged {
                    hooks.log("此机型无风扇（passive cooling），控制模式语义化为系统自动")
                    passiveModeLogged = true
                }
            }
            if calibrating {
                effectiveConfig.mode = .auto
            }
        }

        // 2. 采集相位（R97 抽取）：读数/平滑/电源/环境/夜间 + 卡死门/偏低门。
        // 三条降级早退是"降级编排"而非采集（R96 风险点 2 修正：实为三条，含 smooth
        // 坏读 hold）——lastStatus 读写与 scheduleNext 留在本层；故障的即时安全反应
        //（交还系统/清写入账）随判定收在 acquireSample 内，执行顺序与抽取前逐比特一致。
        let sample: Sample
        switch acquireSample(kind: kind, actualInterval: actualInterval) {
        case .ok(let s):
            sample = s
        case .tempFail:
            if var status = lastStatus {
                status.timestamp = hooks.now()
                status.controlFault = true
                status.faultReason = .sensorUnavailable
                // 故障期决策主因不可信：沿用上一拍 reason 会显示"appliedPercent=0 却按曲线调速"
                status.reason = nil
                status.aiIntent = nil
                status.appliedPercent = forcedModeActive ? status.appliedPercent : 0
                status.appliedPercents = forcedModeActive ? status.appliedPercents : nil
                ConfigStore.saveStatus(status)
                lastStatus = status
            } else {
                // 启动即温度故障（无上一拍状态）：构造最小状态写出，
                // 否则 App 只能看到旧/缺失 status，无法感知传感器故障
                let s = DaemonStatus(sensors: SensorReadings(cpuDie: 0, gpuDie: 0),
                                     mode: config.mode, appliedPercent: 0, fans: [],
                                     timestamp: hooks.now(),
                                     controlFault: true, faultReason: .sensorUnavailable,
                                     daemonVersion: hooks.daemonVersion)
                ConfigStore.saveStatus(s)
                lastStatus = s
            }
            scheduleNext(interval: LOOP_INTERVAL_DEFAULT)
            return
        case .badReadHold:
            // v2.6.2：坏读 hold 拍（最多 3 拍，间隔最长 20s → 60s 无 status 更新）也写一次
            // 最小 status（旧值 + 新时间戳），否则 App 的 30s 存活阈值会误判 daemon 下线
            if var status = lastStatus {
                status.timestamp = hooks.now()
                ConfigStore.saveStatus(status)
                lastStatus = status
            }
            scheduleNext(interval: currentLoopInterval)
            return
        case .sensorFault(let sensorFaultReason):
            if var status = lastStatus {
                status.timestamp = hooks.now()
                status.controlFault = true
                status.faultReason = sensorFaultReason
                status.reason = nil
                status.aiIntent = nil
                status.appliedPercent = forcedModeActive ? status.appliedPercent : 0
                status.appliedPercents = forcedModeActive ? status.appliedPercents : nil
                ConfigStore.saveStatus(status)
                lastStatus = status
            } else {
                let s = DaemonStatus(sensors: SensorReadings(cpuDie: 0, gpuDie: 0),
                                     mode: config.mode, appliedPercent: 0, fans: [],
                                     timestamp: hooks.now(),
                                     controlFault: true, faultReason: sensorFaultReason,
                                     daemonVersion: hooks.daemonVersion)
                ConfigStore.saveStatus(s)
                lastStatus = s
            }
            scheduleNext(interval: LOOP_INTERVAL_DEFAULT)
            return
        }
        // 3. 计算并应用目标（采集快照展开为本相位沿用局部量，下游零改动）
        let sensorReadings = sample.readings
        let rawTemp = sample.rawTemp
        let temp = sample.temp
        let onBattery = sample.onBattery
        let powerWatts = sample.powerWatts
        let valleyEnv = sample.valleyEnv
        let envTemp = sample.envTemp
        let nightActive = sample.nightActive

        // 决策相位（R97 第 2 轮抽取）：静音 horizon 消毒留在本层——effectiveConfig 是
        // 编排层局部量，且 decide() 内部有独立的 quiet 判定：必须先消毒再传入，
        // 否则引擎判无效而管线仍按原值封顶（两条判定路径必须同源）。
        // v3.6.2（F5）：异常久远的 quietUntil 视为未设置
        let saneQuietUntil = saneHorizon(config.quietUntil, label: "静音承诺")
        effectiveConfig.quietUntil = saneQuietUntil
        let dec = computeDecision(kind: kind, sample: sample, actualInterval: actualInterval,
                                  effectiveConfig: effectiveConfig)
        // 决策快照展开为本拍沿用局部量（下游执行/学习/落盘相位零改动）
        let decision = dec.decision
        let reason = dec.reason
        let aiPercent = dec.aiPercent
        let aiIntent = dec.aiIntent
        let curveTargetPercent = dec.curveTargetPercent  // 当前温度下用户曲线的期望值（AI 模式展示"曲线基准"）
        let learnedNow = dec.learnedNow                  // v3.7 透镜：当前温度学习查表值
        let shadowModelNow = dec.shadowModelNow
        let shadowTableNow = dec.shadowTableNow
        let shadowModelTarget = dec.shadowModelTarget
        let shadowTableTarget = dec.shadowTableTarget
        let palmComp = dec.palmComp
        let aiTargetEff = dec.aiTargetEff
        let quietActive = dec.quietActive
        let guardArmedThisBeat = dec.guardArmedThisBeat  // v3.1 启停抑制本拍武装（战报计数用）
        var hysteresisHold = false             // v3.7 决策透镜：本拍写入被迟滞带保持（执行相位赋值）
        var overshootNow: Double? = nil        // v3.2 本拍温度超出 AI 有效目标的量（战报过冲峰值用，学习相位赋值）
        let targetPercent = decision.targetPercent

        // 一次性读取所有风扇状态
        let fanStates = fans.allStates()
        // R43（多风扇部分读失败的钉住面）：allStates 会跳过读失败的风扇（Ac/Tg 非有限或
        // Mn/Mx 键抛错），而下方写循环只遍历 fanStates——被跳过的那把就此停在最后一次强制
        // 目标上（F{n}Md=1 + 过期 Tg），系统调度对它失效，且没有任何机制把它要回来：
        // writeHealth 只看写出去的那几把（全成功）、feedbackHealth 只看可读名单（它不在里面）、
        // status.fans 只列可读风扇 → 双风扇机器在 UI/诊断包里长得跟单风扇机器一样。
        // 处置：失联持续满 FANLOSS_HANDBACK_SECONDS 才按边沿交还（每轮失联一次 Md=0 + 一条日志）；
        // 恢复可见即作废计时与边沿记忆 → 当拍重新接管，再失联再交还。
        // 为何去抖：间歇 NaN 的键不需要处置——它在可见拍上照常受控；单拍即交还会让 Md 逐拍
        // 1↔0 翻转（正是下方 :1013 注释里 v2.6.2 修过的"交还↔夺回"振荡）并每轮刷日志。
        // 判据取墙钟连续时长，故 fastConfigApply 拍无需排除：30ms 连发拍伪造不出 6s。
        // 热安全向：交还=交给 EC 调度，与 92°C 兜底的最终形态（restoreAutoAll）同向；
        // 多等 6s + 一拍远小于热时间常数 25–70s，期间 CPU 侧兜底照常在场。
        let presentFanIDs = Set(fanStates.map { $0.id })
        reapMissingFans(presentFanIDs: presentFanIDs, now: hooks.now())
        // 验证期（probeVerifyLoops > 0）用严格检查（无升速宽限），探测真实故障。
        // fastConfigApply 拍只更新命令基线不计数：快速下拖时限速行程在数百 ms 内走完
        // 而 RPM 物理回落需 1-3s，逐拍计 mismatch 会稳定误判闭环失效（v2.8 审查 P1）
        // R27（L3-F4）：本拍即将发起故障试探时，空命令拍不计自解进度（countsRecover=false），
        // 避免 record（拍首）在 probe 写入前消耗 recover 配额、削弱 3 拍验证窗。
        let controlBlockedNow = writeHealth.faulted || feedbackHealth.faulted
        let probeDueNow = controlBlockedNow
            && hooks.now().timeIntervalSince(lastProbeTime) >= 30
            && probeVerifyLoops <= 0
        if fastConfigApply {
            feedbackHealth.recordCommandOnly(states: fanStates, commandedRPM: lastWrittenRPM)
        } else {
            feedbackHealth.record(states: fanStates, commandedRPM: lastWrittenRPM,
                                  risingGrace: probeVerifyLoops <= 0,
                                  countsRecover: !probeDueNow)
        }
        var writtenRPM: [Int: Double] = [:]
        var appliedPercents: [Double] = []
        var appliedPercent = 0.0

        // 4.0 B2 校准观察期采样（与 targetPercent 分支同级：auto 模式下它是 nil，
        // 整个分支被跳过、prevSmoothedTemp 在 auto 期无人推进——本块自带推进；
        // 控制恢复后 prev 由原分支推进，两路径互斥不双推）：
        // 把系统自控的实际平衡写进学习表——"这台机器稳住 T 需要多少风量"的实测答案。
        // percent 从 fan0 actualRPM 对 (Mn, Mx) 线性反解（系统在管风扇，Tg 不可信）。
        // 采样门与正常学习路径的有意差异（审查修复轮如实记账，勿再复用"照旧"口径）：
        //   - 温度稳定性条件同源同阈值（LearningGate tempRatePerSec）；
        //   - 风量稳定性条件（targetRatePerSec/shapedGap）不可得——calibPct 传自身，
        //     恒通过。语义依据：系统自控的输出变化我们无需预判，温度稳定即平衡；
        //   - baseTarget>5% 低饱和门有意省略：此处 0% 是系统自控的真实物理
        //     （风扇真停转 = 该温度真实无需风量），与"交还默认值 0%"伪影性质不同。
        //   - 安全覆盖排除（night/ssd/battery/failsafe/写健康/反馈健康）照常生效。
        // 超时检查独立于 fan0 有效性（原实现嵌在守卫内，观察期风扇读取全失败时
        // 超时永不可达，calibrating 无限期挂起）。
        if calibrating, !fastConfigApply {
            if let fan0 = fanStates.first, fan0.maxRPM > fan0.minRPM {
                let calibPct = min(100, max(0,
                    (fan0.actualRPM - fan0.minRPM) / (fan0.maxRPM - fan0.minRPM) * 100))
                if let prevCalibT = prevSmoothedTemp,
                   LearningGate.isSteady(temp: temp, prevTemp: prevCalibT,
                                         baseTarget: calibPct, prevBase: calibPct,
                                         shapedBase: calibPct, dt: actualInterval),
                   !decision.nightOverride, !decision.ssdGuard, !decision.batteryGuard,
                   !decision.failsafeActive, !writeHealth.faulted, !feedbackHealth.faulted {
                    thermalLearn.record(temp: temp, percent: calibPct, onBattery: onBattery,
                                        powerWatts: powerWatts, now: hooks.now())
                    calibrationSamples += 1
                    lastLearnAt = hooks.now()
                    learnDirty = true
                    let mature = thermalLearn.learnedBucketCount >= CALIBRATION_MATURE_BUCKETS
                        || calibrationSamples >= CALIBRATION_MIN_SAMPLES
                    if mature {
                        hooks.log("AI 校准完成（\(calibrationSamples) 个稳态样本），下一拍接管")
                    }
                }
                // auto 期独立推进温度稳定性基准（校准期 effectiveConfig 恒为 auto，
                // 控制分支不会同时推进 prevSmoothedTemp，两路径不双推）
                prevSmoothedTemp = temp
            }
            // 超时兜底：45 分钟仍不成熟（温度剧烈波动采不到稳态）也要接管，种下已有的。
            // latch 保证这是真退出：接管后同条件下门控不再拉回观察期（窗口不重置），
            // 下一拍 AI 直接起步；学习表被后续 AI 控制期持续补齐。
            if let started = calibratingStartedAt,
               hooks.now().timeIntervalSince(started) >= CALIBRATION_MAX_SECONDS {
                calibrating = false
                calibratingStartedAt = nil
                calibrationTimedOut = true
                // R23（P2）：超时接管同样绕过上方边沿（latch 使下一拍 calibrationDue
                // 恒 false，无翻转）→ 在此独立收口 D 基线重置（理由见边沿注释）
                aiController.reset()
                lastAIOutput = nil
                lastAIIntent = nil
                aiIdleActive = false
                hooks.log("AI 校准超时（45 分钟）：以当前学习数据接管（稳态样本 \(calibrationSamples) 个）"
                    + "；切换模式再切回可重新校准")
            }
        }

        if let baseTarget = targetPercent {
            // 升降速限速作用于最终 applied 输出（shapedBase）：
            //   - 曲线模式：shape() = 升降速限速 + 死区，平滑曲线查表的阶跃。
            //   - AI 模式：slew() = 纯升降速限速（无死区）。AI 控制器本身是平滑积分 PD，
            //     不能再叠加死区（死区会吞噬其 1-4% 微调、与 PD 叠加会因相位 lag 振荡），
            //     但同样要遵守"缓慢升降"规律，故用 slew() 与曲线共用同一套 maxStepUp/maxStepDown。
            let shapedBase: Double
            if effectiveConfig.mode == .ai {
                // AI 模式同样遵守"缓慢升降"规律：经 slew() 加升降速限速（无死区，避免吞噬 PD 微调）。
                // shape() 的死区在 AI 下禁用（会与 PD 叠加振荡），故用纯限速的 slew()，与曲线共用同一套 maxStepUp/maxStepDown。
                // 安全事件（SSD/电池/兜底）force 跳过限速；AI 空闲夺回时 last 已清、直接到位，负载突增响应不滞后。
                shapedBase = controller.slew(target: baseTarget,
                                             force: decision.ssdGuard || decision.batteryGuard || decision.failsafeActive,
                                             hysteresis: effectiveConfig.mode == .ai ? 4 : 0)
                hysteresisHold = controller.lastWriteHeld
            } else {
                shapedBase = controller.shape(target: baseTarget,
                                              force: decision.ssdGuard || decision.batteryGuard || decision.failsafeActive)
            }

            // 计算每个风扇的独立百分比（基础值 + 独立偏移）
            // 双风扇共享散热片（气流串联），降低任一风扇都减少总散热能力。
            // 实测 Apple Silicon 上 CPU/GPU 同 die 温差 <5°C，自动协同无意义；
            // Intel MBP 上 fan 0/1 物理映射未经 Apple 确认，错降热侧风扇风险 > 噪音收益。
            // 用户如有特殊需求可用 fanOffsets 手动调整（钳位 ±20%）。
            // 偏移量用 st.id（SMC 风扇 ID）索引：fanOffsets[0] 对应风扇 0，fanOffsets[1] 对应风扇 1。
            // 若用 enumerated index i，当某个风扇状态读取失败被 compactMap 跳过时，
            // fanStates[0].id 可能是 1（风扇 0 失败），偏移会用错风扇——
            // 风扇 1 拿了风扇 0 的偏移，违反用户配置意图。
            // percents 仍按 fanStates 顺序构建（与 appliedPercents 语义一致：appliedPercents[i] 对应 fans[i]）。
            // 安全事件（SSD 托底/电池托底/高温兜底）时偏移不叠加：100% 兜底是硬件安全红线，
            // 偏移 -20 会把 100% 削成 80%，静默削弱散热保护。force 已跳过限速，
            // 偏移也必须一并旁路，才能保证"瞬时写满目标"的语义完整。
            let safetyActive = decision.ssdGuard || decision.batteryGuard || decision.failsafeActive
            var percents: [Double] = []
            for st in fanStates {
                if safetyActive {
                    percents.append(shapedBase)
                } else {
                    let offset = config.offsetForFan(index: st.id)
                    let fanPct = max(0, min(100, shapedBase + offset))
                    percents.append(fanPct)
                }
            }
            appliedPercents = percents

            // fanStates 为空时说明 SMC 读取全部失败但风扇存在，不能设置 appliedPercent
            // （否则 status.json 会显示一个未实际施加的虚假值，与 controlFault=true 矛盾）。
            // 保持 appliedPercent=0（初始值），让 App 通过 controlFault 判断调速失效。
            if !fanStates.isEmpty {
                appliedPercent = shapedBase
            }

            // 影子采样的稳态门要用"上一拍"基准，而下方学习块会把 prev* 推进到本拍——
            // 先冻结一份，否则影子门等于拿本拍和本拍比（恒稳态，假绿）
            let shadowPrevTemp = prevSmoothedTemp
            let shadowPrevBase = prevBaseTarget

            // 热经验学习（仅正常拍、基础模式决策时）
            // 排除 .manual：手动模式的输出是用户意图，不反映"该温度需要多少风量"的热物理，
            // 记入会污染学习数据（如散热测试 100% 会让 AI 切回后每次升温前馈都拉回 100%）
            // 记录 baseTarget（决策原始输出）而非 shapedBase（限速后）：
            //   shapedBase 受 controller.shape 降速限速影响（每拍最多降 6%），
            //   从 manual=100% 切到 AI 时 shapedBase 会长时间卡在高位，
            //   若记录 shapedBase 会把"限速过渡态"误学为"该温度的稳态需求"，
            //   形成 AI 夺回→learned=高位→output=高位→shape 死区不变→继续记录高位的正反馈锁死。
            //   baseTarget 才是"该温度真正需要多少风量"的判断（曲线插值/AI 控制律输出）。
            // 稳态判定（6 个条件，阈值按秒标定见 LearningGate）：
            //   1. 温度稳定（<0.12°C/s）
            //   2. 风量稳定（baseTarget 变化 <1%/s）：确保 PID 已收敛
            //   3. baseTarget ≈ shapedBase（差值 <3%）：slew()/shape() 没在限速，说明系统真正达到了平衡
            //      AI 模式经 slew() 限速，斜坡期两者不恒等、学习被抑制（正是期望：只记稳态）；
            //      曲线模式 shape() 可能限速，同样不记录（因为热平衡是 shapedBase 达成的，不是 baseTarget）
            //   4. 温度在目标附近（AI 模式）：|temp - target| ≤ 4°C
            //      只在 AI 成功控制温度时才学习，过冲/过冷时 output 不反映"稳态需求"。
            //      curve/battery 模式无目标概念，不检查此条件。
            //   5. baseTarget 不在极低（>5%）：0% 是交还后的默认值，不反映真实需求
            //   6. R100：本拍输出未被前馈（升温地板/功耗前馈）抬高——被前馈钉住的输出
            //      是"控制器预防性给的风量"，不是"该温度的稳态需求"。记进去会形成
            //      高输出→低温稳态→记为需求→前馈再钉高的自反馈闭环（真机 ac-heavy
            //      67°C 桶被记成 93%，而 ac-medium 同温仅 24%）。
            // v3.4.5（3A）：高温饱和门——AI 模式、温度高于目标、输出饱和（≥90%）时
            // 也记录："压不住时的真实需求上限"恰是过冲区间（目标+4°以上）最值钱的先验，
            // 旧门（|temp−target|≤4 且 baseTarget<95）让该区域永远学不到（82°+ 桶空）。
            // 低温饱和（<5%）仍排除：0% 是交还默认值；温度上界（目标+15°）防御
            // 兜底边缘的极端瞬态；稳态门（LearningGate）继续生效排除瞬态采样。
            let overTargetSaturated = effectiveConfig.mode == .ai
                && temp > aiTargetEff
                && temp <= aiTargetEff + 15
                && baseTarget >= 90
            let tempNearTarget = effectiveConfig.mode != .ai
                || abs(temp - aiTargetEff) <= 4.0
                || overTargetSaturated
            let baseTargetNotSaturated = baseTarget > 5 && (baseTarget < 95 || overTargetSaturated)
            // v2.7: 稳态判定阈值改按秒标定（LearningGate）——每拍语义在自适应间隔下严格度漂移
            if !fastConfigApply, let prevT = prevSmoothedTemp,
               let prevBase = prevBaseTarget,
               LearningGate.isSteady(temp: temp, prevTemp: prevT,
                                     baseTarget: baseTarget, prevBase: prevBase,
                                     shapedBase: shapedBase, dt: actualInterval),
               tempNearTarget, baseTargetNotSaturated,
               // R100：仅 AI 模式读该旗（curve/battery 模式 AI 控制器不步进，旗是上一段
               // AI 会话的残留值，误读会静默拒掉全部曲线样本）
               (effectiveConfig.mode != .ai || !aiController.lastBeatFeedforwardApplied),
               (reason == .curve || reason == .ai || reason == .battery),
               !decision.nightOverride,   // 夜间目标/曲线不同，样本语义与白天不一致，跳过
               !decision.ssdGuard, !decision.batteryGuard, !decision.failsafeActive,
               !writeHealth.faulted, !feedbackHealth.faulted, !fanStates.isEmpty {
                thermalLearn.record(temp: temp, percent: baseTarget, onBattery: onBattery,
                                    powerWatts: powerWatts, now: hooks.now())
                // v8 散热参数辨识：同一稳态样本喂线性模型（环境 + a·功耗 − b·风量 ≈ 温度）。
                // 环境代理不可用时模型无法学习（跳过，不影响查表学习）
                if let env = envTemp, let pw = powerWatts {
                    // R89 L4 硬件突变证伪：连击到限 → 模型自报告重置，这里负责留证
                    if thermalModel.update(env: env, power: pw, percent: baseTarget, temp: temp) {
                        hooks.log("热模型: 持续 \(ThermalModel.falsifyStreakLimit) 个稳态样本预测偏差超限，"
                            + "判定散热环境已变（重涂硅脂/清灰/换机位？），已重置辨识重新学习"
                            + "（历史累计第 \(thermalModel.falsifiedCount) 次）")
                    }
                    modelDirty = true
                }
                lastLearnAt = hooks.now()
                learnDirty = true
            }
            // 仅正常拍推进 prevSmoothedTemp/prevBaseTarget，避免 fastConfigApply 污染稳态判定基准
            if !fastConfigApply {
                prevSmoothedTemp = temp
                prevBaseTarget = baseTarget
            }

            // AI 目标温度"压不住"检测：
            // 风扇持续满速(≥98%) 且温度高于目标+4°C（离开学习窗口）时，热经验学习必然停滞
            // （饱和输出 baseTarget≥95 被过滤 + 温度高于 target+4 也不满足学习窗口）。
            // 这是用户目标设得过激进（如性能72°C 在当前负载下硬件压不到）的典型特征，
            // 持续 60s 判定、状态切换时各打一次日志，避免刷屏。
            if effectiveConfig.mode == .ai, !fastConfigApply {
                let target = aiTargetEff
                let saturated = shapedBase >= 98
                let aboveWindow = temp > target + 4
                // R77：全力散热判定与上面同拍同源，只是门槛更松、窗口更短——
                // 它注定先于 targetUnreachable 成立（99≥98、+2<+4、20s<60s），
                // 命中的时候上面那条还不会命中，故 UI 的"黄提示 → 黄提示+感叹号"次序不变。
                // 清空条件与上面一致（saturated && aboveWindow 的补集），确保两者同时复位。
                let highEffort = shapedBase >= 99 && temp > target + 2
                if highEffort {
                    if aiHighEffortSince == nil { aiHighEffortSince = hooks.now() }
                    if hooks.now().timeIntervalSince(aiHighEffortSince!) >= 20 { aiHighEffortState = true }
                } else {
                    aiHighEffortSince = nil
                    aiHighEffortState = false
                }
                if saturated && aboveWindow {
                    if targetUnreachableSince == nil { targetUnreachableSince = hooks.now() }
                    if hooks.now().timeIntervalSince(targetUnreachableSince!) >= 60, !targetUnreachableLogged {
                        targetUnreachable = true
                        targetUnreachableLogged = true
                        hooks.log("AI 目标 \(Int(target))°C 压不住：当前 \(String(format: "%.1f", temp))°C 仍高于目标+4°，风扇已满速。")
                        hooks.log("  学习已停滞（饱和输出+温度离开学习窗口）。建议提高目标温度（均衡76°或静音80°）再观察。")
                    }
                } else {
                    targetUnreachableSince = nil
                    if targetUnreachableLogged {
                        targetUnreachable = false
                        targetUnreachableLogged = false
                        hooks.log("AI 目标温度可达成，恢复正常学习")
                    }
                }
            } else {
                // 非 AI 模式/配置快拍：两个状态都必须落地为"不成立"，否则退出 AI 后
                // 黄提示会一直挂在面板上（fastConfigApply 不推进时间基准，不能用来计时）
                aiHighEffortSince = nil
                aiHighEffortState = false
            }

            // 执行相位·写核心（R99 第 3a 轮抽出）：闭环故障试探协议 + 正常写循环。
            // 交还子分支会把 appliedPercent(s) 清零，故出入都过 FanWriteResult。
            let w = applyWrites(fanStates: fanStates, percents: percents, shapedBase: shapedBase,
                                appliedPercent: appliedPercent, appliedPercents: appliedPercents)
            writtenRPM = w.writtenRPM
            appliedPercent = w.appliedPercent
            appliedPercents = w.appliedPercents
            let appliedWriteSucceeded = w.appliedWriteSucceeded

            // 第一性原理 Phase 1：影子前馈采样。只读——不参与决策、不写硬件。
            // 放在写扇之后：只有"真写下去了"的拍才算实际输出（全风扇读失败/写失败/
            // 故障试探排除）。actual 取 appliedPercent 而非 AIController.output：
            //   ① 积分可能被 slew/迟滞带挡在带内、并未施加（0-4% 差属执行器策略）；
            //   ② appliedPercent 是偏移前的基础施加值，与学习/模型同一百分比域。
            // 不再按"目标 ±2°"筛样本：现行 AI 常在目标下方 5-10° 稳定，那个窗恰好
            // 排除最有信息量的稳态点。主判据用"模型@当前温度"（与实际输出同一工作点），
            // 目标偏差记进账本由报告明示。候选已在 AI 分支、学习块之前冻结。
            if effectiveConfig.mode == .ai, !fastConfigApply, aiPercent != nil,
               !quietActive, !decision.ssdGuard, !decision.batteryGuard, !decision.failsafeActive,
               !writeHealth.faulted, !feedbackHealth.faulted, appliedWriteSucceeded {
                let steady: Bool
                if let prevT = shadowPrevTemp, let prevBase = shadowPrevBase {
                    steady = LearningGate.isSteady(
                        temp: temp, prevTemp: prevT,
                        baseTarget: baseTarget, prevBase: prevBase,
                        shapedBase: shapedBase, dt: actualInterval)
                } else {
                    steady = false   // 首拍无历史：计入 considered/notSteady，不静默消失
                }
                shadowFF.consider(
                    temp: temp, target: aiTargetEff,
                    env: envTemp, power: powerWatts,
                    actual: appliedPercent,
                    modelNow: shadowModelNow, tableNow: shadowTableNow,
                    modelTarget: shadowModelTarget, tableTarget: shadowTableTarget,
                    steady: steady, now: hooks.now())
                shadowFFDirty = true
            }

            // AI 评测只记录真实接管、无安全覆盖、无静音封顶、反馈健康的样本。
            // v2.9：排除静音封顶期——会议中 temp 高而输出被 cap 30% 的样本会让
            // "均温/超温/平均输出"系统性变差，用户会误判 AI 退化；
            // 过冲/超温基准改用有效目标（环境/夜间/电池叠加后），否则夏天凭空多算超温
            if effectiveConfig.mode == .ai, !fastConfigApply, !quietActive, !decision.ssdGuard,
               !decision.batteryGuard, !decision.failsafeActive,
               !writeHealth.faulted, !feedbackHealth.faulted, !fanStates.isEmpty,
               let output = decision.targetPercent {
                let userTarget = config.aiTargetTemp ?? 76
                if aiMetricsUserTarget != userTarget {
                    aiMetrics = AIControlMetrics(targetTemp: aiTargetEff, userTargetTemp: userTarget)
                    aiMetricsUserTarget = userTarget
                }
                aiMetrics.targetTemp = aiTargetEff   // 过冲/超温基准用有效目标（环境/夜间/电池叠加后）
                aiMetrics.userTargetTemp = userTarget
                // v3.8 D 项 dt 账本：step 与 record 同拍对齐（targetPercent 非 nil 时本拍
                // 必然走过 PD 路径），把实际生效增量交给账本分桶（EVOLUTION R8 预注册裁决）
                let appliedDeltas = aiController.lastAppliedDeltas
                aiMetrics.record(temp: temp, output: output, seconds: actualInterval,
                                 dDelta: appliedDeltas?.d, pDelta: appliedDeltas?.p)
                // 4.0.1（4.1-A1）：账本与评测指标同拍同源入账，但生命周期解耦
                // （独立 dt-ledger.json，档位切换/评测重置不再清零）。slopeRate 只认
                // PD 拍（非 PD 拍增量本为 0，斜率上下文不混入）——4.1-A3 斜率权重。
                dtLedger.record(temp: temp, output: output, seconds: actualInterval,
                                dDelta: appliedDeltas?.d, pDelta: appliedDeltas?.p,
                                slopeRate: appliedDeltas?.slopeRate, now: hooks.now())
                dtLedgerDirty = true
            }
            // v3.2 过冲观察：与 aiMetrics 同一排除集（静音封顶是用户意图而非控制失效，
            // 安全覆盖/闭环故障期的温度不反映 AI 控制质量——混入会让 τ 自适应的
            // 数据门槛被会议日/故障日误触发）；空闲交还拍 max(0, …) = 0 自然无贡献。
            // v3.6.1 修复：补齐 mode==.ai 与 ssd/battery/failsafe 排除——原实现缺这三项，
            // curve 模式下 80-85° 负载被记成"AI 过冲 +N°"，failsafe 期更记入 +16°，
            // 过冲账目被非 AI 控制的温度污染，τ 自适应数据门槛失真
            if effectiveConfig.mode == .ai, !quietActive, !decision.ssdGuard,
               !decision.batteryGuard, !decision.failsafeActive,
               !writeHealth.faulted, !feedbackHealth.faulted, !fanStates.isEmpty {
                overshootNow = max(0, temp - aiTargetEff)
            }
        } else {
            // auto / AI 空闲交还（R99 第 3a 轮抽出）：恢复系统调度 + 清压不住/全力散热残留
            handbackToSystem(reason: reason)
        }

        // 4. 每日统计累计（用实际循环间隔，自适应后不再固定 3s）
        let fanEntries = fanStates.map { st -> FanStatusEntry in
            FanStatusEntry(id: st.id, actualRPM: st.actualRPM,
                           targetRPM: writtenRPM[st.id] ?? st.targetRPM,
                           minRPM: st.minRPM, maxRPM: st.maxRPM)
        }
        // v2.8 调速次数：|输出Δ|≥3% 记一次（风扇寿命代理指标，战报展示）
        let speedChanged = prevStatsAppliedPercent.map { abs(appliedPercent - $0) >= 3 } ?? false
        if !fastConfigApply {
            statsAccumSeconds += actualInterval
            if let archived = statsKeeper.record(temp: rawTemp,
                                                 totalRPM: fanStates.reduce(0) { $0 + $1.actualRPM },
                                                 seconds: actualInterval, now: hooks.now(),
                                                 powerWatts: powerWatts,
                                                 reason: reason,
                                                 speedChange: speedChanged,
                                                 cyclingGuard: guardArmedThisBeat,
                                                 overshoot: overshootNow,
                                                 envTemp: valleyEnv ?? lastPlausibleEnvTemp) {
                ConfigStore.archiveDay(archived)
            }
            prevStatsAppliedPercent = appliedPercent
            // 约每 60 秒落盘一次（自适应间隔下用累计秒数判断，不依赖 loopCount）
            if statsAccumSeconds >= 60 {
                statsAccumSeconds = 0
                // R35：写失败保留脏旗，下个节流周期重试——此前无条件清旗，
                // 一次磁盘/权限抖动即静默丢掉该窗口的学习、模型与账本增量
                var failed: [String] = []
                if !ConfigStore.saveStats(statsKeeper.stats) { failed.append("stats") }
                if learnDirty {
                    if ConfigStore.saveLearn(thermalLearn) { learnDirty = false } else { failed.append("learn") }
                }
                if modelDirty {
                    if ConfigStore.saveModel(thermalModel) { modelDirty = false } else { failed.append("model") }
                }
                if !ConfigStore.saveAIMetrics(aiMetrics) { failed.append("ai-metrics") }
                if dtLedgerDirty {
                    if ConfigStore.saveDTLedger(dtLedger) { dtLedgerDirty = false } else { failed.append("dt-ledger") }
                }
                if shadowFFDirty {
                    if ConfigStore.saveShadowFF(shadowFF) { shadowFFDirty = false } else { failed.append("shadow-ff") }
                }
                if failed.isEmpty {
                    persistenceFailedLogged = false
                } else if !persistenceFailedLogged {
                    persistenceFailedLogged = true
                    hooks.log("落盘失败(\(failed.joined(separator: ", ")))：数据保留待重试")
                }
            }
        }
        // v3.6.1 修复：prevRawTemp 的赋值已移至步骤 6 computeNextInterval 之后。
        // 原实现先覆盖后使用（beat 内 :932 先赋值、:1029 才读），tempChange 恒为 0，
        // "温度快速变化 → 1s 轮询"分支自 v2.6 起即为死代码。

        // 5. 写完整状态（含所有传感器数据，App 无需直读 SMC）
        //    变化感知：稳态时温度/RPM 可能仅微小波动，无实质变化时跳过磁盘写入，
        //    避免每 3–5s 唤醒 App 解析 JSON。最多 10s 心跳保证 App 不超过 10s 无更新。
        let loopIntervalToReport = currentLoopInterval
        // v3.7（P3 学习地图节流）：仅 AI 模式且采信样本总数变化时重算快照。
        // 样本总数是学习发生的充分信号（record 必然 +1）；学习门限频（稳态才记），
        // 所以重算频率 = 学习频率，不会打穿 status 写盘节流
        var learnMapSnapshot: [ThermalLearn.LearnedPoint]? = nil
        if effectiveConfig.mode == .ai {
            let total = thermalLearn.sampleTotal
            if total != lastLearnMapSamples {
                lastLearnMapSamples = total
                lastLearnMap = thermalLearn.learnedPoints()
            }
            learnMapSnapshot = lastLearnMap
        }
        // v2.6.2：故障期 reason 置 nil——appliedPercent=0 却显示"按曲线调速"是自相矛盾
        let faultActive = writeHealth.faulted || feedbackHealth.faulted || stuckDetector.faulted
        let status = DaemonStatus(
            sensors: sensorReadings,
            mode: effectiveConfig.mode,
            appliedPercent: appliedPercent,
            appliedPercents: appliedPercents.isEmpty ? nil : appliedPercents,
            fans: fanEntries,
            // v3.6.3（模糊测试抓到的 F8）：timestamp 必须走注入时钟——默认参数
            // Date() 是真实时钟，违反 hooks.now 单一来源（P7）；生产中 App 的
            // 存活判定以 timestamp 对墙钟，拍内偏差无害，但仿真/测试时间轴全失真
            timestamp: hooks.now(),
            onBattery: onBattery,
            batteryOverride: decision.batteryOverride,
            reason: faultActive ? nil : reason,
            aiIntent: (effectiveConfig.mode == .ai && reason != .aiIdle && !faultActive) ? aiIntent : nil,
            loopInterval: loopIntervalToReport,
            controlFault: faultActive ? true : nil,
            faultReason: stuckDetector.faulted ? .sensorImplausible
                : (feedbackHealth.faulted ? .fanFeedbackMismatch
                   : (writeHealth.faulted ? .smcWriteFailed : nil)),
            baseTargetPercent: decision.baseTargetPercent,
            safetyFloorPercent: decision.safetyFloorPercent,
            curveTargetPercent: curveTargetPercent,
            learningRecently: lastLearnAt.map { hooks.now().timeIntervalSince($0) < 120 } ?? false,
            learnedPoints: thermalLearn.learnedBucketCount,
            learnedSamples: thermalLearn.sampleTotal,
            targetUnreachable: (effectiveConfig.mode == .ai && targetUnreachable) ? true : nil,
            // R77：仅 AI 模式表态（false=AI 在正常工作，App 不显示黄提示）；非 AI 模式 nil，
            // 与 targetUnreachable 同形。"全力散热"须使用 daemon 的有效目标（环境/夜间/电池
            // 叠加后）判定——这正是此前 App 侧重算时最容易做错的地方。
            aiHighEffort: effectiveConfig.mode == .ai ? aiHighEffortState : nil,
            powerWatts: powerWatts,
            // v2.6.2：直接用 decision.nightOverride(此前用 reason == .night,静音封顶在场时
            // reason 变 .quiet 但夜间仍生效,标记会丢失);AI 模式夜间(+4°)同样标记,
            // 高优先级覆盖(SSD/电池/兜底)时清除
            nightOverride: (nightActive && config.quietHours
                            && (decision.nightOverride || effectiveConfig.mode == .ai)
                            && !decision.ssdGuard && !decision.batteryGuard
                            && !decision.failsafeActive) ? true : nil,
            envTemp: envTemp,
            aiTargetEffective: effectiveConfig.mode == .ai ? aiTargetEff : nil,
            palmComp: palmComp > 0.5 ? palmComp : nil,
            // v3.6（方向二·数据裁判）：高温段包络健康度——AI 模式在当前温度下报告
            // （88° 等过冲区旧数据被新样本洗净后 →0；观察协议见 EVOLUTION.md）
            learnEnvelopeGap: (effectiveConfig.mode == .ai) ? thermalLearn.envelopeGap() : nil,
            // v3.7（P3 学习地图）：仅 AI 模式；样本数变化时重算快照，否则复用
            learnMap: learnMapSnapshot,
            // v3.7（P2 决策透镜）：AI 模式可解释快照，全部为引擎已有状态的转述
            decisionTrace: (effectiveConfig.mode == .ai) ? DecisionTrace(
                target: aiTargetEff,
                temp: temp,
                error: temp - aiTargetEff,
                learned: learnedNow,
                idle: aiIdleActive,
                hysteresisHold: hysteresisHold,
                guardSeconds: aiController.cyclingGuardRemainingSeconds > 0
                    ? aiController.cyclingGuardRemainingSeconds : nil) : nil,
            // v3.8 硬件画像：启动时采集一次，恒定下发
            hardwareProfile: hardwareProfile,
            // 4.0 B2 冷启动校准：观察期标记（App 显示"校准中"而非误导性的自动调速）
            calibrating: calibrating ? true : nil,
            thermalModelUsable: thermalModel.isMature,
            thermalModelB: thermalModel.b,
            thermalModelSamples: thermalModel.sampleCount,
            // R89 L4/L5 可见性：信任门当前态仅 AI 模式表态（其他模式模型不参与，
            // 表态 false 会误导）；证伪次数从未发生过就写 nil（与旧 daemon 缺席可区分）
            thermalFeedTrusted: effectiveConfig.mode == .ai ? thermalModel.feedforwardTrusted : nil,
            thermalModelFalsified: thermalModel.falsifiedCount > 0 ? thermalModel.falsifiedCount : nil,
            // R38：版本随每拍落盘（升级/重启后第一拍即改变摘要 → 立刻刷新）
            daemonVersion: hooks.daemonVersion
        )

        let summary = statusChangeSummary(status)
        let now = hooks.now()
        let heartbeatDue = now.timeIntervalSince(lastStatusWrite) >= 10
        // #8: 每 3 正常拍即使 summary 未变也强制写一次，保证 App deglitch 能检测到 daemon 存活
        if !fastConfigApply { forceWriteCounter += 1 }
        let forceWrite = !fastConfigApply && forceWriteCounter >= 3
        // v3.4.5（2A）：删除 `fastConfigApply ||` 短路——statusChangeSummary 已含
        // appliedPercent(s)/mode/reason，输出一变 summary 必变本就会写；App 对自己
        // 写的 config 有乐观 UI，fast 拍无条件写盘只造成拖滑块时 ~10 次/秒的
        // 全量 JSON 编码+原子写。fast-apply 后调度的 2s 跟进正常拍仍会把 RPM
        // 物理爬升反映到 status。
        if summary != lastStatusSummary || heartbeatDue || forceWrite {
            ConfigStore.saveStatus(status)
            lastStatusSummary = summary
            lastStatusWrite = now
            if !fastConfigApply { forceWriteCounter = 0 }
        }
        // 即使变化感知跳过磁盘写入，也保留内存中的最新状态，供传感器故障路径立即标注原因。
        lastStatus = status

        // 6. 调度相位（R97 抽取）：下一循环间隔 + 功耗采样间隔 + prevRawTemp。
        // 三条降级早退不进本函数——它们直调 scheduleNext，不碰 setPowerInterval/prevRawTemp（既有语义）。
        scheduleNextBeat(kind: kind, rawTemp: rawTemp, appliedPercents: appliedPercents,
                         fanStates: fanStates, onBattery: onBattery,
                         effectiveMode: effectiveConfig.mode)
    }

    // MARK: - 单拍阶段抽取（R77 起：把 beat() 里自包含的阶段搬出，见各方法注释）

    /// 采集相位（R97 自 beat() 抽出，R96 方案 A 第 1 轮）：传感器读数 → rawTemp 有效性 →
    /// 平滑 → 电源/功耗/环境/夜间 → 卡死门/偏低门。产出本拍输入快照（Sample）或故障判定；
    /// 三条降级路径的落盘 + 调度是编排决策，留在 beat()（本函数不碰 lastStatus、不调
    /// scheduleNext）。故障的即时安全反应（restoreAutoAll/清 lastWrittenRPM/故障计数与
    /// 日志）随判定留在本函数——与抽取前的执行顺序逐比特一致。
    /// 引擎态读写原样保留在本函数：tempFailCount/lastOnBattery/lastPlausibleEnvTemp/
    /// envCompLogged/stuckDetector/belowAmbientSeconds/belowAmbientFaulted + controller 平滑态。
    /// 入参 actualInterval/fastApply 语义（kind）来自序章：偏低门计时按秒累计、fast 拍不计时。
    private func acquireSample(kind: BeatKind, actualInterval: TimeInterval) -> SampleOutcome {
        // 读温度（完整传感器集合）
        let sensorReadings = sensors.sensorReadings()
        let rawTemp = sensorReadings.maxTemp

        if !rawTemp.isFinite || rawTemp <= 1 {
            tempFailCount += 1
            if tempFailCount >= 5 {
                if forcedModeActive {
                    hooks.log("温度读取连续失败，恢复系统自动调度并进入安全故障状态")
                    fans.restoreAutoAll()
                    forcedModeActive = false
                    lastWrittenRPM.removeAll()
                }
            } else {
                hooks.log("温度读取失败（第 \(tempFailCount) 次），暂不改变当前风扇输出")
            }
            return .tempFail
        }
        tempFailCount = 0

        // 温度平滑
        guard let temp = controller.smooth(rawTemp: rawTemp) else {
            return .badReadHold
        }

        // 电源与功耗读数
        let onBattery = hooks.onBattery()
        let powerWatts = sensors.systemPowerWatts
        if onBattery != lastOnBattery {
            if lastOnBattery != nil {
                hooks.log(onBattery ? "切换到电池供电" : "切换到电源供电")
            }
            lastOnBattery = onBattery
        }

        // v8 环境温度 + 夜间判断（上移到合理性门之前：偏低门需要环境参照）。
        // 谷值（物理量测）与 override（用户设定）分开取：偏低门参照只用谷值——
        // override 偏高 13°+ 时会把正常空闲芯片误判失真（审查 P2-2）
        let valleyEnv = sensors.ambientEstimate(now: hooks.now(), cpu: rawTemp)
        let envTemp = config.envTempOverride ?? valleyEnv
        // 读数偏低期 rawTemp 失真会让谷值的"贴近芯片"检查判 nil——保留最近合理谷值给偏低门
        if let e = valleyEnv { lastPlausibleEnvTemp = e }
        let hour = Calendar.current.component(.hour, from: hooks.now())
        let nightActive = hour >= 22 || hour < 8
        if let env = envTemp, config.envCompensation {
            let off = FanPipeline.envOffset(envTemp: env, enabled: true)
            if abs(off) >= 1, !envCompLogged {
                hooks.log("环境温度补偿: 环境 \(String(format: "%.0f", env))°C → 偏移 \(String(format: "%+.1f", off))°")
                envCompLogged = true
            }
        }

        // v2.8/v3.0 传感器物理一致性门（两类故障模式）：
        //   卡死门：功耗波动 ≥10W 而热点读数 5 分钟逐位不变——真实传感器必有 LSB 抖动；
        //   偏低门（v3.0）：芯片（发热源）不可能比环境冷 12°C——实测出现过 cpuDie 8.4° vs
        //     环境 30.5°；当 max 恰好取到偏低读数时 AI 会误判冰凉停转风扇、92° 兜底失明。
        // 计时按秒累计/衰减（对称消抖 90s）——按拍计数在 idle 20s 间隔下确认窗会膨胀到
        // 600s（审查 P1）；fast apply 拍不计时（currentLoopInterval 会虚增，且用户拖动
        // 滑块期间冻结判定无副作用）。判失真 → 交还系统，读数恢复 90s 后自动接管。
        let wasStuck = stuckDetector.faulted
        if stuckDetector.record(rawTemp: rawTemp, powerWatts: powerWatts, now: hooks.now()) {
            hooks.log("温度传感器疑似卡死: \(String(format: "%.1f", rawTemp))°C 持续 \(Int(StuckSensorDetector.minDuration / 60)) 分钟无任何变化而功耗波动 ≥\(Int(StuckSensorDetector.minPowerSwing))W，交还系统调度")
        }
        if wasStuck && !stuckDetector.faulted {
            hooks.log("温度读数恢复变化，传感器卡死解除，重新接管")
        }
        let gateEnv: Double? = (valleyEnv ?? lastPlausibleEnvTemp)
            .flatMap { $0.isFinite && $0 > 5 ? $0 : nil }
        if let env = gateEnv, rawTemp < env - 12 {
            if !kind.isFastApply { belowAmbientSeconds = min(90, belowAmbientSeconds + actualInterval) }
        } else if !kind.isFastApply {
            belowAmbientSeconds = max(0, belowAmbientSeconds - actualInterval)
        }
        // 双阈值锁存（审查 N1/N2）：≥90s 触发、衰减到 0 才解除。累计钳顶 90 使恢复
        // 恒为 90s 合理读数（否则恢复延迟 = 故障时长，长故障后"读数已好仍挂故障横幅"）；
        // 锁存消除边界抖动的逐拍 Md/状态翻转。
        // 两个数值必须进日志：只写"低于环境"无法归因——是芯片族整族读到坏数，
        // 还是环境代理本身偏高把正常空闲芯片判成失真，两种情形修法相反（R91 实测两者
        // 在本机都出现过：cpuDie 8.4° 而 gpuDie 45°，env 26.5°）。
        if !belowAmbientFaulted, belowAmbientSeconds >= 90 {
            belowAmbientFaulted = true
            hooks.log("温度读数低于环境 12°C 持续 90s，判定读数失真，交还系统调度"
                + "（热点 \(String(format: "%.1f", rawTemp))° / 环境参照 \(gateEnv.map { String(format: "%.1f", $0) } ?? "无")°）")
        }
        if belowAmbientFaulted, belowAmbientSeconds <= 0 {
            belowAmbientFaulted = false
            hooks.log("温度读数恢复合理区间 90s，偏低失真解除，重新接管（热点 \(String(format: "%.1f", rawTemp))°）")
        }
        if stuckDetector.faulted || belowAmbientFaulted {
            // 两类传感器故障各有各的判据，横幅按实际那一条说话（卡死优先：它更具体）
            let sensorFaultReason: ControlFaultReason =
                stuckDetector.faulted ? .sensorImplausible : .sensorBelowAmbient
            if forcedModeActive {
                fans.restoreAutoAll()
                forcedModeActive = false
                lastWrittenRPM.removeAll()
            }
            return .sensorFault(sensorFaultReason)
        }

        return .ok(Sample(readings: sensorReadings, rawTemp: rawTemp, temp: temp,
                          onBattery: onBattery, powerWatts: powerWatts,
                          valleyEnv: valleyEnv, envTemp: envTemp, nightActive: nightActive))
    }

    /// 决策相位（R97 自 beat() 抽出，R96 方案 A 第 2 轮）：目标叠加（环境/夜间/电池/体感）
    /// → AI 管线（曲线锚定/学习查表 + 模型前馈信任门/影子候选冻结/step）→ FanPipeline.decide
    /// → aiIdle 主因覆盖与托底边沿锁存。近纯：输入全在入参（kind/Sample/actualInterval/
    /// effectiveConfig 值传递），引擎只读状态直读 self；写副作用仅限决策语义自带的引擎态
    /// （aiController 步进与 tuning.targetTemp/lastAIOutput/lastAIIntent/lastFeedTrust/
    /// aiIdleActive/ssd·battery·failsafe 锁存/aiCyclingGuardActive）——不碰 lastStatus/
    /// 调度/落盘。调用前编排层必须已把消毒后的 quietUntil 写进 effectiveConfig
    /// （decide 内部另有 quiet 判定，两条路径同源）。
    private func computeDecision(kind: BeatKind, sample: Sample, actualInterval: TimeInterval,
                                 effectiveConfig: FanConfig) -> BeatDecision {
        let temp = sample.temp
        let rawTemp = sample.rawTemp
        let onBattery = sample.onBattery
        let powerWatts = sample.powerWatts
        let envTemp = sample.envTemp
        let nightActive = sample.nightActive
        let sensorReadings = sample.readings

        var aiPercent: Double? = nil
        var aiIntent: AIIntent? = nil
        var curveTargetPercent: Double? = nil
        var learnedNow: Double? = nil
        // Phase 1 影子候选：必须在学习块之前冻结（学习块会用本拍 baseTarget 更新
        // 学习表/热模型；之后才查会让候选被待评样本拟合，MAE 系统性偏小）。
        // 模型/查表 × 当前/目标四路；当前温度是主判据（与实际输出同一工作点）。
        var shadowModelNow: Double? = nil
        var shadowTableNow: Double? = nil
        var shadowModelTarget: Double? = nil
        var shadowTableTarget: Double? = nil
        var guardArmedThisBeat = false
        // AI 实际控制的"目标温度"（电池+省电时控制器会放宽 +4°）。学习窗口与"压不住"检测
        // 都必须以它为准，否则会与控制器真实目标错位（电池省电下误判"压不住"/误挡学习）。
        // v8：环境补偿（夏天放宽/冬天收紧）+ 夜间安静档（+4° 更安静）叠加在用户目标之上
        // v2.6.2：目标钳位 ≤ failsafeRelease−4（84°）——环境+夜间+电池全叠可把目标推到
        // 89°C 以上(高于兜底释放线 88°),AI 在 88–92° 区间保持低转速会触发
        // "低转↔92° 全速↔88° 释放↔低转"的周期性振荡,学习窗口与"压不住"检测也全部失真
        let envOff = FanPipeline.envOffset(envTemp: envTemp, enabled: config.envCompensation)
        // v3.3 体感补偿：掌托超阈值（>40°）→ 适度收紧（AI 目标降低、曲线查表右移）。
        // 掌托数据用本拍已读的传感器读数；无效/低于阈值 → 0（零噪声代价）
        let palmComp = FanPipeline.palmComp(palmRest: sensorReadings.palmRest,
                                            enabled: effectiveConfig.palmCompensation)
        let aiTargetEff = effectiveConfig.mode == .ai
            ? max(60, min(FanPipeline.failsafeReleaseTemp - 4,
                  AIController.effectiveTarget(config.aiTargetTemp ?? 76, onBattery: onBattery,
                                               batterySaver: config.batteryPreset != nil)
                    + envOff
                    + (nightActive && config.quietHours ? 4 : 0)
                    - palmComp))
            : (config.aiTargetTemp ?? 76)
        // 静音承诺生效判定（hoist：AI 空闲交还抑制与评测排除共用同一判定；
        // quietUntil 的消毒由编排层在调用前完成，见 beat() 决策相位注释）
        let quietActive = OverlayWindow.quietActive(config: config, now: hooks.now())
        if effectiveConfig.mode == .ai {
            aiController.tuning.targetTemp = aiTargetEff
            // 曲线插值：AI 的期望转速基准（v9 曲线锚定/种子/前馈共用）。fastConfigApply 也计算，
            // 保证 UI 能持续展示"曲线基准 vs AI 实际"的协同关系。
            // 查表温度减 envOff：与曲线模式的实际执行语义一致（曲线模式按 temp-envOff 查表），
            // 否则夏天 AI 稳态锚定值会高于用户曲线真正会执行的输出，"曲线基准"UI 刻度也失真。
            // 曲线源用 activeCurve（电池档 > 夜间档 > 基础曲线，与 decide() 的选择链一致）：
            // 电池省电时目标放宽 +4°（工作点更热），基础曲线在更热温度上期望值反而更高，
            // 用基础曲线锚定会把 AI 稳态拉向高转速——与省电意图正相反；夜间安静档同理。
            let anchorCurve = FanPipeline.activeCurve(config: effectiveConfig,
                                                      onBattery: onBattery, nightActive: nightActive)
            let curvePct = FanConfig.percent(temp: temp - envOff, curve: anchorCurve)
            curveTargetPercent = curvePct
            if kind.isFastApply {
                aiPercent = lastAIOutput
                aiIntent = lastAIIntent
            } else {
                // 学习查表与参数模型互补：模型成熟（≥30 样本）时用其外推预测，
                // 与查表取较大者（模型能覆盖查表没见过的温度/负载组合）
                let learnedPct = thermalLearn.percent(for: temp, onBattery: onBattery,
                                                      powerWatts: powerWatts)
                learnedNow = learnedPct
                // R89 L5 元学习：前馈信任门——预测误差证据（errEma）超限时模型预测
                // 不参与前馈，回退纯查表；证据恢复自动再信任。边沿日志防刷屏。
                let feedTrustNow = thermalModel.feedforwardTrusted
                if feedTrustNow != lastFeedTrust {
                    hooks.log(feedTrustNow
                        ? "AI: 热模型预测误差回落，前馈恢复参与（模型与查表互补）"
                        : "AI: 热模型预测误差超限，前馈暂停（回退查表）；持续超限将触发辨识重置")
                    lastFeedTrust = feedTrustNow
                }
                let modelPct = feedTrustNow
                    ? thermalModel.predictedPercent(for: envTemp ?? 25,
                                                     power: powerWatts ?? 0,
                                                     targetTemp: aiTargetEff)
                    : nil
                // 影子候选冻结（学习块之前）：模型@当前/目标 + 查表@当前/目标。
                // 查表用只读入口，不改功耗档滞回；模型用含 0 的反解（need≤0 也是预测）。
                // 影子**不受上面那道信任门约束**：它是量具不是控制——模型被暂停前馈时
                // 更要把它的预测误差记下来，那正是判断"该不该重新信任"的证据。
                if let env = envTemp, let p = powerWatts {
                    shadowModelNow = thermalModel.predictedPercentIncludingZero(
                        for: env, power: p, targetTemp: temp)
                    shadowModelTarget = thermalModel.predictedPercentIncludingZero(
                        for: env, power: p, targetTemp: aiTargetEff)
                }
                shadowTableNow = thermalLearn.percentReadOnly(
                    for: temp, onBattery: onBattery, powerWatts: powerWatts)
                shadowTableTarget = thermalLearn.percentReadOnly(
                    for: aiTargetEff, onBattery: onBattery, powerWatts: powerWatts)
                let feedPct: Double? = {
                    switch (learnedPct, modelPct) {
                    case let (l?, m?): return max(l, m)
                    case let (l?, nil): return l
                    case let (nil, m?): return m
                    case (nil, nil): return nil
                    }
                }()
                let components = hooks.powerComponents()
                aiPercent = aiController.step(temp: temp,
                                              learned: feedPct,
                                              curvePercent: curvePct,
                                              powerWatts: powerWatts,
                                              cpuPower: components.cpu,
                                              gpuPower: components.gpu,
                                              allowRelease: !quietActive,
                                              dt: actualInterval)
                lastAIOutput = aiPercent
                lastAIIntent = aiController.intent(temp: temp)
                aiIntent = lastAIIntent
            }
        }
        // v2.9.2/v3.1 启停循环抑制边沿日志（释放后快速被夺回 = 被动平衡高于夺回线）
        if aiController.cyclingGuardArmed != aiCyclingGuardActive {
            guardArmedThisBeat = aiController.cyclingGuardArmed
            aiCyclingGuardActive = aiController.cyclingGuardArmed
            let gmin = Int(aiController.currentGuardSeconds / 60)
            let gtext = gmin >= 120 ? "\(gmin / 60) 小时" : "\(gmin) 分钟"
            hooks.log(aiCyclingGuardActive
                ? "AI: 检测到停转-启转循环（被动热浸泡平衡高于夺回线），抑制期内保持最低转速稳定运行（\(gtext)后重试交还）"
                : "AI: 启停循环抑制解除，恢复空闲交还评估")
        }

        let nandTemp = sensorReadings.ssd ?? 0
        let battTemp = sensors.batteryTemperature
        let decision = FanPipeline.decide(config: effectiveConfig, smoothedTemp: temp, rawTemp: rawTemp,
                                          nandTemp: nandTemp, onBattery: onBattery,
                                          aiPercent: aiPercent, now: hooks.now(),
                                          nightActive: nightActive,
                                          envTemp: envTemp,
                                          palmComp: palmComp,
                                          wasSSDGuardActive: ssdGuardActive,
                                          wasSSDCriticalActive: ssdCriticalActive,
                                          wasFailsafeActive: failsafeActive,
                                          battTemp: battTemp,
                                          wasBatteryGuardActive: batteryGuardActive,
                                          wasBatteryCriticalActive: batteryCriticalActive)

        var reason = decision.reason
        // AI 空闲交还判定：AI 模式下 aiPercent 为 nil（AI 主动交还）且没有被托底/兜底覆盖
        let aiIdleNow = effectiveConfig.mode == .ai && aiPercent == nil && reason == .ai
        if aiIdleNow { reason = .aiIdle }

        // 边沿日志（状态翻转才打）
        if aiIdleNow != aiIdleActive {
            if aiIdleNow {
                hooks.log("AI: 持续低负载，交还系统调度（风扇有机会降转/停转）")
            } else {
                if effectiveConfig.mode == .ai {
                    hooks.log("AI: 负载回升，重新接管风扇")
                }
            }
            aiIdleActive = aiIdleNow
        }

        if decision.ssdGuard != ssdGuardActive {
            ssdGuardActive = decision.ssdGuard
            hooks.log(ssdGuardActive
                ? "SSD 高温托底触发: NAND \(String(format: "%.1f", nandTemp))°C"
                : "SSD 温度回落: NAND \(String(format: "%.1f", nandTemp))°C")
        }
        ssdCriticalActive = decision.ssdCriticalActive
        if decision.batteryGuard != batteryGuardActive {
            batteryGuardActive = decision.batteryGuard
            hooks.log(batteryGuardActive
                ? "电池高温托底触发: \(String(format: "%.1f", battTemp))°C"
                : "电池温度回落: \(String(format: "%.1f", battTemp))°C")
        }
        batteryCriticalActive = decision.batteryCriticalActive
        if decision.failsafeActive != failsafeActive {
            failsafeActive = decision.failsafeActive
            hooks.log(failsafeActive
                ? "高温兜底触发: \(String(format: "%.1f", rawTemp))°C ≥ \(Int(FanPipeline.failsafeTemp))°C，全速运行"
                : "高温兜底解除: \(String(format: "%.1f", rawTemp))°C")
        }

        return BeatDecision(decision: decision, reason: reason,
                            aiPercent: aiPercent, aiIntent: aiIntent,
                            curveTargetPercent: curveTargetPercent, learnedNow: learnedNow,
                            shadowModelNow: shadowModelNow, shadowTableNow: shadowTableNow,
                            shadowModelTarget: shadowModelTarget, shadowTableTarget: shadowTableTarget,
                            palmComp: palmComp, aiTargetEff: aiTargetEff,
                            quietActive: quietActive, guardArmedThisBeat: guardArmedThisBeat)
    }

    /// 执行相位·写核心（R99 自 beat() 抽出，R96 方案 A 第 3a 轮）：闭环故障试探协议
    ///（写-验证-交还，30s 时间基准）+ 正常写循环（死区/定期重写）。只搬"真正下发转速"
    /// 的部分——shape/slew 成形与偏移计算留编排层（热经验学习块夹在成形与写入之间，
    /// 顺序不可动）。本段无 fastConfigApply 引用，故不需要 kind。
    /// 引擎态读写原样保留：writeHealth/feedbackHealth/lastProbeTime/probeVerifyLoops/
    /// forcedModeActive/lastWrittenRPM/loopCount。不碰 lastStatus/调度/落盘。
    private func applyWrites(fanStates: [FanState], percents: [Double], shapedBase: Double,
                             appliedPercent: Double, appliedPercents: [Double]) -> FanWriteResult {
        // 闭环故障（SMC 写入连续失败 / 风扇实际转速持续不跟随）：
        // 交还系统调度并保持——此前 faulted 后下一拍 mustReassert 立即重新写回，
        // 形成"交还→夺回"每 ~6 拍一轮的振荡（restoreAutoAll 清空 lastWrittenRPM 后
        // 反馈检查单拍即清零 fault），Md 翻转还会打断 EC 的升速斜坡自我延长。
        // v2.6.2 试探协议（写-验证-交还，30s 时间基准）：
        //   1. 试探拍：写入目标（SMC 保持强制模式）→ 验证期 3 拍让风扇物理爬升，
        //      feedbackHealth.record 用 lastWrittenRPM 检查跟随；
        //   2. 验证期结束仍 faulted → 交还系统；解除走 FanFeedbackHealth 自解
        //      （交还/匹配计拍），阈值随 faultStreak 退避 3→48（R24，非锁存）；
        //   3. 30s 后再试探。试探间隔本身不退避（控制律回退后保持 72 状态）。
        // 此前 probe 后不交还，SMC 被钉在过期强制 RPM 上（status 却报"已交还"），
        // 且周期按拍数（idle 20s/拍时 6 分钟才探一次）。
        let controlBlocked = writeHealth.faulted || feedbackHealth.faulted
        // 影子账本的"实际"必须是真写下去的值：全风扇读失败/本拍写失败/故障试探期
        // 都不算。writeHealth 的 fault 要连续失败才置位（单拍失败不 fault），
        // 故这里用本拍局部结果，而不是只看 faulted。
        var appliedWriteSucceeded = false
        var writtenRPM: [Int: Double] = [:]
        var outPercent = appliedPercent
        var outPercents = appliedPercents
        if controlBlocked {
            let probeDue = hooks.now().timeIntervalSince(lastProbeTime) >= 30
            if probeDue, probeVerifyLoops <= 0 {
                lastProbeTime = hooks.now()
                var probeOK = !fanStates.isEmpty
                for (i, st) in fanStates.enumerated() {
                    do {
                        let pct = i < percents.count ? percents[i] : shapedBase
                        let rpm = fans.rpm(forPercent: pct, state: st)
                        try fans.setForcedRPM(state: st, rpm: rpm)
                        lastWrittenRPM[st.id] = rpm
                    } catch {
                        probeOK = false
                        hooks.log("故障试探写入失败: \(error)")
                    }
                }
                writeHealth.record(loopSuccess: probeOK)
                if probeOK {
                    // 设 4：本拍末尾 -=1 后剩 3，保证注释承诺的完整 3 拍严格验证窗
                    probeVerifyLoops = 4
                    // R27（L3-F6）：试探写入即进入强制模式语义——验证失败交还时
                    // 才能无条件 restoreAutoAll，避免「仅启动期故障、此前无正常写」
                    // 时 SMC 残留强制 RPM。
                    forcedModeActive = true
                    hooks.log("故障试探写入成功，进入跟随验证（3 拍）…")
                }
            }
            if probeVerifyLoops > 0 {
                // 验证期拍：不重写、不交还，feedbackHealth.record（拍首已调用）
                // 用 lastWrittenRPM 检查风扇是否跟随；3 拍后仍 faulted → 下拍交还
                probeVerifyLoops -= 1
            } else {
                if forcedModeActive {
                    fans.restoreAutoAll()
                    forcedModeActive = false
                    lastWrittenRPM.removeAll()
                    hooks.log(feedbackHealth.faulted
                        ? "风扇实际 RPM 持续未跟随目标，调速闭环失效，已交还系统调度"
                        : "风扇写入连续失败，调速闭环失效，已交还系统调度")
                }
                outPercent = 0
                outPercents = []
            }
        } else {
            let mustReassert = !forcedModeActive || loopCount % REASSERT_LOOPS == 0
            var loopWriteFailed = false
            // fanStates 为空但 targetPercent 非 nil 时，说明 SMC 读取全部失败（风扇状态严格读取
            // 后失败风扇被跳过）或风扇键缺失，不能当作"写入成功"——
            // 否则 writeHealth 永远不会 fault，形成静默故障。
            if fanStates.isEmpty {
                loopWriteFailed = true
                hooks.log("风扇状态读取全部失败（\(fans.fanCount) 个风扇），记为写入失败")
            }
            for (i, st) in fanStates.enumerated() {
                do {
                    let pct = i < percents.count ? percents[i] : shapedBase
                    let rpm = fans.rpm(forPercent: pct, state: st)
                    let lastRPM = lastWrittenRPM[st.id] ?? -1e9
                    if mustReassert || abs(lastRPM - rpm) > RPM_DEADBAND {
                        try fans.setForcedRPM(state: st, rpm: rpm)
                        lastWrittenRPM[st.id] = rpm
                    }
                    writtenRPM[st.id] = lastWrittenRPM[st.id]
                } catch {
                    loopWriteFailed = true
                    hooks.log("风扇 \(st.id) 写入失败: \(error)")
                }
            }
            // 执行链可观测性：连续写失败超阈值 → 闭环已失效，交还系统并上报，
            // 避免 daemon"以为在控制"而风扇实际无人管的静默故障
            writeHealth.record(loopSuccess: !loopWriteFailed)
            forcedModeActive = true
            appliedWriteSucceeded = !loopWriteFailed && !fanStates.isEmpty
            // v3.6.1：恢复正常写路径时清掉残留的验证计数——故障在验证期内自愈
            //（controlBlocked 转 false）时计数器无人复位，会残留 1-2 拍，
            // 下次故障期先空耗拍数做"伪验证"再走交还分支
            probeVerifyLoops = 0
        }
        return FanWriteResult(writtenRPM: writtenRPM, appliedPercent: outPercent,
                              appliedPercents: outPercents,
                              appliedWriteSucceeded: appliedWriteSucceeded)
    }

    /// 执行相位·系统交还（R99 自 beat() 抽出）：targetPercent == nil（auto / AI 空闲
    /// 交还）时的复位——只在状态切换时恢复一次；压不住/全力散热标志同处清除
    ///（退出 AI 主动调速后黄提示不得挂留）。
    private func handbackToSystem(reason: ControlReason) {
        if forcedModeActive {
            fans.restoreAutoAll()
            forcedModeActive = false
            lastWrittenRPM.removeAll()
            controller.clearOutput()
            if reason != .aiIdle {
                hooks.log("切换到系统自动调度")
            }
        }
        // 不在 AI 主动调速时，清除"目标压不住"状态（避免切出 AI 后残留 stale 标志）
        if targetUnreachableLogged {
            targetUnreachable = false
            targetUnreachableLogged = false
        }
        targetUnreachableSince = nil
        // R77：全力散热同处清除——它是同一条路径上的弱信号，AI 交还期间不成立；
        // 漏掉这里会让退出 AI 主动调速后黄提示一直挂在面板上
        aiHighEffortState = false
        aiHighEffortSince = nil
    }

    /// 调度相位（R97 自 beat() 抽出，R96 方案 A 第 1 轮）：下一拍间隔 + 功耗采样间隔 +
    /// prevRawTemp 更新。仅正常完拍路径调用——三条降级早退仍直调 scheduleNext：
    /// 早退不碰 setPowerInterval/prevRawTemp 是既有语义，搬家不改。
    /// effectiveMode 参数化的原因：effectiveConfig 是 beat() 局部量（boost 过期/passive/
    /// 校准门可把 mode 语义化为 auto），本函数读不到 config 之外的修正，必须传入。
    private func scheduleNextBeat(kind: BeatKind, rawTemp: Double, appliedPercents: [Double],
                                  fanStates: [FanState], onBattery: Bool, effectiveMode: FanMode) {
        if !kind.isFastApply {
            let nextInterval = computeNextInterval(
                rawTemp: rawTemp, targetPercents: appliedPercents.isEmpty ? nil : appliedPercents,
                fanStates: fanStates, onBattery: onBattery)
            scheduleNext(interval: nextInterval)
            // #6: 自适应功耗采样间隔（高温/AI 主动控温 → 10s，凉机 → 60s，默认 20s）。
            // AI 空闲交还后（aiIdleActive）风扇归系统调度，分项功耗只喂 AI 前馈，
            // 此期间高频采样纯属浪费电——按非 AI 对待；温度 <55°C 时不分模式一律 60s
            if rawTemp >= 80 || (effectiveMode == .ai && !aiIdleActive) {
                hooks.setPowerInterval(10)
            } else if rawTemp < 55 {
                hooks.setPowerInterval(60)
            } else {
                hooks.setPowerInterval(20)
            }
        } else {
            // fastConfigApply 刚写了目标 RPM，但风扇物理加速/减速需要 1-3s。
            // 立即调度一次 2s 跟进循环，让 actualRPM 的变化快速反映到 status.json，
            // 而不是等下一个正常循环（稳态时可能 5-20s 后）。
            scheduleNext(interval: 2.0)
        }
        // 无条件更新 prevRawTemp（在 computeNextInterval 读取之后）：fastConfigApply
        // 期间温度也在变化，不更新会导致下次正常循环 tempChange=|raw-prevRaw| 偏大
        //（包含 fastConfigApply 期间变化），被 computeNextInterval 误判为"温度快速变化"，
        // 强制使用 LOOP_INTERVAL_MIN（1s）。更新后 tempChange 只反映两次循环间的真实变化。
        prevRawTemp = rawTemp
    }

    /// 应用"重置 AI 热经验"请求（App 写 reset-learn.flag → daemon 消费并删除）。
    ///
    /// 从 beat() 抽出（R77）：该阶段不读写任何 beat 局部变量，只动引擎自身状态
    /// （thermalLearn/calibrationSamples/calibrationTimedOut/learnDirty），
    /// 是纯自包含阶段，搬出后 beat() 少一层嵌套、语义边界更清楚。
    /// 关键约束（v3.6.1 事故）：删除标志失败必须**中止**本拍重置——曾用 `try?` 吞掉错误，
    /// 标志永存 → 每拍重置学习 + 每 60s 落盘空表，学习永久无法积累。
    private func applyPendingLearnReset() {
        guard FileManager.default.fileExists(atPath: FanCtlPaths.resetLearnFlag.path) else { return }
        do {
            try FileManager.default.removeItem(at: FanCtlPaths.resetLearnFlag)
            thermalLearn = ThermalLearn()
            calibrationSamples = 0
            calibrationTimedOut = false
            learnDirty = true
            hooks.log("AI 热经验已重置，将从零重新积累")
        } catch {
            // v3.6.1：删除失败必须中止本拍重置——`try?` 吞掉后标志永存，
            // 每拍重置学习 + 每 60s 落盘空表，学习永久无法积累
            hooks.log("AI 热经验重置标志删除失败（\(error)），下拍重试")
        }
    }

    /// 本机是否"无风扇可管"（passive cooling，如 MacBook Air）。
    ///
    /// 从 beat() 抽出（R77）：该阶段只读 fans.fanCount 与 hardwareProfile，
    /// 只写 hardwareProfile?.fanCount，并返回一个 Bool，不依赖任何 beat 局部量。
    ///
    /// 4.0 审查修复：FNum 在 init 只读一次，启动瞬时读取失败会把**有扇机器**永久钉在
    /// passive 语义（B1 前该故障走 controlFault 响亮路径，B1 后变成安静的错误语义）。
    /// 故 fanCount==0 期间每 30s 低频重探，恢复即翻正并更正画像；
    /// 真 passive 机器的代价 = 每 30s 一次单键读。
    private func detectPassiveMachine() -> Bool {
        if fans.fanCount == 0 {
            if fans.rescanFanCountIfNeeded(now: hooks.now()) {
                hardwareProfile?.fanCount = fans.fanCount
                hooks.log("FNum 读取恢复：检测到 \(fans.fanCount) 个风扇，退出 passive 语义（硬件画像已更正）")
            }
        }
        return fans.fanCount == 0
    }

    /// 冷启动校准观察期的状态机（4.0 B2）：决定本拍是否处于"先观察系统散热特性"的观察期，
    /// 并在**进出边沿**做收口。
    ///
    /// 从 beat() 抽出（R77）：该阶段只读 configMode/passiveMachine 与引擎自身状态，
    /// 只写 calibrationTimedOut / calibrating / calibratingStartedAt（外加退出边沿的
    /// AI 控制器复位），不依赖任何 beat 局部量。原 `calibrationDue` 局部变量不被本拍
    /// 后续代码使用，故随本阶段一并内化。
    ///
    /// 两条被真实缺陷教训钉住的语义，改动前必读：
    ///  - 超时 latch（calibrationTimedOut）的解除时机：离开 AI 模式（用户重新选择 =
    ///    重新给观察窗），或本就无扇可校准（passive 门接管语义）。AI 在选期间 latch 恒保持。
    ///    原缺陷：超时置 calibrating=false，但下一拍 calibrationDue 仍为真 → 超时永不可达，
    ///    calibrating 无限期挂起。
    ///  - 退出边沿必须 aiController.reset()（R23 P2）：观察期 step() 不被调用，lastTemp
    ///    冻结在进期前；接管首拍会把分钟级温漂当 3s 拍斜率（kD/dtNom=24×，−4°C 冷漂 →
    ///    D 项 −96% 一拍猛打）。模式切换的 reset 只认 config.mode，calibrating 的语义切换
    ///    不触它，故必须在此收口（重置项与模式切换对齐，含 aiIdleActive）。
    private func updateCalibrationState(configMode: FanMode, passiveMachine: Bool) {
        if configMode != .ai || passiveMachine {
            calibrationTimedOut = false
        }
        let calibrationDue = configMode == .ai && !passiveMachine && !calibrationTimedOut
            && thermalLearn.learnedBucketCount < CALIBRATION_MATURE_BUCKETS
            && calibrationSamples < CALIBRATION_MIN_SAMPLES
        if calibrationDue != calibrating {
            calibrating = calibrationDue
            calibratingStartedAt = calibrationDue ? hooks.now() : nil
            if calibrationDue {
                hooks.log("AI 校准中：学习表未成熟，先观察系统散热特性（≤45 分钟或采够即接管）")
            } else {
                aiController.reset()
                lastAIOutput = nil
                lastAIIntent = nil
                aiIdleActive = false
            }
        }
    }

    /// 处理"风扇状态读不到"的失联风扇：累计失联时长，超过阈值即交还系统调度（去抖）。
    ///
    /// 从 beat() 抽出（R77）：该阶段只读 presentFanIDs、只写自己的三份记忆
    /// （invisibleFanSince / handedBackInvisibleFans / lastWrittenRPM[id]），
    /// 不碰任何 beat 局部变量，是干净的一拍阶段。
    ///
    /// R43：一把风扇连续失联满 FANLOSS_HANDBACK_SECONDS 才交还——去抖，避免单拍读失败
    /// 就反复交还/夺回。R27：交还写失败也算"本轮失联已处理"（键整体缺失的风扇从没被本
    /// 进程强制过，无钉住风险，逐拍重试只会刷日志；失败本身出声，不静默）。
    private func reapMissingFans(presentFanIDs: Set<Int>, now: Date) {
        for id in 0..<fans.fanCount where !presentFanIDs.contains(id) {
            let since = invisibleFanSince[id] ?? now
            invisibleFanSince[id] = since
            let lostFor = now.timeIntervalSince(since)
            guard lostFor >= FANLOSS_HANDBACK_SECONDS else { continue }
            guard !handedBackInvisibleFans.contains(id) else { continue }
            handedBackInvisibleFans.insert(id)
            // 过期命令基线一并作废：恢复可见后不能拿旧目标做跟随比较（会挂假故障）
            lastWrittenRPM.removeValue(forKey: id)
            // 交还写失败也算"本轮失联已处理"：键整体缺失的风扇从没被本进程强制过（同键
            // setForcedRPM 必失败），无钉住风险，逐拍重试只会刷日志。失败本身出声，不静默。
            do {
                try fans.restoreAuto(fan: id)
                hooks.log("风扇 \(id) 连续 \(Int(lostFor))s 读不到状态，已交还系统调度")
            } catch {
                hooks.log("风扇 \(id) 读不到状态，交还写入亦失败（该键可能整体不存在）: \(error)")
            }
        }
        // 恢复可见的风扇：清掉失联记忆与"已交还"标记，下次真失联重新计时
        for id in presentFanIDs {
            invisibleFanSince.removeValue(forKey: id)
        }
        handedBackInvisibleFans = handedBackInvisibleFans.subtracting(presentFanIDs)
    }

    // MARK: - 自适应循环间隔计算（原 main.swift 顶层函数迁入）

    private func computeNextInterval(rawTemp: Double, targetPercents: [Double]?,
                                     fanStates: [FanState], onBattery: Bool) -> TimeInterval {
        // 高温兜底/SSD 托底/电池托底活跃时保持短间隔快速响应
        if failsafeActive || ssdGuardActive || batteryGuardActive { return LOOP_INTERVAL_MIN }

        let tempChange = abs(rawTemp - prevRawTemp)
        let hot = rawTemp >= 80
        let warm = rawTemp >= 70

        // 温度快速变化（2 拍温差 > 3°C，对应 >1°C/s）
        if tempChange > 3 { return LOOP_INTERVAL_MIN }
        // 温度在变（温差 > 1°C）
        if tempChange > 1 { return LOOP_INTERVAL_DEFAULT }
        // 温度高（≥80°C）即使稳定也保持中间隔监控
        if hot { return LOOP_INTERVAL_DEFAULT }
        // 电池供电 + 安静档 + 温度不高 → 拉长间隔省电
        if onBattery && config.batteryPreset != nil && !warm { return LOOP_INTERVAL_COOL }
        // 风扇在最低转速 + 温度凉爽（<60°C）→ 长间隔
        // 注意：fanStates 为空时 allSatisfy 返回 true（空真命题），需显式排除
        // targetPercents（appliedPercents）按 fanStates 顺序构建，索引 i 对应 fanStates[i]，
        // 不能用 st.id 索引——当某个风扇状态读取失败被 compactMap 跳过时，
        // fanStates[0].id 可能是 1，targets[1] 会越界（targets.count=1）导致 allAtMin 永远 false，
        // 即使所有可用风扇都在最低转速也不会进入 LOOP_INTERVAL_IDLE，浪费能耗。
        let allAtMin = !fanStates.isEmpty && fanStates.enumerated().allSatisfy { (i, _) in
            guard let targets = targetPercents, i < targets.count else { return false }
            return targets[i] < 5  // 百分比 <5% 视为最低转速
        }
        if allAtMin && rawTemp < 55 { return LOOP_INTERVAL_IDLE }
        // 负载结束回落期：温度已降但输出仍高位（>25%）时保持短间隔。
        // 否则 10s 长间隔 × 降速限速 6%/拍 → 80%→0% 需 ~140s，风扇在任务结束后长时间不安静；
        // 短间隔让降速限速尽快到位（参数按 3s 标称拍调校）
        if let lastOut = controller.lastAppliedPercent, lastOut > 25 { return LOOP_INTERVAL_DEFAULT }
        // 温度温和（<70°C）且稳定
        if !warm { return LOOP_INTERVAL_COOL }
        // 默认稳态间隔
        return LOOP_INTERVAL_STABLE
    }

    private func scheduleNext(interval: TimeInterval) {
        currentLoopInterval = interval
        hooks.schedule(interval)
    }
}
