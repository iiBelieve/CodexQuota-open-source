import AppKit
import Foundation

// MARK: - 偏好设置窗口（状态栏 / 提醒 / API 用量）

extension AppDelegate {
    @objc func openSettings() {
        if settingsWindow == nil { buildSettingsWindow() }
        guard let win = settingsWindow else { return }
        loadSettingsValues()
        refreshSettingsPreview()
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func buildSettingsWindow() {
        let W: CGFloat = 640, H: CGFloat = 430
        let sidebarW: CGFloat = 150

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: W, height: H),
                           styleMask: [.titled, .closable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.title = "偏好设置"
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.level = .floating
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let c = win.contentView!

        // 左侧边栏导航
        let sidebar = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: sidebarW, height: c.bounds.height))
        sidebar.material = .sidebar
        sidebar.blendingMode = .behindWindow
        sidebar.state = .active
        sidebar.autoresizingMask = [.height]
        c.addSubview(sidebar)

        settingsSidebarButtons = []
        let titles = ["状态栏", "提醒", "API 用量"]
        for (i, t) in titles.enumerated() {
            let b = NSButton(title: t, target: self, action: #selector(sidebarSelect(_:)))
            b.isBordered = false
            b.tag = i
            b.wantsLayer = true
            b.layer?.cornerRadius = 6
            b.alignment = .left
            b.contentTintColor = nil
            b.font = .systemFont(ofSize: 13)
            b.frame = NSRect(x: 12, y: c.bounds.height - 42 - CGFloat(i) * 40,
                             width: sidebarW - 24, height: 30)
            let p = NSMutableParagraphStyle()
            p.alignment = .left
            p.firstLineHeadIndent = 12
            b.attributedTitle = NSAttributedString(
                string: t,
                attributes: [.font: NSFont.systemFont(ofSize: 13),
                             .foregroundColor: NSColor.secondaryLabelColor,
                             .paragraphStyle: p])
            sidebar.addSubview(b)
            settingsSidebarButtons.append(b)
        }

        // 右侧垂直滚动内容区
        let contentW = W - sidebarW
        let pageFrame = NSRect(x: 0, y: 0, width: contentW, height: 560)
        let pages = buildSettingsPages(frame: pageFrame)

        let gap: CGFloat = 30
        let totalH = pages.reduce(0) { $0 + $1.frame.height } + gap * CGFloat(max(0, pages.count - 1))
        let container = SettingsFlippedView(frame: NSRect(x: 0, y: 0, width: contentW, height: totalH))

        var yTop: CGFloat = 0
        settingsSectionOffsets = []
        for p in pages {
            settingsSectionOffsets.append(yTop)
            p.frame.origin = NSPoint(x: 0, y: yTop)
            container.addSubview(p)
            yTop += p.frame.height + gap
        }

        let scroll = NSScrollView(frame: NSRect(x: sidebarW, y: 0, width: contentW, height: c.bounds.height))
        scroll.contentView = SettingsFlippedClipView(frame: scroll.bounds)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.autoresizingMask = [.width, .height]
        scroll.documentView = container
        c.addSubview(scroll)
        settingsPageViews = [scroll]

        selectSettingsPage(0)
        settingsWindow = win
    }

    func paintSidebarButton(_ b: NSButton, selected: Bool) {
        b.layer?.backgroundColor = selected
            ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.85).cgColor
            : NSColor.clear.cgColor
        let p = NSMutableParagraphStyle()
        p.alignment = .left
        p.firstLineHeadIndent = 12
        b.attributedTitle = NSAttributedString(
            string: b.title,
            attributes: [.font: NSFont.systemFont(ofSize: 13, weight: selected ? .medium : .regular),
                         .foregroundColor: selected ? NSColor.white : NSColor.secondaryLabelColor,
                         .paragraphStyle: p])
    }

    func selectSettingsPage(_ index: Int) {
        scrollToSection(index)
        for (n, b) in settingsSidebarButtons.enumerated() {
            paintSidebarButton(b, selected: n == index)
        }
    }

    func scrollToSection(_ index: Int) {
        guard let scroll = settingsPageViews.first as? NSScrollView else { return }
        let clip = scroll.contentView
        let offsetY = index < settingsSectionOffsets.count ? settingsSectionOffsets[index] : 0
        let maxY = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
        clip.bounds.origin = NSPoint(x: 0, y: min(offsetY, maxY))
        scroll.reflectScrolledClipView(clip)
    }

    @objc func sidebarSelect(_ sender: NSButton) {
        selectSettingsPage(sender.tag)
    }

    func buildSettingsPages(frame: NSRect) -> [NSView] {
        func page() -> NSView {
            let v = NSView(frame: frame)
            v.autoresizingMask = [.width, .height]
            return v
        }

        var views: [NSView] = []
        let rowLabelW: CGFloat = 210
        let ctrlW: CGFloat = 160

        // ── 状态栏
        let status = page()
        let statusTitle = NSTextField(labelWithString: "状态栏")
        statusTitle.frame = NSRect(x: 20, y: frame.height - 40, width: 300, height: 24)
        statusTitle.font = .boldSystemFont(ofSize: 16)
        status.addSubview(statusTitle)

        var y = frame.height - 78
        func statusRow(_ label: String, _ key: String) {
            let l = NSTextField(labelWithString: label)
            l.frame = NSRect(x: 20, y: y, width: rowLabelW, height: 17)
            l.font = .systemFont(ofSize: 13)
            status.addSubview(l)

            let sw = NSSwitch(frame: NSRect(x: frame.width - 64, y: y - 1, width: 44, height: 22))
            sw.identifier = NSUserInterfaceItemIdentifier(key)
            sw.state = UserDefaults.standard.bool(forKey: key) ? .on : .off
            sw.target = self
            sw.action = #selector(settingsSwitchChanged(_:))
            status.addSubview(sw)
            settingsSwitches[key] = sw
            y -= 34
        }

        let sec1 = NSTextField(labelWithString: "显示元素（自由组合，全关兜底显示百分比）")
        sec1.font = .systemFont(ofSize: 12)
        sec1.textColor = .secondaryLabelColor
        sec1.frame = NSRect(x: 20, y: y, width: 400, height: 15)
        status.addSubview(sec1)
        y -= 26

        statusRow("显示 logo", "statusShowLogo")
        statusRow("显示百分比文字", "statusShowPercent")
        statusRow("显示圆环进度（中心为百分比）", "statusShowRing")
        statusRow("显示 API 余额", "statusShowBalance")
        y -= 8

        let sepBox = NSBox(frame: NSRect(x: 20, y: y, width: status.frame.width - 40, height: 2))
        sepBox.boxType = .separator
        status.addSubview(sepBox)

        let statusTop = frame.height - 78
        let statusH = max(200, statusTop - (y - 14) + 24)
        let statusShift = (statusH - 24) - statusTop
        for sub in status.subviews { sub.frame.origin.y += statusShift }
        status.frame.size.height = statusH
        views.append(status)

        // ── 提醒
        let alert = page()
        let alertTitle = NSTextField(labelWithString: "提醒")
        alertTitle.frame = NSRect(x: 20, y: frame.height - 40, width: 300, height: 24)
        alertTitle.font = .boldSystemFont(ofSize: 16)
        alert.addSubview(alertTitle)

        y = frame.height - 78
        func groupTitle(_ t: String) {
            let l = NSTextField(labelWithString: t)
            l.frame = NSRect(x: 20, y: y, width: 320, height: 15)
            l.font = .boldSystemFont(ofSize: 12)
            l.textColor = .secondaryLabelColor
            alert.addSubview(l)
            y -= 34
        }

        func toggleRow(_ label: String, _ key: String) {
            let l = NSTextField(labelWithString: label)
            l.frame = NSRect(x: 20, y: y, width: 280, height: 17)
            l.font = .systemFont(ofSize: 13)
            alert.addSubview(l)

            let sw = NSSwitch(frame: NSRect(x: frame.width - 64, y: y - 1, width: 44, height: 22))
            sw.identifier = NSUserInterfaceItemIdentifier(key)
            sw.target = self
            sw.action = #selector(settingsSwitchChanged(_:))
            alert.addSubview(sw)
            settingsSwitches[key] = sw
            y -= 34
        }

        func thresholdRow(_ label: String, _ id: String) -> (label: NSTextField, field: NSTextField) {
            let l = NSTextField(labelWithString: label)
            l.frame = NSRect(x: 20, y: y, width: 280, height: 17)
            l.font = .systemFont(ofSize: 13)
            alert.addSubview(l)

            let f = NSTextField(frame: NSRect(x: frame.width - 190, y: y - 2, width: ctrlW, height: 22))
            f.identifier = NSUserInterfaceItemIdentifier(id)
            f.delegate = self
            alert.addSubview(f)
            y -= 40
            return (l, f)
        }

        groupTitle("Codex 套餐额度提醒")
        toggleRow("启用提醒（剩余 % 低于阈值时通知）", "notifyEnabled")
        let (nthL, nthF) = thresholdRow("提醒阈值（%，0-100）", "settingsNotifyThreshold")
        settingsNotifyThresholdField = nthF
        settingsNotifyThresholdLabel = nthL
        y -= 8

        let alertSep = NSBox(frame: NSRect(x: 20, y: y, width: frame.width - 40, height: 2))
        alertSep.boxType = .separator
        alert.addSubview(alertSep)
        y -= 26

        groupTitle("API 余量提醒")
        toggleRow("启用提醒（余量 $ 低于阈值时通知）", "apiBalanceEnabled")
        let (athL, athF) = thresholdRow("提醒阈值（USD）", "settingsAPIThreshold")
        settingsAPIThresholdField = athF
        settingsAPIThresholdLabel = athL
        y -= 10

        let notifyBtn = NSButton(title: "系统通知设置…", target: self, action: #selector(openNotificationSettings))
        notifyBtn.bezelStyle = .rounded
        notifyBtn.frame = NSRect(x: 20, y: y, width: 140, height: 26)
        alert.addSubview(notifyBtn)

        let alertTop = frame.height - 78
        let alertH = max(200, alertTop - (y - 16) + 26)
        let alertShift = (alertH - 24) - alertTop
        for sub in alert.subviews { sub.frame.origin.y += alertShift }
        alert.frame.size.height = alertH
        views.append(alert)

        // ── API 用量
        let api = page()
        let apiTitle = NSTextField(labelWithString: "API 用量")
        apiTitle.frame = NSRect(x: 20, y: frame.height - 40, width: 300, height: 24)
        apiTitle.font = .boldSystemFont(ofSize: 16)
        api.addSubview(apiTitle)

        y = frame.height - 78
        let keyLabel = NSTextField(labelWithString: "组织 Admin API Key")
        keyLabel.frame = NSRect(x: 20, y: y, width: 300, height: 17)
        keyLabel.font = .systemFont(ofSize: 13)
        api.addSubview(keyLabel)

        settingsAPIKeyField = NSSecureTextField(frame: NSRect(x: 20, y: y - 26, width: frame.width - 230, height: 22))
        settingsAPIKeyField?.placeholderString = openAIAdminKeyPresent == true ? "已保存（输入新 Key 可更换）" : "sk-admin-…"
        settingsAPIKeyField?.delegate = self
        api.addSubview(settingsAPIKeyField!)

        settingsAPIKeyStatusLabel = NSTextField(labelWithString: "")
        settingsAPIKeyStatusLabel?.frame = NSRect(x: 20, y: y - 51, width: frame.width - 40, height: 15)
        settingsAPIKeyStatusLabel?.font = .systemFont(ofSize: 11)
        settingsAPIKeyStatusLabel?.lineBreakMode = .byTruncatingTail
        api.addSubview(settingsAPIKeyStatusLabel!)
        refreshSettingsAPIKeyStatus()

        let saveKeyBtn = NSButton(title: "保存", target: self, action: #selector(saveAPIKeyFromSettings))
        saveKeyBtn.bezelStyle = .rounded
        saveKeyBtn.frame = NSRect(x: frame.width - 196, y: y - 26, width: 86, height: 22)
        api.addSubview(saveKeyBtn)

        let removeKeyBtn = NSButton(title: "移除", target: self, action: #selector(removeAPIKeyFromSettings))
        removeKeyBtn.bezelStyle = .rounded
        removeKeyBtn.frame = NSRect(x: frame.width - 104, y: y - 26, width: 84, height: 22)
        api.addSubview(removeKeyBtn)
        y -= 66

        func apiRow(_ label: String, _ id: String) -> NSTextField {
            let l = NSTextField(labelWithString: label)
            l.frame = NSRect(x: 20, y: y, width: 250, height: 17)
            l.font = .systemFont(ofSize: 13)
            api.addSubview(l)

            let f = NSTextField(frame: NSRect(x: frame.width - 190, y: y - 2, width: ctrlW, height: 22))
            f.identifier = NSUserInterfaceItemIdentifier(id)
            f.delegate = self
            api.addSubview(f)
            y -= 40
            return f
        }

        settingsBudgetField = apiRow("本周期预算总额（USD，留空不设）", "settingsBudget")
        settingsBalanceField = apiRow("当前余额基准（USD，平台显示的余量）", "settingsBalance")
        y -= 10

        let apiNote = NSTextField(wrappingLabelWithString: "余量按官方 Costs 与实时 Usage 合并 UTC 日桶扣减（同日取较大值）；基准日只计快照后增量以防迟报重扣，并统一预扣 $1.00 安全缓冲防超额。非实时预付余额。")
        apiNote.frame = NSRect(x: 20, y: y - 36, width: frame.width - 40, height: 36)
        apiNote.font = .systemFont(ofSize: 12)
        apiNote.textColor = .secondaryLabelColor
        api.addSubview(apiNote)
        y -= 72

        let refreshBtn2 = NSButton(title: "立即刷新 API 用量", target: self, action: #selector(refreshNow))
        refreshBtn2.bezelStyle = .rounded
        refreshBtn2.frame = NSRect(x: 20, y: y, width: 150, height: 26)
        api.addSubview(refreshBtn2)

        let apiTop = frame.height - 78
        let apiH = max(200, apiTop - (y - 14) + 26)
        let apiShift = (apiH - 24) - apiTop
        for sub in api.subviews { sub.frame.origin.y += apiShift }
        api.frame.size.height = apiH
        views.append(api)

        return views
    }

    func refreshSettingsAPIKeyStatus() {
        guard let label = settingsAPIKeyStatusLabel else { return }

        let hasDraft = !(settingsAPIKeyField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let message: String
        let color: NSColor

        if hasDraft {
            message = "已检测到输入，点击“保存”以更新 API Key。"
            color = .systemBlue
        } else if openAIAdminKeyPresent == nil {
            message = "正在检查已保存的 API Key…"
            color = .secondaryLabelColor
        } else if openAIAdminKeyPresent != true {
            message = "尚未保存 Admin API Key；粘贴后会显示为圆点。"
            color = .secondaryLabelColor
        } else if openAIUsageLoading {
            message = "已保存到本机 Keychain，正在验证 OpenAI API…"
            color = .systemBlue
        } else if openAIUsageError != nil {
            message = "Key 已保存，但用量查询失败；悬停“查询失败”可查看详情。"
            color = .systemRed
        } else if openAIUsage != nil {
            message = "使用已保存的 API Key。"
            color = .systemGreen
        } else {
            message = "已保存 Admin API Key；输入新 Key 可更换。"
            color = .systemGreen
        }

        label.stringValue = message
        label.textColor = color
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, field === settingsAPIKeyField else { return }
        refreshSettingsAPIKeyStatus()
    }

    func loadSettingsValues() {
        for (id, sw) in settingsSwitches {
            switch id {
            case "statusShowLogo", "statusShowPercent", "statusShowRing", "statusShowBalance":
                sw.state = UserDefaults.standard.bool(forKey: id) ? .on : .off
            case "notifyEnabled":
                sw.state = notifyEnabled ? .on : .off
                settingsNotifyThresholdLabel?.isHidden = !notifyEnabled
                settingsNotifyThresholdField?.isHidden = !notifyEnabled
            case "apiBalanceEnabled":
                sw.state = openAIBalanceNotifyEnabled ? .on : .off
                settingsAPIThresholdLabel?.isHidden = !openAIBalanceNotifyEnabled
                settingsAPIThresholdField?.isHidden = !openAIBalanceNotifyEnabled
            default:
                break
            }
        }

        settingsNotifyThresholdField?.stringValue = String(Int(notifyThreshold))
        settingsAPIThresholdField?.stringValue = String(format: "%.0f", openAIBalanceNotifyThreshold)
        settingsBudgetField?.stringValue = openAIMonthlyBudget.map { String(format: "%.2f", $0) } ?? ""

        if let baseline = UserDefaults.standard.dictionary(forKey: "openAIBalanceBaseline"),
           baseline["cycle"] as? String == openAICurrentCycleKey,
           let remaining = baseline["remainingUSD"] as? Double {
            settingsBalanceField?.stringValue = String(format: "%.2f", remaining)
        } else {
            settingsBalanceField?.stringValue = ""
        }

        settingsAPIKeyField?.placeholderString = openAIAdminKeyPresent == true ? "已保存（输入新 Key 可更换）" : "sk-admin-…"
        refreshSettingsAPIKeyStatus()
    }

    @objc func settingsSwitchChanged(_ sender: NSSwitch) {
        let on = sender.state == .on
        switch sender.identifier?.rawValue {
        case "statusShowLogo", "statusShowPercent", "statusShowRing", "statusShowBalance":
            if let key = sender.identifier?.rawValue {
                UserDefaults.standard.set(on, forKey: key)
            }
            paintStatus()
            refreshSettingsPreview()
        case "notifyEnabled":
            UserDefaults.standard.set(!on, forKey: "notifyDisabled")
            settingsNotifyThresholdLabel?.isHidden = !on
            settingsNotifyThresholdField?.isHidden = !on
        case "apiBalanceEnabled":
            UserDefaults.standard.set(!on, forKey: "openAIBalanceNotifyDisabled")
            settingsAPIThresholdLabel?.isHidden = !on
            settingsAPIThresholdField?.isHidden = !on
        default:
            break
        }
    }

    @objc func saveAPIKeyFromSettings() {
        guard let f = settingsAPIKeyField else { return }
        let key = f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, OpenAIAdminKeychain.save(key) else {
            if !key.isEmpty {
                showOpenAIMessage("无法保存 API Key", detail: "系统 Keychain 写入失败。请检查 Keychain 访问状态后重试。")
            }
            return
        }
        openAIAdminKeyPresent = true
        f.stringValue = ""
        f.placeholderString = "已保存（输入新 Key 可更换）"
        refreshOpenAIUsageIfNeeded(force: true)
    }

    @objc func removeAPIKeyFromSettings() {
        guard OpenAIAdminKeychain.delete() else {
            showOpenAIMessage("无法移除 API Key", detail: "系统 Keychain 删除失败。")
            return
        }
        openAIAdminKeyPresent = false
        settingsAPIKeyField?.stringValue = ""
        settingsAPIKeyField?.placeholderString = "sk-admin-…"
        refreshOpenAIUsageIfNeeded(force: true)
    }

    func saveOpenAIBalance(from field: NSTextField) {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let balance: Double?
        if text.isEmpty {
            balance = nil
        } else if let v = Double(text), v >= 0 {
            balance = v
        } else {
            showOpenAIMessage("当前余额格式无效", detail: "请填写大于或等于 0 的 USD 金额。")
            field.stringValue = ""
            return
        }

        guard let balance else {
            UserDefaults.standard.removeObject(forKey: "openAIBalanceBaseline")
            refreshOpenAIUsageIfNeeded(force: true)
            return
        }

        guard openAIMonthlyBudget != nil else {
            showOpenAIMessage("请填写预算总额", detail: "设置当前余额基准前，请先在上方填写本周期预算总额。")
            field.stringValue = ""
            return
        }

        let baseline = makeOpenAIBalanceBaseline(balance: balance, usage: openAIUsage)
        UserDefaults.standard.set(baseline, forKey: "openAIBalanceBaseline")

        openAIRequestGeneration += 1
        openAIUsageRequestRunning = false
        openAIUsageLoading = false
        openAIUsage = nil
        openAIUsageError = nil
        openAIUsageAttemptAt = nil
        refreshOpenAIUsageIfNeeded(force: true)
    }

    func refreshSettingsPreview() {
        guard let iv = settingsPreviewImageView else { return }
        let balanceText: String? = {
            if let budget = openAIMonthlyBudget, let usage = openAIUsage {
                return formatUSD(openAIEstimatedRemaining(budget: budget, usage: usage))
            }
            return nil
        }()
        let row1 = makeComposedStatusImage(remain: 100, balanceText: balanceText,
                                           showLogo: UserDefaults.standard.bool(forKey: "statusShowLogo"),
                                           showRing: UserDefaults.standard.bool(forKey: "statusShowRing"),
                                           showPercent: UserDefaults.standard.bool(forKey: "statusShowPercent"),
                                           showBalance: UserDefaults.standard.bool(forKey: "statusShowBalance"))
        let rings = [83.0, 55.0, 35.0, 16.0].map {
            makeComposedStatusImage(remain: $0, balanceText: nil,
                                    showLogo: false, showRing: true, showPercent: false, showBalance: false)
        }

        let zoom: CGFloat = 1.8
        let rowH = 22 * zoom
        let W: CGFloat = max(420, row1.size.width * zoom + CGFloat(rings.count) * 92)
        let H: CGFloat = rowH * 2 + 22
        let scale: CGFloat = 2
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                   pixelsWide: Int(W * scale), pixelsHigh: Int(H * scale),
                                   bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: W, height: H)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.translateBy(x: 0, y: H - rowH)
            ctx.scaleBy(x: zoom, y: zoom)
            row1.draw(in: NSRect(x: 0, y: 0, width: row1.size.width, height: row1.size.height))
            ctx.restoreGState()

            var x: CGFloat = 0
            for r in rings {
                ctx.saveGState()
                ctx.translateBy(x: x, y: 8)
                ctx.scaleBy(x: zoom, y: zoom)
                r.draw(in: NSRect(x: 0, y: 0, width: r.size.width, height: r.size.height))
                ctx.restoreGState()
                x += r.size.width * zoom + 34
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        let img = NSImage(size: NSSize(width: W, height: H))
        img.addRepresentation(rep)
        iv.image = img
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let f = obj.object as? NSTextField, let id = f.identifier?.rawValue else { return }
        let text = f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        switch id {
        case "settingsNotifyThreshold":
            if let v = Double(text), v > 0, v <= 100 {
                UserDefaults.standard.set(v, forKey: "notifyThreshold")
            } else if !text.isEmpty {
                showOpenAIMessage("阈值格式无效", detail: "请填写 0-100 之间的百分比数值。")
            }
            f.stringValue = String(Int(notifyThreshold))
        case "settingsAPIThreshold":
            if let v = Double(text), v > 0 {
                UserDefaults.standard.set(v, forKey: "openAIBalanceNotifyThresholdUSD")
            } else if !text.isEmpty {
                showOpenAIMessage("阈值格式无效", detail: "请填写大于 0 的 USD 金额。")
            }
            f.stringValue = String(format: "%.0f", openAIBalanceNotifyThreshold)
        case "settingsBudget":
            if text.isEmpty {
                UserDefaults.standard.removeObject(forKey: "openAIMonthlyBudgetUSD")
            } else if let v = Double(text), v > 0 {
                UserDefaults.standard.set(v, forKey: "openAIMonthlyBudgetUSD")
            } else {
                showOpenAIMessage("预算格式无效", detail: "请填写大于 0 的 USD 金额；不需要请留空。")
                f.stringValue = openAIMonthlyBudget.map { String(format: "%.2f", $0) } ?? ""
            }
            refreshOpenAIUsageIfNeeded(force: true)
        case "settingsBalance":
            saveOpenAIBalance(from: f)
        default:
            break
        }
    }
}
