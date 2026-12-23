//  CodexQuota — macOS 状态栏常驻组件，实时显示 Codex 额度（5 小时 / 7 天窗口）与 OpenAI API 余额估算
//  额度优先读取 Codex app-server 实时接口；不可用时回退到 ~/.codex/sessions JSONL 快照
//
//  编译：见 ../build.sh
//  调试：CodexQuota --probe   （打印一次额度后退出，不启动 UI）

import AppKit
import Darwin
import Foundation
import UserNotifications

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate, NSTextFieldDelegate, UNUserNotificationCenterDelegate {
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var quota: Quota?
    private var codexQuotaRequestRunning = false
    private var codexQuotaRequestAttemptAt: Date?
    private var codexQuotaRefreshError: String?
    private var flashText: String?
    private var subEnd: Date?

    var openAIUsage: OpenAICycleUsage?
    // Keychain 只允许在后台读；UI 绘制不能同步触发授权弹窗。
    var openAIAdminKeyPresent: Bool?
    var openAIUsageError: String?
    var openAIUsageLoading = false
    var openAIUsageRequestRunning = false
    var openAIRequestGeneration = 0
    var openAIUsageAttemptAt: Date?

    private var refreshTimer: Timer?
    private var menuOpen = false
    private var menuNeedsRefresh = false

    // OpenAI API 菜单区块
    private var openAIBudgetValue: NSTextField!
    private var openAIBudgetBar: BarView!
    private var openAISectionSeparatorItem: NSMenuItem!
    private var openAIBudgetItem: NSMenuItem!
    private var openAIBudgetBarItem: NSMenuItem!
    private var openAIStateItem: NSMenuItem!
    private var openAIStateValue: NSTextField!

    private static let openAIBalanceNotifyID = "openai-balance-low"
    private static let rowWidth: CGFloat = 268
    /// 统一安全缓冲：所有展示/告警的预计余量均预扣 $1.00，避免临界超额。
    static let openAIBalanceSafetyBufferUSD: Double = 1.0

    private var lastMenubarDark: Bool?
    private var notifiedResetAt: [String: TimeInterval] = [:]

    // 菜单动态行
    private var planBadge: NSTextField!
    private var pBar: BarView!
    private var pValue: NSTextField!
    private var pLabel: NSTextField!
    private var sBar: BarView!
    private var sValue: NSTextField!
    private var sLabel: NSTextField!
    private var accountField: NSTextField!
    private var pRowItem: NSMenuItem!
    private var sRowItem: NSMenuItem!
    private var pBarItem: NSMenuItem!
    private var sBarItem: NSMenuItem!
    private var subItem: NSMenuItem!
    private var subValue: NSTextField!

    // 偏好设置窗口状态（由 SettingsWindow.swift 扩展管理）
    var settingsWindow: NSWindow?
    var settingsPageViews: [NSView] = []
    var settingsSwitches: [String: NSSwitch] = [:]
    var settingsAPIKeyField: NSSecureTextField?
    var settingsAPIKeyStatusLabel: NSTextField?
    var settingsBudgetField: NSTextField?
    var settingsBalanceField: NSTextField?
    var settingsNotifyThresholdField: NSTextField?
    var settingsNotifyThresholdLabel: NSTextField?
    var settingsAPIThresholdLabel: NSTextField?
    var settingsAPIThresholdField: NSTextField?
    var settingsPreviewImageView: NSImageView?
    var settingsSidebarButtons: [NSButton] = []
    var settingsSectionOffsets: [CGFloat] = []

    var notifyEnabled: Bool { !UserDefaults.standard.bool(forKey: "notifyDisabled") }

    var notifyThreshold: Double {
        let t = UserDefaults.standard.double(forKey: "notifyThreshold")
        return t > 0 ? t : 20
    }

    var openAIBalanceNotifyEnabled: Bool { !UserDefaults.standard.bool(forKey: "openAIBalanceNotifyDisabled") }

    var openAIBalanceNotifyThreshold: Double {
        let t = UserDefaults.standard.double(forKey: "openAIBalanceNotifyThresholdUSD")
        return t > 0 ? t : 25
    }

    var openAIMonthlyBudget: Double? {
        let value = UserDefaults.standard.double(forKey: "openAIMonthlyBudgetUSD")
        return value > 0 ? value : nil
    }

    private var showOpenAISection: Bool {
        UserDefaults.standard.object(forKey: "showOpenAISection") as? Bool ?? true
    }

    private let openAICycleKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    var openAICurrentCycleKey: String {
        openAICycleKeyFormatter.string(from: OpenAIUsageClient.billingCycleStart(for: Date()))
    }

    // MARK: 生命周期

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = loadStatusIcon()
        statusItem.button?.imagePosition = .imageLeading
        statusItem.button?.addObserver(self, forKeyPath: "effectiveAppearance", options: [.new], context: nil)

        UserDefaults.standard.register(defaults: [
            "statusShowLogo": false,
            "statusShowRing": true,
            "statusShowPercent": false,
            "statusShowBalance": true
        ])

        menu = buildMenu()
        menu.delegate = self
        // Do not attach as NSStatusItem.menu: on this machine its tracking session closes
        // a few seconds after click. Pop it up from the button's mouse-up action instead.
        statusItem.menu = nil
        statusItem.button?.target = self
        statusItem.button?.action = #selector(showQuotaMenu(_:))
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

        reload()
        refreshCodexQuota(force: true)
        refreshOpenAIUsageIfNeeded(force: true)

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.reload()
            self?.refreshCodexQuota()
            self?.refreshOpenAIUsageIfNeeded(force: false, minInterval: 5 * 60)
        }

        if launchShowSettings {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.openSettings() }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.reload()
            self?.refreshCodexQuota(force: true)
            self?.refreshOpenAIUsageIfNeeded(force: true)
        }
    }

    // MARK: 菜单构建

    private func makeRow(_ label: String, bold: Bool = false, valueX: CGFloat = 124) -> (NSMenuItem, NSTextField) {
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let v = NSView(frame: NSRect(x: 0, y: 0, width: Self.rowWidth, height: 22))

        let l = NSTextField(labelWithString: label)
        l.frame = NSRect(x: 14, y: 4, width: valueX - 14 - 6, height: 15)
        l.font = bold ? .boldSystemFont(ofSize: 13) : .systemFont(ofSize: 13)
        l.textColor = .labelColor
        l.lineBreakMode = .byTruncatingTail

        let r = NSTextField(labelWithString: "—")
        r.frame = NSRect(x: valueX, y: 4, width: Self.rowWidth - valueX - 16, height: 15)
        r.font = .monospacedDigitSystemFont(ofSize: 13, weight: bold ? .semibold : .regular)
        r.alignment = .right
        r.textColor = .labelColor
        r.lineBreakMode = .byTruncatingTail

        v.addSubview(l)
        v.addSubview(r)
        item.view = v
        objc_setAssociatedObject(item, "label", l, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return (item, r)
    }

    private func labelField(of item: NSMenuItem) -> NSTextField? {
        objc_getAssociatedObject(item, "label") as? NSTextField
    }

    private func makeBar() -> NSMenuItem {
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        let v = NSView(frame: NSRect(x: 0, y: 0, width: Self.rowWidth, height: 38))
        let bar = BarView(frame: NSRect(x: 0, y: 0, width: Self.rowWidth, height: 38))
        v.addSubview(bar)
        item.view = v
        objc_setAssociatedObject(item, "bar", bar, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return item
    }

    private func bar(of item: NSMenuItem) -> BarView? {
        objc_getAssociatedObject(item, "bar") as? BarView
    }

    private func makeHeader() -> (NSMenuItem, NSTextField) {
        makeRow(codexAccountName() ?? "Codex 额度", bold: true)
    }

    private func buildMenu() -> NSMenu {
        let m = NSMenu()
        m.delegate = self
        m.autoenablesItems = false

        let (head, planVal) = makeHeader()
        planBadge = planVal
        accountField = labelField(of: head)
        m.addItem(head)
        m.addItem(.separator())

        let (pItem, pVal) = makeRow(windowName(minutes: 300), valueX: 106)
        pRowItem = pItem
        pValue = pVal
        pLabel = labelField(of: pItem)
        m.addItem(pItem)

        pBarItem = makeBar()
        pBar = bar(of: pBarItem)
        m.addItem(pBarItem)

        let (sItem, sVal) = makeRow(windowName(minutes: 10080), valueX: 106)
        sRowItem = sItem
        sValue = sVal
        sLabel = labelField(of: sItem)
        m.addItem(sItem)

        sBarItem = makeBar()
        sBar = bar(of: sBarItem)
        m.addItem(sBarItem)

        let (subIt, subVal) = makeRow("订阅到期", valueX: 106)
        subItem = subIt
        subValue = subVal
        m.addItem(subIt)

        openAISectionSeparatorItem = NSMenuItem.separator()
        m.addItem(openAISectionSeparatorItem)

        let (apiHeadItem, apiHeadVal) = makeRow("OpenAI API", valueX: 106)
        openAIStateItem = apiHeadItem
        openAIStateValue = apiHeadVal
        if let headLabel = labelField(of: apiHeadItem) {
            headLabel.font = .systemFont(ofSize: 11)
            headLabel.textColor = .secondaryLabelColor
        }
        apiHeadVal.font = .systemFont(ofSize: 11)
        apiHeadVal.textColor = .secondaryLabelColor
        m.addItem(apiHeadItem)

        let (apiBudgetItem, apiBudgetVal) = makeRow("预计余量", valueX: 106)
        openAIBudgetItem = apiBudgetItem
        openAIBudgetValue = apiBudgetVal
        m.addItem(apiBudgetItem)

        openAIBudgetBarItem = makeBar()
        openAIBudgetBar = bar(of: openAIBudgetBarItem)
        m.addItem(openAIBudgetBarItem)

        m.addItem(.separator())

        let refreshItem = NSMenuItem(title: "立即刷新", action: #selector(refreshNow), keyEquivalent: "r")
        refreshItem.target = self
        m.addItem(refreshItem)

        let openCodex = NSMenuItem(title: "打开 Codex", action: #selector(openCodexApp), keyEquivalent: "o")
        openCodex.target = self
        m.addItem(openCodex)

        m.addItem(.separator())

        let openAISettings = NSMenuItem(title: "偏好设置", action: #selector(openSettings), keyEquivalent: "")
        // 显式 1pt 透明图标，防止 macOS 26 给“偏好设置”自动配齿轮图标
        let blank = NSImage(size: NSSize(width: 1, height: 1))
        blank.lockFocus()
        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: 1, height: 1).fill()
        blank.unlockFocus()
        openAISettings.image = blank
        openAISettings.target = self
        m.addItem(openAISettings)

        let quit = NSMenuItem(title: "退出 Codex 额度", action: #selector(quitApp), keyEquivalent: "")
        quit.target = self
        m.addItem(quit)

        applyOpenAISectionVisibility()
        return m
    }

    private func applyOpenAISectionVisibility() {
        let visible = showOpenAISection
        openAISectionSeparatorItem?.isHidden = !visible
        openAIStateItem?.isHidden = !visible
        openAIBudgetItem?.isHidden = !visible
        openAIBudgetBarItem?.isHidden = !visible || openAIMonthlyBudget == nil
    }

    // MARK: 刷新与 OpenAI 余额估算

    @objc private func showQuotaMenu(_ sender: Any?) {
        guard let button = statusItem.button, let window = button.window else { return }
        let buttonFrameInWindow = button.convert(button.bounds, to: nil)
        let buttonFrameOnScreen = window.convertToScreen(buttonFrameInWindow)
        let menuBarBottom = window.screen?.visibleFrame.maxY ?? (buttonFrameOnScreen.minY - 18)
        let anchor = NSPoint(x: buttonFrameOnScreen.minX, y: menuBarBottom - 8)
        _ = menu.popUp(positioning: nil, at: anchor, in: nil)
    }

    @objc func refreshNow() {
        flashText = "刷新中…"
        paintStatus()
        reload()
        refreshCodexQuota(force: true)
        refreshOpenAIUsageIfNeeded(force: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.flashText = nil
            self?.paintStatus()
        }
    }

    func openAIEstimatedRemaining(budget: Double, usage: OpenAICycleUsage) -> Double {
        let rawRemaining = openAIBaseEstimatedRemaining(budget: budget, usage: usage)
        return max(0, rawRemaining - Self.openAIBalanceSafetyBufferUSD)
    }

    func makeOpenAIBalanceBaseline(balance: Double, usage: OpenAICycleUsage?) -> [String: Any] {
        var baseline: [String: Any] = [
            "cycle": openAICurrentCycleKey,
            "remainingUSD": balance
        ]
        if let usage {
            if let currentCost = usage.officialCostsUSD {
                baseline["costUSD"] = currentCost
            }
            if let currentEstimate = usage.usageEstimateUSD {
                baseline["usageEstimateUSD"] = currentEstimate
            }
            let effectiveDaily = usage.effectiveDailyCostsUSD
            if !effectiveDaily.isEmpty || usage.officialCostsUSD != nil || usage.usageEstimateUSD != nil {
                let costSnapshotAt = Date().timeIntervalSince1970
                let snapshotDay = OpenAIUsageClient.utcDayStart(for: costSnapshotAt)
                baseline["costBalanceUSD"] = balance
                baseline["costFollowReady"] = true
                baseline["costSnapshotAt"] = costSnapshotAt
                baseline["costSnapshotDayUSD"] = effectiveDaily[snapshotDay] ?? 0
                baseline["costSnapshotDaySource"] = "effective"
            }
        }
        return baseline
    }

    private func openAIBaseEstimatedRemaining(budget: Double, usage: OpenAICycleUsage) -> Double {
        if let baseline = UserDefaults.standard.dictionary(forKey: "openAIBalanceBaseline"),
           baseline["cycle"] as? String == openAICurrentCycleKey,
           let startingBalance = baseline["remainingUSD"] as? Double {
            let effectiveDaily = usage.effectiveDailyCostsUSD
            if let snapshotAt = baseline["costSnapshotAt"] as? Double,
               !effectiveDaily.isEmpty {
                let balanceAtSnapshot = (baseline["costBalanceUSD"] as? Double) ?? startingBalance
                let snapshotDay = OpenAIUsageClient.utcDayStart(for: snapshotAt)
                let snapshotDayAmount: Double
                if (baseline["costSnapshotDaySource"] as? String) == "effective",
                   let savedDay = baseline["costSnapshotDayUSD"] as? Double {
                    snapshotDayAmount = savedDay
                } else if let savedDay = baseline["costSnapshotDayUSD"] as? Double, savedDay > 0 {
                    snapshotDayAmount = savedDay
                } else if let savedEstimate = baseline["usageEstimateUSD"] as? Double,
                          let savedCost = baseline["costUSD"] as? Double,
                          savedEstimate > savedCost + 0.0001 {
                    snapshotDayAmount = max(0, savedEstimate - savedCost)
                } else {
                    snapshotDayAmount = baseline["costSnapshotDayUSD"] as? Double
                        ?? effectiveDaily[snapshotDay] ?? 0
                }
                let costDelta = OpenAIUsageClient.costDeltaSinceSnapshot(
                    snapshotAt: snapshotAt,
                    snapshotDayAmountUSD: snapshotDayAmount,
                    dailyAmountsUSD: effectiveDaily)
                return max(0, balanceAtSnapshot - costDelta)
            }
            if let currentEstimate = usage.usageEstimateUSD,
               let estimateAtSnapshot = baseline["usageEstimateUSD"] as? Double {
                return max(0, startingBalance - max(0, currentEstimate - estimateAtSnapshot))
            }
            if let currentCost = usage.officialCostsUSD,
               let costAtSnapshot = baseline["costUSD"] as? Double {
                return max(0, startingBalance - max(0, currentCost - costAtSnapshot))
            }
            return startingBalance
        }
        return max(0, budget - usage.effectiveTotalUSD)
    }

    func refreshOpenAIUsageIfNeeded(force: Bool, minInterval: TimeInterval = 60) {
        if !force, let lastAttempt = openAIUsageAttemptAt,
           Date().timeIntervalSince(lastAttempt) < minInterval { return }
        guard !openAIUsageRequestRunning else { return }

        openAIRequestGeneration += 1
        let requestGeneration = openAIRequestGeneration
        openAIUsageRequestRunning = true
        openAIUsageLoading = true
        openAIUsageError = nil
        refreshSettingsAPIKeyStatus()
        openAIUsageAttemptAt = Date()
        paintOpenAIUsage()

        // 钥匙串读取放后台，避免 ACL 授权框阻塞主线程
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let apiKey = OpenAIAdminKeychain.read()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !apiKey.isEmpty else {
                DispatchQueue.main.async {
                    guard self.openAIRequestGeneration == requestGeneration else { return }
                    self.openAIAdminKeyPresent = false
                    self.settingsAPIKeyField?.placeholderString = "sk-admin-…"
                    self.refreshSettingsAPIKeyStatus()
                    self.openAIUsage = nil
                    self.openAIUsageError = nil
                    self.openAIUsageLoading = false
                    self.openAIUsageRequestRunning = false
                    self.paintOpenAIUsage()
                    self.paintStatus()
                }
                return
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, self.openAIRequestGeneration == requestGeneration else { return }
                self.openAIAdminKeyPresent = true
                self.settingsAPIKeyField?.placeholderString = "已保存（输入新 Key 可更换）"
                self.refreshSettingsAPIKeyStatus()
                self.paintOpenAIUsage()
            }

            OpenAIUsageClient.fetchBillingCycleToDate(apiKey: apiKey) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.openAIRequestGeneration == requestGeneration else { return }
                    self.openAIUsageRequestRunning = false
                    self.openAIUsageLoading = false

                    switch result {
                    case .success(let usage):
                        self.openAIUsage = usage
                        self.openAIUsageError = nil
                        self.migrateOpenAIBaselineIfNeeded(with: usage)
                    case .failure(let error):
                        self.openAIUsageError = error.localizedDescription
                    }

                    self.refreshSettingsAPIKeyStatus()
                    self.paintOpenAIUsage()
                    self.paintStatus()
                }
            }
        }
    }

    private func migrateOpenAIBaselineIfNeeded(with usage: OpenAICycleUsage) {
        guard var baseline = UserDefaults.standard.dictionary(forKey: "openAIBalanceBaseline"),
              baseline["cycle"] as? String == openAICurrentCycleKey else { return }

        var changed = false
        let startingBalance = baseline["remainingUSD"] as? Double ?? 0
        let effectiveDaily = usage.effectiveDailyCostsUSD

        if baseline["costSnapshotAt"] == nil {
            if let officialCost = usage.officialCostsUSD {
                baseline["costUSD"] = officialCost
            }
            if let currentEstimate = usage.usageEstimateUSD {
                baseline["usageEstimateUSD"] = currentEstimate
            }
            baseline["costBalanceUSD"] = startingBalance
            baseline["costFollowReady"] = true
            let costSnapshotAt = Date().timeIntervalSince1970
            let snapshotDay = OpenAIUsageClient.utcDayStart(for: costSnapshotAt)
            baseline["costSnapshotAt"] = costSnapshotAt
            baseline["costSnapshotDayUSD"] = effectiveDaily[snapshotDay] ?? 0
            baseline["costSnapshotDaySource"] = "effective"
            changed = true
        } else if (baseline["costSnapshotDaySource"] as? String) != "effective",
                  let snapshotAt = baseline["costSnapshotAt"] as? Double {
            let snapshotDay = OpenAIUsageClient.utcDayStart(for: snapshotAt)
            let savedDay = baseline["costSnapshotDayUSD"] as? Double
            if (savedDay ?? 0) == 0,
               let savedEstimate = baseline["usageEstimateUSD"] as? Double,
               let savedCost = baseline["costUSD"] as? Double,
               savedEstimate > savedCost + 0.0001 {
                baseline["costSnapshotDayUSD"] = max(0, savedEstimate - savedCost)
            } else if savedDay == nil {
                baseline["costSnapshotDayUSD"] = effectiveDaily[snapshotDay] ?? 0
            }
            if baseline["costBalanceUSD"] == nil {
                baseline["costBalanceUSD"] = startingBalance
            }
            baseline["costFollowReady"] = true
            baseline["costSnapshotDaySource"] = "effective"
            changed = true
        }

        if changed {
            UserDefaults.standard.set(baseline, forKey: "openAIBalanceBaseline")
        }
    }

    private func paintOpenAIUsage() {
        let deferredForMenuClose = deferMenuUpdateWhileOpen()
        guard openAIBudgetValue != nil else { return }
        if !deferredForMenuClose {
            applyOpenAISectionVisibility()
        }

        let hasKey = openAIAdminKeyPresent == true
        let stateText = openAIStateText(hasKey: hasKey)
        let dotColor: NSColor
        if openAIAdminKeyPresent == nil || openAIUsageLoading {
            dotColor = .systemYellow
        } else if !hasKey {
            dotColor = .systemGray
        } else if openAIUsageError != nil {
            dotColor = .systemRed
        } else if let u = openAIUsage {
            dotColor = (u.usesUsageEstimate || !u.unpricedModels.isEmpty) ? .systemYellow : .systemGreen
        } else {
            dotColor = .systemGray
        }

        let ps = NSMutableParagraphStyle()
        ps.alignment = .right
        let stateAttr = NSMutableAttributedString()
        stateAttr.append(NSAttributedString(string: "● ", attributes: [
            .font: NSFont.systemFont(ofSize: 7),
            .foregroundColor: dotColor,
            .baselineOffset: 2,
            .paragraphStyle: ps
        ]))
        stateAttr.append(NSAttributedString(string: stateText, attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: ps
        ]))

        openAIStateValue.attributedStringValue = stateAttr
        openAIStateValue.toolTip = openAIUsageError ?? openAIUsage.map(openAIUsageTooltip)

        guard let budget = openAIMonthlyBudget else {
            openAIBudgetValue.stringValue = "未设预算"
            openAIBudgetValue.toolTip = "在「偏好设置 → API 用量」中填写周期预算后显示预计余量"
            openAIBudgetBar.percent = 0
            openAIBudgetBar.labelText = "—"
            if !deferredForMenuClose { openAIBudgetBarItem.isHidden = true }
            return
        }

        if !deferredForMenuClose {
            openAIBudgetBarItem.isHidden = !showOpenAISection
        }

        if let usage = openAIUsage {
            let remaining = openAIEstimatedRemaining(budget: budget, usage: usage)
            let percent = max(0, min(100, remaining / budget * 100))
            openAIBudgetValue.attributedStringValue = budgetValueAttr(remaining: remaining,
                                                                      budget: budget,
                                                                      low: remaining <= openAIBalanceNotifyThreshold,
                                                                      ps: ps)
            openAIBudgetValue.toolTip = "预计余量 / 本周期预算（已统一预扣 $1.00 安全缓冲防超额）。按 OpenAI Costs/Usage 合并日桶实时扣减，非官方实时预付余额。"
            openAIBudgetBar.percent = percent
            openAIBudgetBar.color = barColor(forRemain: percent)
            openAIBudgetBar.labelText = pct(percent)
            checkOpenAIBalanceNotify(remaining: remaining)
        } else {
            openAIBudgetValue.attributedStringValue = budgetValueAttr(remaining: nil, budget: budget, low: false, ps: ps)
            openAIBudgetValue.toolTip = nil
            openAIBudgetBar.percent = 0
            openAIBudgetBar.labelText = openAIUsageLoading ? "查询中…" : "—"
        }
    }

    private func openAIStateText(hasKey: Bool) -> String {
        if openAIUsageLoading { return openAIAdminKeyPresent == nil ? "读取密钥…" : "查询中…" }
        if openAIAdminKeyPresent == nil { return "读取密钥…" }
        if !hasKey { return "未配置" }
        if openAIUsageError != nil { return "查询失败" }
        if let usage = openAIUsage {
            if usage.usesUsageEstimate { return "估算·\(relativeStamp(usage.fetchedAt))" }
            if (usage.officialCostsUSD ?? 0) == 0, usage.usageEstimateUSD == nil,
               !usage.unpricedModels.isEmpty { return "模型未计价" }
            if usage.officialCostsUSD != nil { return relativeStamp(usage.fetchedAt) }
        }
        return "等待查询"
    }

    private func openAIUsageTooltip(_ usage: OpenAICycleUsage) -> String {
        let costs = usage.officialCostsUSD.map(formatUSD) ?? "接口不可用"
        let estimate = usage.usageEstimateUSD.map(formatUSD) ?? "无法估算"
        var lines = [
            "账期起点：\(openAICurrentCycleKey)",
            "官方 Costs API（已结算）：\(costs)",
            "官方 Usage 实时估算：\(estimate)",
            "合并有效花费（已结算 + 今日实时）：\(formatUSD(usage.effectiveTotalUSD))"
        ]
        if !usage.fallbackPricedModels.isEmpty {
            lines.append("按同系列单价兜底估算：\(usage.fallbackPricedModels.joined(separator: "、"))（次日结算后自动校准）")
        }
        if !usage.unpricedModels.isEmpty {
            lines.append("未计价模型/用量：\(usage.unpricedModels.joined(separator: "、"))")
        }
        lines.append("口径：按 UTC 日桶取 Costs 与 Usage 估算的较大值；基准日只扣快照后新增部分，次日结算不重复扣费，并统一预扣 $1.00 安全缓冲防超额。")
        lines.append("估算支持公开文本模型单价与同系列新版本兜底；实际账单可能不同。")
        return lines.joined(separator: "\n")
    }

    func formatUSD(_ amount: Double) -> String {
        String(format: "$%.2f", amount)
    }

    func showOpenAIMessage(_ title: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    // MARK: 低额度与低余额提醒

    private func checkOpenAIBalanceNotify(remaining: Double) {
        guard openAIBalanceNotifyEnabled,
              remaining <= openAIBalanceNotifyThreshold else { return }
        let cycleKey = openAICurrentCycleKey
        guard UserDefaults.standard.string(forKey: "openAIBalanceNotifiedCycle") != cycleKey else { return }
        UserDefaults.standard.set(cycleKey, forKey: "openAIBalanceNotifiedCycle")

        let c = UNMutableNotificationContent()
        c.title = "OpenAI API 余量不足"
        c.body = "预计余量 \(formatUSD(remaining))，已低于 \(formatUSD(openAIBalanceNotifyThreshold))（本账期仅提醒这一次）"
        UNUserNotificationCenter.current()
            .add(UNNotificationRequest(identifier: Self.openAIBalanceNotifyID, content: c, trigger: nil),
                 withCompletionHandler: nil)
    }

    private func checkAndNotify(_ q: Quota) {
        guard notifyEnabled else { return }
        notifyIfNeeded(q.primary, key: "primary")
        notifyIfNeeded(q.secondary, key: "secondary")
    }

    private func notifyIfNeeded(_ w: WindowLimit?, key: String) {
        guard let w else { return }
        guard w.remainingPercent <= notifyThreshold, notifiedResetAt[key] != w.resetsAt else { return }
        notifiedResetAt[key] = w.resetsAt

        let c = UNMutableNotificationContent()
        c.title = "Codex 额度不足"
        c.body = "\(windowLabel(w))仅剩 \(pct(w.remainingPercent))，\(countdown(w.resetsAt))后重置"
        UNUserNotificationCenter.current()
            .add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil),
                 withCompletionHandler: nil)
    }

    @objc func openNotificationSettings() {
        let deep = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!
        if NSWorkspace.shared.open(deep) { return }
        let app = URL(fileURLWithPath: "/System/Applications/System Settings.app")
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: app, configuration: cfg, completionHandler: nil)
    }

    // MARK: 外部应用联动

    @objc private func openCodexApp() {
        let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex")
            ?? URL(fileURLWithPath: "/Applications/ChatGPT.app")
        guard FileManager.default.fileExists(atPath: app.path) else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: app, configuration: cfg, completionHandler: nil)
    }

    @objc private func quitApp() { NSApp.terminate(nil) }

    // MARK: Codex 数据加载与绘制

    private func reload() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let q = loadQuota()
            let subscriptionEnd = codexSubEnd()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let q, self.quota.map({ q.capturedAt >= $0.capturedAt }) ?? true {
                    self.quota = q
                    self.checkAndNotify(q)
                }
                self.subEnd = subscriptionEnd
                self.paintStatus()
                self.paintMenu()
            }
        }
    }

    private func refreshCodexQuota(force: Bool = false) {
        guard !codexQuotaRequestRunning else { return }
        if !force, let lastAttempt = codexQuotaRequestAttemptAt,
           Date().timeIntervalSince(lastAttempt) < 5 * 60 { return }
        codexQuotaRequestRunning = true
        codexQuotaRequestAttemptAt = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result: Result<Quota, Error>
            do { result = .success(try CodexAppServerClient.fetch()) }
            catch { result = .failure(error) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.codexQuotaRequestRunning = false
                switch result {
                case .success(let freshQuota):
                    self.quota = freshQuota
                    self.codexQuotaRefreshError = nil
                    self.subEnd = codexSubEnd()
                    self.checkAndNotify(freshQuota)
                case .failure(let error):
                    self.codexQuotaRefreshError = error.localizedDescription
                }
                self.paintStatus()
                self.paintMenu()
            }
        }
    }

    private func applyStatusTitle(_ text: String, toolTip: String? = nil) {
        let title = " " + text
        let attr = NSAttributedString(string: title, attributes: [
            .font: NSFont.menuBarFont(ofSize: 0),
            .foregroundColor: menubarIsDark ? NSColor.white : NSColor.black
        ])
        statusItem.button?.attributedTitle = attr
        statusItem.button?.toolTip = toolTip

        let iconW = statusItem.button?.image?.size.width ?? 0
        let iconGap: CGFloat = iconW > 0 ? 4 : 0
        let font = NSFont.menuBarFont(ofSize: 0)
        let textW = (title as NSString).size(withAttributes: [.font: font]).width
        statusItem.length = iconW + iconGap + textW + 4
    }

    func makeComposedStatusImage(remain: Double, balanceText: String?,
                                 showLogo: Bool, showRing: Bool,
                                 showPercent: Bool, showBalance: Bool) -> NSImage {
        let h: CGFloat = 22
        let lineW: CGFloat = 2.2
        let r: CGFloat = 7.4
        let cy: CGFloat = 11
        let dark = menubarIsDark
        let textColor = dark ? NSColor.white : NSColor.black
        let trackColor = dark ? NSColor.white.withAlphaComponent(0.35) : NSColor.black.withAlphaComponent(0.30)
        let ringColor = barColor(forRemain: remain, dark: dark)
        let balFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let gap: CGFloat = 5

        var segs: [(w: CGFloat, draw: (CGFloat) -> Void)] = []

        if showLogo, let logo0 = loadStatusIcon(pointSize: 16)?.copy() as? NSImage {
            let logo = logo0
            logo.isTemplate = false
            logo.lockFocus()
            textColor.set()
            NSRect(x: 0, y: 0, width: 16, height: 16).fill(using: .sourceAtop)
            logo.unlockFocus()
            segs.append((16, { x in logo.draw(in: NSRect(x: x, y: cy - 8, width: 16, height: 16)) }))
        }

        if showRing {
            let pad: CGFloat = lineW / 2 + 1
            segs.append((r * 2 + pad * 2 + 1, { x in
                let cx = x + r + pad
                let track = NSBezierPath(ovalIn: NSRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
                track.lineWidth = lineW
                trackColor.setStroke()
                track.stroke()

                let prog = NSBezierPath()
                prog.appendArc(withCenter: NSPoint(x: cx, y: cy), radius: r,
                               startAngle: 90, endAngle: 90 + 360 * CGFloat(remain) / 100, clockwise: false)
                prog.lineWidth = lineW
                prog.lineCapStyle = .round
                ringColor.setStroke()
                prog.stroke()

                let digits = "\(Int(remain.rounded()))"
                let nf = NSFont.boldSystemFont(ofSize: digits.count >= 3 ? 7.0 : 8.0)
                let ns = (digits as NSString).size(withAttributes: [.font: nf])
                (digits as NSString).draw(at: NSPoint(x: cx - ns.width / 2, y: cy - ns.height / 2 + 0.5),
                                          withAttributes: [.font: nf, .foregroundColor: textColor])
            }))
        }

        if showPercent {
            let t = "\(Int(remain.rounded()))%"
            let sz = (t as NSString).size(withAttributes: [.font: balFont])
            segs.append((sz.width + 3, { x in
                (t as NSString).draw(at: NSPoint(x: x, y: 4.5),
                                     withAttributes: [.font: balFont, .foregroundColor: textColor])
            }))
        }

        if showBalance, let balanceText {
            let sz = (balanceText as NSString).size(withAttributes: [.font: balFont])
            segs.append((sz.width + 2, { x in
                (balanceText as NSString).draw(at: NSPoint(x: x, y: 4.5),
                                               withAttributes: [.font: balFont, .foregroundColor: textColor])
            }))
        }

        let w = max(1, segs.reduce(0) { $0 + $1.w } + CGFloat(max(0, segs.count - 1)) * gap)
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                   pixelsWide: Int(w * scale), pixelsHigh: Int(h * scale),
                                   bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: w, height: h)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        var x: CGFloat = 0
        for (i, s) in segs.enumerated() {
            s.draw(x)
            x += s.w + (i < segs.count - 1 ? gap : 0)
        }
        NSGraphicsContext.restoreGraphicsState()

        let img = NSImage(size: NSSize(width: w, height: h))
        img.addRepresentation(rep)
        return img
    }

    func paintStatus() {
        guard !deferMenuUpdateWhileOpen() else { return }

        if let f = flashText {
            statusItem.button?.image = tintedStatusIcon(menubarIsDark ? .white : .black)
            applyStatusTitle(f)
            return
        }

        guard let q = quota, let p = q.primary else {
            statusItem.button?.image = tintedStatusIcon(menubarIsDark ? .white : .black)
            applyStatusTitle("—")
            return
        }

        var tip = "Codex 剩余额度：\(windowName(minutes: p.windowMinutes)) \(pct(p.remainingPercent))"
        var balanceText: String?

        if let budget = openAIMonthlyBudget, let usage = openAIUsage {
            let apiRemaining = openAIEstimatedRemaining(budget: budget, usage: usage)
            balanceText = formatUSD(apiRemaining)
            let sourceLabel = usage.usesUsageEstimate
                ? "Usage 估算"
                : (usage.includesLiveUsageSupplement ? "Costs + 今日实时" : "Costs API")
            tip += "\nAPI 预计余量：\(formatUSD(apiRemaining))（\(sourceLabel)，已预扣 $1 缓冲）"
        }

        tip += "\n主窗口倒计时：\(countdownCompact(p.resetsAt))"
        if let s = q.secondary {
            tip += "，\(windowName(minutes: s.windowMinutes)) \(pct(s.remainingPercent))"
            tip += "\n次窗口倒计时：\(countdownCompact(s.resetsAt))"
        }
        tip += "\n点击查看额度"

        if let end = subEnd {
            let manualOverride = UserDefaults.standard.object(forKey: "codexSubscriptionExpiryOverride") as? Date
            let subscriptionStatus = subLeftText(end, quota: q)
            if manualOverride == end {
                tip += "\n订阅至 \(dateOnly(end))（按你的要求手动顺延一个月）"
            } else if subscriptionStatus == "待凭证刷新" {
                tip += "\n订阅到期信息待凭证刷新（本地凭证记录：\(dateOnly(end))）"
            } else {
                tip += "\n订阅至 \(dateOnly(end))（\(subscriptionStatus)）"
            }
        }

        if isStale(q) {
            let age = -q.capturedAt.timeIntervalSinceNow
            let mins = Int(age / 60)
            let durText = mins < 60 ? "\(mins) 分钟" : "\(mins / 60) 小时"
            tip += "\n数据已 \(durText)未更新（Codex 可能未运行），显示的是上次读数"
        }

        if let error = codexQuotaRefreshError {
            tip += "\n实时额度刷新失败：\(error)；当前显示本地最后快照"
        }

        let showLogo = UserDefaults.standard.bool(forKey: "statusShowLogo")
        let showRing = UserDefaults.standard.bool(forKey: "statusShowRing")
        let showPercent = UserDefaults.standard.bool(forKey: "statusShowPercent")
        let showBalance = UserDefaults.standard.bool(forKey: "statusShowBalance")

        if !showLogo && !showRing && !showPercent && !showBalance {
            statusItem.button?.image = loadStatusIcon()
            applyStatusTitle(statusText(for: q), toolTip: tip)
            return
        }

        let img = makeComposedStatusImage(remain: p.remainingPercent,
                                          balanceText: balanceText,
                                          showLogo: showLogo, showRing: showRing,
                                          showPercent: showPercent, showBalance: showBalance)
        statusItem.button?.image = img
        statusItem.button?.title = ""
        statusItem.button?.toolTip = tip
        statusItem.length = img.size.width + 4
    }

    private var menubarIsDark: Bool {
        statusItem.button?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    private func tintedStatusIcon(_ color: NSColor) -> NSImage? {
        guard let base = loadStatusIcon(pointSize: 18)?.copy() as? NSImage else { return nil }
        base.isTemplate = false
        base.lockFocus()
        color.set()
        NSRect(x: 0, y: 0, width: base.size.width, height: base.size.height).fill(using: .sourceAtop)
        base.unlockFocus()
        return base
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        if keyPath == "effectiveAppearance", object as? NSButton == statusItem.button {
            let dark = menubarIsDark
            guard dark != lastMenubarDark else { return }
            lastMenubarDark = dark
            paintStatus()
        } else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
        }
    }

    private func paintMenu() {
        guard !deferMenuUpdateWhileOpen() else { return }

        guard let q = quota else {
            planBadge?.stringValue = "—"
            pLabel?.stringValue = "额度"
            pValue.stringValue = "—"
            pBar?.percent = 0
            pRowItem?.isHidden = false
            pBarItem?.isHidden = false
            sRowItem?.isHidden = true
            sBarItem?.isHidden = true
            if let end = subEnd {
                let ps = NSMutableParagraphStyle()
                ps.alignment = .right
                subValue.attributedStringValue = subValueAttr(end, quota: nil, ps: ps)
                subItem?.isHidden = false
            } else {
                subItem?.isHidden = true
            }
            paintOpenAIUsage()
            return
        }

        accountField?.stringValue = codexAccountName() ?? "Codex 额度"
        let ps = NSMutableParagraphStyle()
        ps.alignment = .right
        planBadge.attributedStringValue = NSAttributedString(
            string: "\(relativeStamp(q.capturedAt)) · \((q.planType ?? "—").uppercased())",
            attributes: [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: ps
            ])
        planBadge.toolTip = nil

        let forceDual = planShowsDualWindows(q.planType)
        let hasP = isValidWindow(q.primary) || forceDual
        let hasS = isValidWindow(q.secondary) || forceDual
        pRowItem?.isHidden = !hasP
        pBarItem?.isHidden = !hasP
        sRowItem?.isHidden = !hasS
        sBarItem?.isHidden = !hasS

        if hasP, let p = q.primary {
            let r = p.remainingPercent
            pLabel?.stringValue = windowName(minutes: p.windowMinutes)
            pValue.stringValue = dateTime(Date(timeIntervalSince1970: p.resetsAt))
            pRowItem?.toolTip = "主窗口 · 重置于 " + dateTime(Date(timeIntervalSince1970: p.resetsAt))
            pBar?.percent = r
            pBar?.color = barColor(forRemain: r)
            pBar?.labelText = pct(r)
        }

        if hasS {
            if let s = q.secondary {
                let r = s.remainingPercent
                sLabel?.stringValue = windowName(minutes: s.windowMinutes)
                sValue.stringValue = dateTime(Date(timeIntervalSince1970: s.resetsAt))
                sRowItem?.toolTip = "次窗口 · 重置于 " + dateTime(Date(timeIntervalSince1970: s.resetsAt))
                sBar?.percent = r
                sBar?.color = barColor(forRemain: r)
                sBar?.labelText = pct(r)
            } else {
                sLabel?.stringValue = "次窗口"
                sValue.stringValue = "读取中…"
                sBar?.percent = 0
                sBar?.labelText = "—"
            }
        }

        if let end = subEnd {
            let ps = NSMutableParagraphStyle()
            ps.alignment = .right
            subValue.attributedStringValue = subValueAttr(end, quota: q, ps: ps)
            subItem?.isHidden = false
        } else {
            subItem?.isHidden = true
        }

        paintOpenAIUsage()
    }

    // MARK: 通知与菜单代理

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.notification.request.identifier == Self.openAIBalanceNotifyID {
            NSWorkspace.shared.open(URL(string: "https://platform.openai.com/settings/organization/billing")!)
        } else {
            openCodexApp()
        }
        completionHandler()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    private func deferMenuUpdateWhileOpen() -> Bool {
        guard menuOpen else { return false }
        menuNeedsRefresh = true
        return true
    }

    func menuWillOpen(_ m: NSMenu) {
        menuOpen = true
        refreshOpenAIUsageIfNeeded(force: false, minInterval: 60)
    }

    func menuDidClose(_ m: NSMenu) {
        menuOpen = false
        guard menuNeedsRefresh else { return }
        menuNeedsRefresh = false
        paintStatus()
        paintMenu()
    }
}

// MARK: - CLI 自检与主入口

let args = CommandLine.arguments

if args.contains("--openai-self-test") {
    let costsFixture = #"{"data":[{"start_time":1730419200,"end_time":1730505600,"results":[{"amount":{"value":1.25,"currency":"usd"}},{"amount":{"value":"2.50","currency":"usd"}}]}],"next_page":null}"#
    let usageFixture = #"{"data":[{"start_time":1730419200,"end_time":1730505600,"results":[{"model":"gpt-6-luna","service_tier":null,"batch":false,"input_tokens":1000,"input_uncached_tokens":500,"input_cached_tokens":400,"input_cache_write_tokens":100,"input_cache_write_30m_tokens":75,"input_cache_write_12h_tokens":25,"output_tokens":500,"input_audio_tokens":0,"output_audio_tokens":0,"input_image_tokens":0,"output_image_tokens":0}]}],"next_page":null}"#

    do {
        let costsPage = try OpenAIUsageClient.decodeCostsPage(Data(costsFixture.utf8))
        let usagePage = try OpenAIUsageClient.decodeUsagePage(Data(usageFixture.utf8))
        let estimate = OpenAIUsageClient.estimateUSD(for: usagePage.modelUsage)
        let dailyEstimate = OpenAIUsageClient.estimateDailyUSD(for: usagePage.dailyModelUsage)
        let costDeltaAfterSnapshot = OpenAIUsageClient.costDeltaSinceSnapshot(
            snapshotAt: TimeInterval(1730419200 + 3600),
            snapshotDayAmountUSD: 3.5,
            dailyAmountsUSD: [1730419200: 3.75, 1730505600: 1.25])

        let day1 = 1796256000
        let day2 = 1796342400
        let day3 = 1796428800
        let snapshotAt = TimeInterval(day2 + 8 * 3600)
        let usageAtSnapshot = OpenAICycleUsage(
            officialCostsUSD: 1.86,
            officialCostsByDayUSD: [day1: 1.86],
            usageEstimateUSD: 8.40,
            usageEstimateByDayUSD: [day1: 1.86, day2: 6.54],
            unpricedModels: [],
            fetchedAt: Date())
        let snapshotDayEffective = usageAtSnapshot.effectiveDailyCostsUSD[day2] ?? 0
        let usageLaterSameDay = OpenAICycleUsage(
            officialCostsUSD: 1.86,
            officialCostsByDayUSD: [day1: 1.86],
            usageEstimateUSD: 9.65,
            usageEstimateByDayUSD: [day1: 1.86, day2: 7.79],
            unpricedModels: [],
            fetchedAt: Date())
        let deltaSameDay = OpenAIUsageClient.costDeltaSinceSnapshot(
            snapshotAt: snapshotAt,
            snapshotDayAmountUSD: snapshotDayEffective,
            dailyAmountsUSD: usageLaterSameDay.effectiveDailyCostsUSD)
        let usageNextDaySettled = OpenAICycleUsage(
            officialCostsUSD: 9.65,
            officialCostsByDayUSD: [day1: 1.86, day2: 7.79],
            usageEstimateUSD: 11.65,
            usageEstimateByDayUSD: [day1: 1.86, day2: 7.79, day3: 2.00],
            unpricedModels: [],
            fetchedAt: Date())
        let deltaNextDay = OpenAIUsageClient.costDeltaSinceSnapshot(
            snapshotAt: snapshotAt,
            snapshotDayAmountUSD: snapshotDayEffective,
            dailyAmountsUSD: usageNextDaySettled.effectiveDailyCostsUSD)
        let usageHigherSettled = OpenAICycleUsage(
            officialCostsUSD: 10.06,
            officialCostsByDayUSD: [day1: 1.86, day2: 8.20],
            usageEstimateUSD: 9.65,
            usageEstimateByDayUSD: [day1: 1.86, day2: 7.79],
            unpricedModels: [],
            fetchedAt: Date())
        let deltaHigherSettled = OpenAIUsageClient.costDeltaSinceSnapshot(
            snapshotAt: snapshotAt,
            snapshotDayAmountUSD: snapshotDayEffective,
            dailyAmountsUSD: usageHigherSettled.effectiveDailyCostsUSD)

        let usage62Fixture = #"{"data":[{"start_time":1797292800,"end_time":1797379200,"results":[{"model":"gpt-6.2-sol","service_tier":"default","batch":false,"input_tokens":1991039,"input_uncached_tokens":7363,"input_cached_tokens":1919081,"input_cache_write_tokens":64595,"input_cache_write_30m_tokens":64595,"input_cache_write_12h_tokens":0,"output_tokens":16650,"input_audio_tokens":0,"output_audio_tokens":0,"input_image_tokens":0,"output_image_tokens":0}]}],"next_page":null}"#
        let usage62Page = try OpenAIUsageClient.decodeUsagePage(Data(usage62Fixture.utf8))
        let estimate62 = OpenAIUsageClient.estimateUSD(for: usage62Page.modelUsage)

        let usageFutureFixture = #"{"data":[{"start_time":1797292800,"end_time":1797379200,"results":[{"model":"gpt-6.3-sol-2027-01-01","service_tier":"priority","batch":false,"input_tokens":1000000,"input_uncached_tokens":1000000,"input_cached_tokens":0,"input_cache_write_tokens":0,"input_cache_write_30m_tokens":0,"input_cache_write_12h_tokens":0,"output_tokens":0,"input_audio_tokens":0,"output_audio_tokens":0,"input_image_tokens":0,"output_image_tokens":0}]}],"next_page":null}"#
        let usageFuturePage = try OpenAIUsageClient.decodeUsagePage(Data(usageFutureFixture.utf8))
        let estimateFuture = OpenAIUsageClient.estimateUSD(for: usageFuturePage.modelUsage)

        var testCalendar = Calendar(identifier: .gregorian)
        testCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let nov17 = testCalendar.date(from: DateComponents(year: 2026, month: 11, day: 17, hour: 12))!
        let nov19 = testCalendar.date(from: DateComponents(year: 2026, month: 11, day: 19, hour: 12))!
        let expectedOct18 = testCalendar.date(from: DateComponents(year: 2026, month: 10, day: 18))!
        let expectedNov18 = testCalendar.date(from: DateComponents(year: 2026, month: 11, day: 18))!
        let cycleBeforeStart = OpenAIUsageClient.billingCycleStart(for: nov17, timeZone: testCalendar.timeZone)
        let cycleAtStart = OpenAIUsageClient.billingCycleStart(for: expectedNov18, timeZone: testCalendar.timeZone)
        let cycleAfterStart = OpenAIUsageClient.billingCycleStart(for: nov19, timeZone: testCalendar.timeZone)

        guard cycleBeforeStart == expectedOct18,
              cycleAtStart == expectedNov18,
              cycleAfterStart == expectedNov18,
              abs(costsPage.amountUSD - 3.75) < 0.000001,
              costsPage.nextPage == nil,
              abs((costsPage.dailyAmountsUSD[1730419200] ?? 0) - 3.75) < 0.000001,
              abs((dailyEstimate[1730419200] ?? 0) - 0.000319625) < 0.000000001,
              abs(costDeltaAfterSnapshot - 1.5) < 0.000001,
              abs(snapshotDayEffective - 6.54) < 0.000001,
              abs(deltaSameDay - 1.25) < 0.000001,
              abs(deltaNextDay - 3.25) < 0.000001,
              abs(deltaHigherSettled - 1.66) < 0.000001,
              abs(AppDelegate.openAIBalanceSafetyBufferUSD - 1.0) < 0.000001,
              let estimateUSD = estimate.amountUSD,
              abs(estimateUSD - 0.000319625) < 0.000000001,
              estimate.unpricedModels.isEmpty,
              let estimate62USD = estimate62.amountUSD,
              abs(estimate62USD - 0.5346216) < 0.000001,
              estimate62.unpricedModels.isEmpty,
              estimate62.fallbackPricedModels.isEmpty,
              let estimateFutureUSD = estimateFuture.amountUSD,
              abs(estimateFutureUSD - 4.0) < 0.000001,
              estimateFuture.fallbackPricedModels == ["gpt-6.3-sol-2027-01-01"] else {
            fputs("OpenAI Costs/Usage estimate self-test failed\n", stderr)
            exit(1)
        }

        print("OpenAI Costs parser: PASS (USD 3.75; daily buckets preserved)")
        print("Billing cycle start: PASS (18th-to-18th boundaries)")
        print("Costs snapshot-day delta: PASS (only post-snapshot bucket increases charged)")
        print("Merged live Usage + settled Costs delta: PASS (same-day 1.25, next-day 3.25, higher-settled 1.66)")
        print("OpenAI Usage rate estimate: PASS (gpt-6-luna 0.000319625; gpt-6.2-sol 0.534622; future fallback 4.00; safety buffer $1.00)")
    } catch {
        fputs("OpenAI Costs/Usage estimate self-test failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
    exit(0)
}

if args.contains("--openai-live-probe") {
    guard let apiKey = OpenAIAdminKeychain.read(), !apiKey.isEmpty else {
        fputs("OpenAI Admin API Key 未配置\n", stderr)
        exit(2)
    }
    let done = DispatchSemaphore(value: 0)
    var fetched: Result<OpenAICycleUsage, Error>?
    OpenAIUsageClient.fetchBillingCycleToDate(apiKey: apiKey) { result in
        fetched = result
        done.signal()
    }
    guard done.wait(timeout: .now() + 120) == .success, let result = fetched else {
        fputs("OpenAI 查询超时\n", stderr)
        exit(3)
    }
    switch result {
    case .success(let usage):
        let cycleFormatter = DateFormatter()
        cycleFormatter.calendar = Calendar(identifier: .gregorian)
        cycleFormatter.locale = Locale(identifier: "en_US_POSIX")
        cycleFormatter.timeZone = .current
        cycleFormatter.dateFormat = "yyyy-MM-dd"
        let cycleStart = OpenAIUsageClient.billingCycleStart(for: Date())
        print("账期起点：\(cycleFormatter.string(from: cycleStart))")
        print("Official Costs (账期累计): \(usage.officialCostsUSD.map { String(format: "$%.2f", $0) } ?? "不可用")")
        print("Usage 令牌估算: \(usage.usageEstimateUSD.map { String(format: "$%.2f", $0) } ?? "无法估算")")
        print("合并有效花费: \(String(format: "$%.2f", usage.effectiveTotalUSD))")
        let sourceLabel = usage.usesUsageEstimate
            ? "Usage 估算"
            : (usage.includesLiveUsageSupplement ? "Costs + 今日实时 Usage" : "Costs API")
        print("本地采用: \(sourceLabel)")
        if !usage.fallbackPricedModels.isEmpty {
            print("按同系列兜底计价: \(usage.fallbackPricedModels.joined(separator: "、"))")
        }
        if !usage.unpricedModels.isEmpty {
            print("未计价模型/用量: \(usage.unpricedModels.joined(separator: "、"))")
        }
        exit(0)
    case .failure(let error):
        fputs("OpenAI 查询失败: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

if args.contains("--codex-live-probe") {
    do {
        let q = try CodexAppServerClient.fetch()
        print("来源: Codex app-server 实时额度")
        print("套餐: \(q.planType ?? "—")")
        if let p = q.primary { print("主窗口: \(windowLabel(p))，剩余 \(pct(p.remainingPercent))，重置于 \(absolute(p.resetsAt))") }
        if let s = q.secondary { print("次窗口: \(windowLabel(s))，剩余 \(pct(s.remainingPercent))，重置于 \(absolute(s.resetsAt))") }
        print("数据时间: \(relativeStamp(q.capturedAt))")
    } catch {
        fputs("实时额度刷新失败：\(error.localizedDescription)\n", stderr)
        exit(1)
    }
    exit(0)
}

if args.contains("--probe") {
    if let q = loadQuota() {
        print("套餐: \(q.planType ?? "—")")
        if let p = q.primary {
            print("主窗口: \(windowLabel(p))  剩余 \(pct(p.remainingPercent))  \(countdown(p.resetsAt))后重置（\(absolute(p.resetsAt))）")
        }
        if let s = q.secondary {
            print("次窗口: \(windowLabel(s))  剩余 \(pct(s.remainingPercent))  重置于 \(absolute(s.resetsAt))")
        }
        print("数据时间: \(relativeStamp(q.capturedAt))\(isStale(q) ? "  （已过期，状态栏仍显示最后一次获取到的 " + statusText(for: q) + "）" : "")")
        print("状态栏文字: \(statusText(for: q))")
    } else {
        print("未找到额度数据（~/.codex/sessions 下无 token_count 事件）")
    }
    if let img = loadStatusIcon(pointSize: 18) {
        let reps = img.representations.map { "\($0.pixelsWide)x\($0.pixelsHigh)px" }.joined(separator: " + ")
        print("状态栏图标: 系统用量图标  \(Int(img.size.width))pt  模板=\(img.isTemplate)  reps=\(reps)")
    } else {
        print("状态栏图标: 缺失（系统用量图标 未找到）")
    }
    if let (w, h, buf) = iconBitmap() {
        var filled = 0
        for i in 0..<(w * h) where buf[i * 4 + 3] > 128 { filled += 1 }
        print(String(format: "图标: 渲染 %dx%d，不透明像素占比 %.1f%%", w, h, Double(filled) / Double(w * h) * 100))
    } else {
        print("图标: 渲染失败（系统用量图标 缺失）")
    }
    if args.contains("--icon-art"), let (w, h, buf) = iconBitmap() {
        let n = 36
        print("图标预览（\(w)x\(h) 降采样到 \(n)x\(n)，alpha>128 为实心）:")
        var y = n - 1
        while y >= 0 {
            var line = ""
            for x in 0..<n {
                let sx = x * w / n, sy = y * h / n
                line += buf[(sy * w + sx) * 4 + 3] > 128 ? "██" : "··"
            }
            print(line)
            y -= 1
        }
    }
    exit(0)
}

if args.contains("--notify-status") {
    UNUserNotificationCenter.current().getNotificationSettings { s in
        let map: [Int: String] = [0: "未决定(notDetermined)", 1: "已拒绝(denied)", 2: "已授权(authorized)", 3: "临时(provisional)"]
        print("通知授权状态: \(map[s.authorizationStatus.rawValue] ?? String(s.authorizationStatus.rawValue))")
        print("alert=\(s.alertSetting.rawValue)  badge=\(s.badgeSetting.rawValue)  sound=\(s.soundSetting.rawValue)")
        if s.authorizationStatus == .denied {
            print("→ 已在「系统设置 → 通知 → Codex 额度」中开启；被拒后 app 无法再弹窗请求。")
        } else if s.authorizationStatus == .notDetermined {
            print("→ 下次启动 app 时会弹窗请求授权，点「允许」即可。")
        }
        exit(0)
    }
    RunLoop.main.run()
    exit(0)
}

if args.contains("--notify-test") {
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, err in
        guard granted else {
            print("通知未授权：\(err?.localizedDescription ?? "用户拒绝或系统限制")")
            exit(1)
        }
        let c = UNMutableNotificationContent()
        c.title = "Codex 额度"
        c.body = "测试通知：链路正常"
        UNUserNotificationCenter.current()
            .add(UNNotificationRequest(identifier: "test", content: c, trigger: nil)) { e in
                print(e == nil ? "通知已发出" : "通知失败：\(e!.localizedDescription)")
                exit(e == nil ? 0 : 1)
            }
    }
    RunLoop.main.run()
    exit(0)
}

if args.contains("--make-icns") {
    let fm = FileManager.default
    let src = Bundle.main.url(forResource: "quota", withExtension: "svg")?.path
        ?? URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("assets/quota.svg").path
    let iconset = fm.temporaryDirectory.appendingPathComponent("CodexQuota-\(UUID().uuidString).iconset").path
    defer { try? fm.removeItem(atPath: iconset) }
    try? fm.createDirectory(atPath: iconset, withIntermediateDirectories: true)

    let specs: [(String, CGFloat)] = [
        ("icon_16x16", 16), ("icon_16x16@2x", 32),
        ("icon_32x32", 32), ("icon_32x32@2x", 64),
        ("icon_128x128", 128), ("icon_128x128@2x", 256),
        ("icon_256x256", 256), ("icon_256x256@2x", 512),
        ("icon_512x512", 512), ("icon_512x512@2x", 1024)
    ]
    var ok = true
    for (name, px) in specs {
        guard let img = renderSVGFile(src, size: px),
              savePNG(img, path: "\(iconset)/\(name).png") else { ok = false; break }
    }
    guard ok else { print("生成图标失败：SVG 渲染错误"); exit(1) }

    let res = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/CodexQuota.app/Contents/Resources")
    try? fm.createDirectory(at: res, withIntermediateDirectories: true)
    let icns = res.appendingPathComponent("AppIcon.icns").path
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    p.arguments = ["-c", "icns", "-o", icns, iconset]
    try? p.run()
    p.waitUntilExit()
    print(p.terminationStatus == 0 ? "桌面图标已生成：\(icns)" : "iconutil 失败")
    exit(p.terminationStatus == 0 ? 0 : 1)
}

// 单实例保护
if let bid = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: bid)
       .contains(where: { $0.processIdentifier != getpid() }) {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
