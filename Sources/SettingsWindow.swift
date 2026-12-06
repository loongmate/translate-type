import AppKit
@MainActor
final class SettingsWindow: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    static let shared = SettingsWindow()
    private var window: NSWindow!
    private let endpoint = NSTextField()
    private let model = NSTextField()
    private let key = NSSecureTextField()
    private let instruction = NSTextView()
    private let status = NSTextField(wrappingLabelWithString:"")
    private let inputStatus = NSTextField(wrappingLabelWithString:"")
    private let addButton = NSButton()
    private let pinyinMode = NSPopUpButton()
    private let contextAwareness = NSButton(checkboxWithTitle:"连续输入时感知上下文",target:nil,action:nil)
    private let typoCorrection = NSButton(checkboxWithTitle:"纠错实验",target:nil,action:nil)
    private let personalRanking = NSButton(checkboxWithTitle:"根据选词调整排序（实验）",target:nil,action:nil)
    private let doublePinyin = NSPopUpButton()
    private let editorShortcut = ShortcutRecorder()
    private let pinyinExample = NSTextField(wrappingLabelWithString:"")
    private let tabs = NSTabView()
    private let candidateActionPicker = NSPopUpButton()
    private let candidatePrompt = NSTextView()
    private var actionEditor: AIActionWindow?
    private var isEnablingInput = false
    private var loadedEndpoint = ""
    private var testTask: Task<Void,Never>?
    private var testButton: NSButton!
    private var keyTask: Task<Void,Never>?
    private var keyRevision = 0
    private var keyLoadPending = false
    private var keyLoadFailed = false
    private var saveTask: Task<Void,Never>?
    private var saveButton: NSButton!
    private let keyStore: APIKeyStore
    init(keyStore:APIKeyStore = .shared) { self.keyStore = keyStore; super.init() }
    func show() {
        if window == nil {
            build()
            let config = ConfigurationStore.shared.model
            endpoint.stringValue = config.endpoint; model.stringValue = config.model; instruction.string = config.instruction
            loadedEndpoint = config.endpoint
            status.stringValue = "留空使用默认指令。预设或修改指令不会调用模型。"
            loadKey(endpoint:config.endpoint)
        }
        updatePinyinControls()
        updateCandidateActions()
        updateInputStatus()
        editorShortcut.refresh()
        NSApp.setActivationPolicy(.regular)
        NSApp.unhide(nil)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps:true)
    }
    private func loadKey(endpoint:String) {
        keyRevision += 1; let token = keyRevision
        keyTask?.cancel(); keyLoadPending = true; keyLoadFailed = false
        keyTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let value = try await self.keyStore.read(endpoint:endpoint)
                guard !Task.isCancelled, self.keyRevision == token else { return }
                self.key.stringValue = value
            } catch {
                guard !Task.isCancelled, self.keyRevision == token else { return }
                self.keyLoadFailed = true; self.status.stringValue = error.localizedDescription
            }
            self.keyLoadPending = false; self.keyTask = nil
        }
    }
    private func cancelKeyLoad() {
        keyRevision += 1; keyTask?.cancel(); keyTask = nil
        keyLoadPending = false; keyLoadFailed = false
    }
    func showCandidateActions() {
        show(); tabs.selectTabViewItem(withIdentifier:"候选动作")
    }
    func windowWillClose(_ notification:Notification) { NSApp.setActivationPolicy(.accessory) }
    func windowDidBecomeKey(_ notification:Notification) { updateInputStatus(); updatePinyinControls(); updateCandidateActions() }
    @objc private func updateCandidateActions() {
        let store = ConfigurationStore.shared
        candidateActionPicker.removeAllItems()
        for action in store.actions {
            candidateActionPicker.addItem(withTitle:action.name)
            candidateActionPicker.lastItem?.representedObject = action.id
        }
        if let item = candidateActionPicker.itemArray.first(where:{$0.representedObject as? String == store.candidateActionID}) { candidateActionPicker.select(item) }
        candidatePrompt.string = store.candidateAction.instruction(configuration:store.model)
    }
    @objc private func changeCandidateAction() {
        guard let id = candidateActionPicker.selectedItem?.representedObject as? String else { return }
        ConfigurationStore.shared.candidateActionID = id
    }
    @objc private func newCandidateAction() { showActionEditor(nil) }
    @objc private func editCandidateAction() { showActionEditor(ConfigurationStore.shared.candidateAction) }
    private func showActionEditor(_ action:AIAction?) {
        actionEditor = AIActionWindow(action:action) { [weak self] value in
            if let value { ConfigurationStore.shared.candidateActionID = value.id }
            self?.updateCandidateActions()
        }
        actionEditor?.show(parent:window)
    }
    @objc private func updatePinyinControls() {
        let store = ConfigurationStore.shared
        contextAwareness.state = store.contextAwarenessEnabled ? .on : .off
        typoCorrection.state = store.typoCorrectionEnabled ? .on : .off
        personalRanking.state = store.personalRankingEnabled ? .on : .off
        personalRanking.isEnabled = store.contextAwarenessEnabled
        pinyinMode.selectItem(at:store.pinyinLayout == .fullPinyin ? 0 : 1)
        doublePinyin.isEnabled = store.pinyinLayout != .fullPinyin
        doublePinyin.selectItem(at:PinyinLayout.doublePinyin.firstIndex(of:store.lastDoublePinyinLayout) ?? 0)
        pinyinExample.stringValue = store.pinyinLayout == .fullPinyin
            ? "全拼输入：nihao → 你好"
            : "当前使用\(store.pinyinLayout.name)。每个音节按声母、韵母两个键输入，空格确认候选。"
    }
    @objc private func changePinyinMode() {
        ConfigurationStore.shared.pinyinLayout = pinyinMode.indexOfSelectedItem == 0 ? .fullPinyin : ConfigurationStore.shared.lastDoublePinyinLayout
        NotificationCenter.default.post(name:.pinyinLayoutChanged,object:nil)
    }
    @objc private func changeContextAwareness() {
        ConfigurationStore.shared.contextAwarenessEnabled = contextAwareness.state == .on
        updatePinyinControls()
        NotificationCenter.default.post(name:.contextAwarenessChanged,object:nil)
    }
    @objc private func changeTypoCorrection() {
        ConfigurationStore.shared.typoCorrectionEnabled = typoCorrection.state == .on
        NotificationCenter.default.post(name:.typoCorrectionChanged,object:nil)
    }
    @objc private func changePersonalRanking() {
        ConfigurationStore.shared.personalRankingEnabled = personalRanking.state == .on
        NotificationCenter.default.post(name:.personalRankingChanged,object:nil)
    }
    @objc private func resetPersonalRanking() {
        do {
            try PinyinEngine.resetPersonalRanking()
            NotificationCenter.default.post(name:.personalRankingChanged,object:nil)
        } catch {
            let alert = NSAlert(error:error)
            alert.messageText = "无法清除选词学习"
            alert.beginSheetModal(for:window)
        }
    }
    @objc private func changeDoublePinyin() {
        guard PinyinLayout.doublePinyin.indices.contains(doublePinyin.indexOfSelectedItem) else { return }
        ConfigurationStore.shared.pinyinLayout = PinyinLayout.doublePinyin[doublePinyin.indexOfSelectedItem]
        NotificationCenter.default.post(name:.pinyinLayoutChanged,object:nil)
    }
    private func updateInputStatus() {
        guard !isEnablingInput else { return }
        let available = InputSourceStatus.isAvailable
        inputStatus.stringValue = available ? (InputSourceStatus.isOurMode(InputSourceStatus.currentID) ? "正在使用方寸输入法。" : "方寸输入法已添加。在系统输入菜单中选择「方寸输入法」即可使用。") : "方寸输入法尚未添加。点击下方按钮添加到系统输入法。"
        addButton.title = available ? "已添加到系统输入法" : "添加到系统输入法"
        addButton.isEnabled = !available
    }
    @objc func enableInputSource() {
        guard !isEnablingInput else { return }
        isEnablingInput = true; addButton.isEnabled = false; inputStatus.stringValue = "正在添加方寸输入法…"
        do { try InputSourceStatus.enable() }
        catch { isEnablingInput = false; inputStatus.stringValue = error.localizedDescription; addButton.isEnabled = true; return }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.6) { [weak self] in
            guard let self else { return }
            self.isEnablingInput = false
            self.updateInputStatus()
            if !InputSourceStatus.isAvailable { self.inputStatus.stringValue = "系统没有自动启用方寸输入法。请点「打开系统键盘设置」，在「编辑 → ＋」中选择方寸输入法并添加。" }
        }
    }
    @objc private func openKeyboardSettings() { AppPresence.shared.openKeyboardSettings() }
    func capture(to url:URL) throws {
        // Rendering the input settings for tests must not open a window or
        // load an API key.
        if window == nil { build(); updatePinyinControls(); updateCandidateActions(); updateInputStatus() }
        guard let view = window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let image = NSImage(data:view.dataWithPDF(inside:view.bounds)),
              let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:Int(view.bounds.width*2),pixelsHigh:Int(view.bounds.height*2),bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0),
              let context = NSGraphicsContext(bitmapImageRep:bitmap) else { throw AppError.message("无法生成设置预览。") }
        bitmap.size = view.bounds.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x:2,y:2)
        NSColor(calibratedWhite:0.96,alpha:1).setFill()
        view.bounds.fill()
        image.draw(in:view.bounds,from:.zero,operation:.sourceOver,fraction:1)
        NSGraphicsContext.restoreGraphicsState()
        guard let data = bitmap.representation(using:.png,properties:[:]) else { return }
        try data.write(to:url)
    }
    private func build() {
        window = EditingWindow(contentRect:NSRect(x:0,y:0,width:430,height:690),styleMask:[.titled,.closable,.miniaturizable],backing:.buffered,defer:false)
        window.title = "方寸输入法 · 设置"; window.isReleasedWhenClosed = false; window.center()
        window.delegate = self; window.hidesOnDeactivate = false
        window.collectionBehavior = [.moveToActiveSpace]
        window.appearance = NSAppearance(named:.aqua)
        for field in [endpoint,model,key] {
            field.maximumNumberOfLines = 1
            field.cell?.usesSingleLineMode = true
            field.cell?.isScrollable = true
        }
        tabs.translatesAutoresizingMaskIntoConstraints = false
        window.contentView!.addSubview(tabs)
        NSLayoutConstraint.activate([tabs.leadingAnchor.constraint(equalTo:window.contentView!.leadingAnchor,constant:16),tabs.trailingAnchor.constraint(equalTo:window.contentView!.trailingAnchor,constant:-16),tabs.topAnchor.constraint(equalTo:window.contentView!.topAnchor,constant:16),tabs.bottomAnchor.constraint(equalTo:window.contentView!.bottomAnchor,constant:-16)])
        func page(_ title:String) -> NSStackView {
            let item = NSTabViewItem(identifier:title); item.label = title
            let view = NSView(); item.view = view; tabs.addTabViewItem(item)
            let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10; stack.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(stack)
            NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo:view.leadingAnchor,constant:14),stack.trailingAnchor.constraint(equalTo:view.trailingAnchor,constant:-14),stack.topAnchor.constraint(equalTo:view.topAnchor,constant:18)])
            return stack
        }
        var root = page("输入")
        func label(_ text:String) -> NSTextField { let field = NSTextField(labelWithString:text); field.font = .systemFont(ofSize:12); field.textColor = .secondaryLabelColor; return field }
        func full(_ view:NSView) { root.addArrangedSubview(view); view.widthAnchor.constraint(equalTo:root.widthAnchor).isActive = true }
        func divider() -> NSBox { let view = NSBox(); view.boxType = .separator; return view }
        inputStatus.font = .systemFont(ofSize:11); inputStatus.textColor = .secondaryLabelColor; full(inputStatus)
        let sourceActions = NSStackView(); sourceActions.orientation = .horizontal; sourceActions.spacing = 8
        addButton.title = "添加到系统输入法"; addButton.target = self; addButton.action = #selector(enableInputSource); addButton.bezelStyle = .rounded; addButton.controlSize = .small
        let keyboard = NSButton(title:"打开系统键盘设置…",target:self,action:#selector(openKeyboardSettings)); keyboard.bezelStyle = .rounded; keyboard.controlSize = .small
        sourceActions.addArrangedSubview(addButton); sourceActions.addArrangedSubview(keyboard); root.addArrangedSubview(sourceActions)
        full(divider())
        full(label("拼音输入方式"))
        pinyinMode.addItems(withTitles:["全拼","双拼"]); pinyinMode.target = self; pinyinMode.action = #selector(changePinyinMode)
        pinyinMode.identifier = NSUserInterfaceItemIdentifier("pinyin-mode"); full(pinyinMode)
        full(label("双拼方案"))
        doublePinyin.addItems(withTitles:PinyinLayout.doublePinyin.map(\.name)); doublePinyin.target = self; doublePinyin.action = #selector(changeDoublePinyin)
        doublePinyin.identifier = NSUserInterfaceItemIdentifier("double-pinyin-layout"); full(doublePinyin)
        pinyinExample.font = .systemFont(ofSize:13); full(pinyinExample)
        full(label("选择后自动保存；正在输入的拼音选完后切换。"))
        contextAwareness.target = self; contextAwareness.action = #selector(changeContextAwareness)
        contextAwareness.identifier = NSUserInterfaceItemIdentifier("context-awareness"); full(contextAwareness)
        let contextHint = NSTextField(wrappingLabelWithString:"连续确认中文后，候选窗显示小链环图标，悬停可查看说明。失焦、移动光标或删改后暂停；重新聚焦并确认中文后再启用。本地处理，不调用 AI。")
        contextHint.font = .systemFont(ofSize:12); contextHint.textColor = .secondaryLabelColor; full(contextHint)
        typoCorrection.target = self; typoCorrection.action = #selector(changeTypoCorrection)
        typoCorrection.identifier = NSUserInterfaceItemIdentifier("typo-correction")
        typoCorrection.toolTip = "全拼和双拼都支持 QWERTY 同行相邻误键纠错。"
        full(typoCorrection)
        personalRanking.target = self; personalRanking.action = #selector(changePersonalRanking)
        personalRanking.identifier = NSUserInterfaceItemIdentifier("personal-ranking")
        personalRanking.toolTip = "连续输入时，使用主动选择的候选在本机学习。需开启上下文感知。"
        let resetRanking = NSButton(title:"清除学习",target:self,action:#selector(resetPersonalRanking))
        resetRanking.bezelStyle = .rounded; resetRanking.controlSize = .small
        let rankingOptions = NSStackView(views:[personalRanking,resetRanking])
        rankingOptions.orientation = .horizontal; rankingOptions.spacing = 12
        root.addArrangedSubview(rankingOptions)
        full(divider())
        editorShortcut.configure(); full(editorShortcut)
        full(label("在方寸输入法中生效；编辑区 Enter 换行，Ctrl＋Enter 执行 AI 动作。"))
        let guide = NSTextField(wrappingLabelWithString:"空格确认候选，左右键移动候选高亮。\n- 上一页，= 或 + 下一页。\n回到首项后再按左键，可以编辑拼音。\n轻按 Shift 临时输入英文。\n\n开启候选框 AI 动作后，先完成选词，再按 Ctrl＋Enter 处理整段，Enter 将结果上屏。「候选动作」页可选择或自定义动作。打字和选词不调用模型。")
        guide.font = .systemFont(ofSize:12); guide.textColor = .secondaryLabelColor; full(guide)
        NotificationCenter.default.addObserver(self,selector:#selector(updatePinyinControls),name:.pinyinLayoutChanged,object:nil)
        root = page("AI")
        full(label("模型连接用于翻译、改文字和问 AI。"))
        full(label("服务地址")); endpoint.placeholderString = "https://api.example.com/v1"; endpoint.delegate = self; endpoint.bezelStyle = .roundedBezel; full(endpoint)
        full(label("模型名称")); model.placeholderString = "填写服务中的模型 ID"; model.bezelStyle = .roundedBezel; full(model)
        full(label("API Key（本地服务可留空）")); key.placeholderString = "保存在本机，不再请求钥匙串授权"; key.delegate = self; key.bezelStyle = .roundedBezel; full(key)
        key.identifier = NSUserInterfaceItemIdentifier("api-key")
        endpoint.identifier = NSUserInterfaceItemIdentifier("model-endpoint")
        full(label("英语翻译偏好（选填）"))
        let scroll = NSScrollView(); scroll.borderType = .bezelBorder; scroll.hasVerticalScroller = true
        instruction.frame = NSRect(x:0,y:0,width:346,height:100)
        instruction.isRichText = false; instruction.font = .systemFont(ofSize:12); instruction.textContainerInset = NSSize(width:7,height:7)
        instruction.isVerticallyResizable = true; instruction.isHorizontallyResizable = false; instruction.autoresizingMask = [.width]; instruction.textContainer?.widthTracksTextView = true
        scroll.documentView = instruction; scroll.heightAnchor.constraint(equalToConstant:100).isActive = true; full(scroll)
        let presets = NSStackView(); presets.orientation = .horizontal; presets.spacing = 6
        for (index,preset) in ModelConfiguration.presets.enumerated() { let button = NSButton(title:preset.0,target:self,action:#selector(applyPreset(_:))); button.tag = index; button.bezelStyle = .rounded; button.controlSize = .small; presets.addArrangedSubview(button) }
        full(presets)
        full(label("留空：按原意译成自然英文，只返回一条译文。"))
        status.font = .systemFont(ofSize:11); status.textColor = .secondaryLabelColor; full(status)
        let actions = NSStackView(); actions.orientation = .horizontal; actions.spacing = 9
        testButton = NSButton(title:"测试翻译（调用 1 次）",target:self,action:#selector(testModel)); testButton.bezelStyle = .rounded
        saveButton = NSButton(title:"保存",target:self,action:#selector(save)); saveButton.bezelStyle = .rounded
        saveButton.identifier = NSUserInterfaceItemIdentifier("save-model")
        actions.addArrangedSubview(testButton); actions.addArrangedSubview(saveButton); full(actions)
        full(label("仅在主动执行动作或提问时发送文字到以上服务。"))
        root = page("候选动作")
        full(label("候选框的 AI 动作"))
        candidateActionPicker.target = self; candidateActionPicker.action = #selector(changeCandidateAction)
        candidateActionPicker.setAccessibilityLabel("候选框 AI 动作"); full(candidateActionPicker)
        let actionButtons = NSStackView(); actionButtons.spacing = 9
        for (title,selector) in [("编辑指令",#selector(editCandidateAction)),("＋ 自定义",#selector(newCandidateAction))] {
            let button = NSButton(title:title,target:self,action:selector); button.bezelStyle = .rounded; actionButtons.addArrangedSubview(button)
        }
        full(actionButtons)
        let actionHint = NSTextField(wrappingLabelWithString:"候选框按钮显示所选动作的名称，点击开启或关闭；旁边的下拉箭头可快速切换。\n\n动作与临时编辑区共用，可以自定义名称和指令；两处分别记住所选动作。修改预设会另存为自定义动作。选择和保存立即生效，不调用模型。")
        actionHint.font = .systemFont(ofSize:12); actionHint.textColor = .secondaryLabelColor; full(actionHint)
        full(divider()); full(label("当前指令"))
        let promptScroll = NSScrollView(); promptScroll.borderType = .bezelBorder; promptScroll.hasVerticalScroller = true
        candidatePrompt.isRichText = false; candidatePrompt.isEditable = false; candidatePrompt.isSelectable = true
        candidatePrompt.font = .systemFont(ofSize:12); candidatePrompt.textContainerInset = NSSize(width:7,height:7)
        candidatePrompt.isVerticallyResizable = true; candidatePrompt.isHorizontallyResizable = false; candidatePrompt.autoresizingMask = [.width]; candidatePrompt.textContainer?.widthTracksTextView = true
        candidatePrompt.setAccessibilityLabel("当前候选动作指令")
        promptScroll.documentView = candidatePrompt; promptScroll.heightAnchor.constraint(equalToConstant:180).isActive = true; full(promptScroll)
        let usage = NSTextField(wrappingLabelWithString:"英语润色：开启动作，按 Shift 切到 EN，输入英语，Ctrl＋Enter 润色，Enter 将结果上屏。\n\n回答问题：输入问题，完成选词后 Ctrl＋Enter，Enter 只将答案上屏。Esc 返回修改原文。")
        usage.font = .systemFont(ofSize:12); usage.textColor = .secondaryLabelColor; full(usage)
        NotificationCenter.default.addObserver(self,selector:#selector(updateCandidateActions),name:.aiActionsChanged,object:ConfigurationStore.shared)
        NotificationCenter.default.addObserver(self,selector:#selector(updateCandidateActions),name:.candidateActionChanged,object:ConfigurationStore.shared)
        NotificationCenter.default.addObserver(self,selector:#selector(updateCandidateActions),name:.modelConfigurationChanged,object:nil)
    }
    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === key { cancelKeyLoad() }
        if notification.object as? NSTextField === endpoint, endpoint.stringValue != loadedEndpoint {
            cancelKeyLoad(); key.stringValue = ""
        }
    }
    @objc private func applyPreset(_ sender:NSButton) { instruction.string = ModelConfiguration.presets[sender.tag].1 }
    private func collect() throws -> ModelConfiguration {
        var config = ModelConfiguration(); config.endpoint = endpoint.stringValue.trimmingCharacters(in:.whitespacesAndNewlines); config.model = model.stringValue.trimmingCharacters(in:.whitespacesAndNewlines); config.instruction = instruction.string
        guard config.requestURL != nil else { throw AppError.message("地址无效。远程服务用 HTTPS，本机可用 http://localhost:11434/v1。") }
        guard !config.model.isEmpty else { throw AppError.message("请填写模型名称。") }
        return config
    }
    @objc private func save() {
        guard saveTask == nil else { return }
        guard !keyLoadPending else { status.stringValue = "正在读取已保存的 API Key，请稍候；也可直接输入新 Key。"; return }
        guard !keyLoadFailed || !key.stringValue.isEmpty else { status.stringValue = "请先重新粘贴 API Key 再保存，原有密钥未改动。"; return }
        do {
            let config = try collect(), apiKey = key.stringValue
            saveButton.isEnabled = false
            saveTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.saveTask = nil; self.saveButton.isEnabled = true }
                do {
                    try await self.keyStore.save(apiKey,endpoint:config.endpoint)
                    ConfigurationStore.shared.model = config; self.loadedEndpoint = config.endpoint
                    NotificationCenter.default.post(name:.modelConfigurationChanged,object:nil)
                    self.status.stringValue = "已保存到本机。下次主动执行时使用，无需钥匙串授权。"
                } catch { self.status.stringValue = error.localizedDescription }
            }
        }
        catch { status.stringValue = error.localizedDescription }
    }
    @objc private func testModel() {
        guard testTask == nil else { return }
        do {
            let config = try collect(), apiKey = key.stringValue
            testButton.isEnabled = false; status.stringValue = "正在测试翻译…"
            testTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.testTask = nil; self.testButton.isEnabled = true }
                do {
                    let started = Date()
                    let result = try await TranslationClient().translate("周末去海边走走吧",configuration:config,apiKey:apiKey)
                    self.status.stringValue = String(format:"耗时 %.1f 秒：",Date().timeIntervalSince(started)) + String(result.prefix(160))
                }
                catch { self.status.stringValue = error.localizedDescription }
            }
        } catch { status.stringValue = error.localizedDescription }
    }
}
extension Notification.Name {
    static let modelConfigurationChanged = Notification.Name("TranslateType.modelConfigurationChanged")
    static let pinyinLayoutChanged = Notification.Name("FangCun.pinyinLayoutChanged")
    static let contextAwarenessChanged = Notification.Name("FangCun.contextAwarenessChanged")
    static let typoCorrectionChanged = Notification.Name("FangCun.typoCorrectionChanged")
    static let personalRankingChanged = Notification.Name("FangCun.personalRankingChanged")
}
