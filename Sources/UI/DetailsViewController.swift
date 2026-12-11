import AppKit

/// Pure helpers for the Details page, kept free of AppKit state so they can be tested directly.
enum DetailsPresentation {
    /// The outermost `.app` bundle on `executablePath`, used to pick the row icon. Nil for plain executables,
    /// which then share the generic executable icon.
    static func appBundlePath(forExecutable executablePath: String?) -> String? {
        UIText.appBundlePath(forExecutable: executablePath)
    }
}

@MainActor
final class DetailsViewController: NSViewController, SnapshotUpdating, NSPopoverDelegate, NSUserInterfaceValidations {
    private static let searchIdentifier = NSToolbarItem.Identifier("details.search")
    private static let columnVisibilityDefaultsKey = "details.columns.visibility.v1"
    private static let asynchronousFormattingThreshold = 256
    private static let formattingBatchSize = 64

    private let dependencies: PageDependencies?
    private let columnPreferencesDefaults: UserDefaults?
    private let table: NSTableView
    private let scrollView: NSScrollView
    private let model: AccessibleTableModel
    private let capability = StatusBannerView(style: .info)
    private var currentSnapshot: MonitoringSnapshot?
    private var allRows: [AccessibleTableRow] = []
    private var selectedRowID: String?
    private var selectedProcessIdentity: ProcessIdentity?
    private var processIdentityByRowID: [String: ProcessIdentity] = [:]
    private var rowIDByProcessIdentity: [ProcessIdentity: String] = [:]
    private var processByRowID: [String: ProcessSnapshot] = [:]
    /// Text the search box may match per row: name, PID, owner name and the real executable path.
    private var searchTextByRowID: [String: [String]] = [:]
    private let contextMenu = NSMenu()
    /// Explicit choices override temporary capability-based defaults.
    private var columnVisibilityOverrides: [String: Bool]
    private var rowBuildGeneration = 0
    private var rowFormattingTask: Task<Void, Never>?
    private var processesUnavailableText: String?
    private var inspectorPopover: NSPopover?
    private var inspectorController: ProcessInspectorViewController?
    private var inspectedProcessIdentity: ProcessIdentity?

    private lazy var searchItem: NSSearchToolbarItem = {
        let item = NSSearchToolbarItem(itemIdentifier: DetailsViewController.searchIdentifier)
        item.label = String(localized: "Search")
        item.paletteLabel = String(localized: "Search processes")
        item.toolTip = String(localized: "Search processes")
        let field = item.searchField
        field.placeholderString = String(localized: "Search processes")
        field.setAccessibilityIdentifier("details.search")
        field.target = self
        field.action = #selector(filterRows)
        (field.cell as? NSSearchFieldCell)?.sendsSearchStringImmediately = true
        return item
    }()

    /// - Parameter autosaveName: Persists column layout under this name. Tests pass nil to keep defaults out of the app domain.
    init(dependencies: PageDependencies? = nil, autosaveName: String? = "Microgravity.details.columns.v3",
         columnPreferencesDefaults: UserDefaults? = nil) {
        self.dependencies = dependencies
        let fixtureSuite = dependencies?.fixtureMode == true
            ? ProcessInfo.processInfo.environment["MICROGRAVITY_UI_TEST_DEFAULTS_SUITE"]
            : nil
        let preferenceStore = columnPreferencesDefaults
            ?? fixtureSuite.flatMap(UserDefaults.init(suiteName:))
            ?? (autosaveName == nil ? nil : UserDefaults.standard)
        self.columnPreferencesDefaults = preferenceStore
        columnVisibilityOverrides = preferenceStore?.dictionary(forKey: Self.columnVisibilityDefaultsKey)
            as? [String: Bool] ?? [:]
        let tableParts = makeAccessibleTable(identifier: "details.table")
        table = tableParts.0
        table.setAccessibilityLabel(String(localized: "Process details"))
        scrollView = tableParts.1
        let hasSavedLayout = autosaveName.map {
            (preferenceStore ?? .standard).object(forKey: "NSTableView Columns v3 \($0)") != nil
        } ?? false
        // Preserve column widths across window and capability changes.
        table.columnAutoresizingStyle = .noColumnAutoresizing
        model = AccessibleTableModel(table: table, columns: [
            TableColumnSpec("name", String(localized: "Process"), width: 130),
            TableColumnSpec("pid", String(localized: "PID"), width: 52, alignment: .right),
            TableColumnSpec("owner", String(localized: "Owner"), width: 68),
            TableColumnSpec("parent", String(localized: "Parent PID"), width: 58, alignment: .right),
            TableColumnSpec("threads", String(localized: "Threads"), width: 58, alignment: .right),
            TableColumnSpec("arch", String(localized: "Architecture"), width: 82),
            TableColumnSpec("cpu-time", String(localized: "CPU Time"), width: 72, alignment: .right),
            TableColumnSpec("cpu", String(localized: "CPU"), width: 52, alignment: .right),
            TableColumnSpec("memory", String(localized: "Memory"), width: 70, alignment: .right),
            TableColumnSpec("disk", String(localized: "Disk"), width: 80, alignment: .right),
            TableColumnSpec("network", String(localized: "Network"), width: 80, alignment: .right),
            TableColumnSpec("gpu", String(localized: "GPU"), width: 60, alignment: .right),
            TableColumnSpec("path", String(localized: "Executable path"), width: 120)
        ], autosaveName: autosaveName, showsIconsInFirstColumn: true)
        if !hasSavedLayout {
            model.setColumnHidden("threads", true)
            model.setColumnHidden("arch", true)
            model.setColumnHidden("cpu-time", true)
            model.setColumnHidden("path", true)
        }
        table.tableColumns.first { $0.identifier.rawValue == "path" }?.minWidth = 120
        super.init(nibName: nil, bundle: nil)
        model.onSelectionChanged = { [weak self] rowID in
            self?.selectedRowID = rowID
            self?.selectedProcessIdentity = rowID.flatMap { self?.processIdentityByRowID[$0] }
        }
        model.onUserColumnVisibilityChanged = { [weak self] key, hidden in
            self?.setColumnVisibilityPreference(key, hidden: hidden)
        }
        contextMenu.delegate = self
        // Items set their own enabled state (Reveal, Copy Path, Quit).
        contextMenu.autoenablesItems = false
        table.menu = contextMenu
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = DynamicWindowBackgroundView()

        let header = UIComponents.header(
            title: String(localized: "Details"),
            subtitle: String(localized: "Flat process inventory with owner, parent, and available resource columns. Show the executable path from the column menu.")
        )
        capability.setTextAccessibilityIdentifier("details.capability-state")
        capability.setMessage(String(localized: "Waiting for process data"), style: .info)
        let content = NSStackView(views: [header, capability, scrollView])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content)
        NSLayoutConstraint.activate(PageLayout.pin(content, in: view) + [
            scrollView.widthAnchor.constraint(equalTo: content.widthAnchor),
            capability.widthAnchor.constraint(equalTo: content.widthAnchor),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 280),
            header.widthAnchor.constraint(equalTo: content.widthAnchor)
        ])
    }

    func update(snapshot: MonitoringSnapshot) {
        currentSnapshot = snapshot
        let networkCapability = snapshot.capabilities[.processNetwork]
        let gpuCapability = snapshot.capabilities[.processGPUTime]
        rowBuildGeneration &+= 1
        let generation = rowBuildGeneration
        rowFormattingTask?.cancel()
        applyColumnVisibility(networkUnavailable: isUnavailable(networkCapability),
                              gpuUnavailable: isUnavailable(gpuCapability))
        updateCapabilityBanner(snapshot: snapshot)

        if snapshot.processes.count < Self.asynchronousFormattingThreshold {
            let sorted = Self.sortedProcesses(snapshot.processes)
            installRows(sorted: sorted, rows: sorted.map { makeRow($0, snapshot: snapshot) })
            refreshInspector()
            return
        }

        rowFormattingTask = Task { @MainActor [weak self] in
            let sorted = await Task.detached(priority: .userInitiated) {
                Self.sortedProcesses(snapshot.processes)
            }.value
            guard let self, !Task.isCancelled, self.rowBuildGeneration == generation else { return }

            var rows: [AccessibleTableRow] = []
            rows.reserveCapacity(sorted.count)
            for start in stride(from: 0, to: sorted.count, by: Self.formattingBatchSize) {
                guard !Task.isCancelled, self.rowBuildGeneration == generation else { return }
                let end = min(start + Self.formattingBatchSize, sorted.count)
                rows.append(contentsOf: sorted[start..<end].map { self.makeRow($0, snapshot: snapshot) })
                await Task.yield()
            }
            guard !Task.isCancelled, self.rowBuildGeneration == generation else { return }
            self.installRows(sorted: sorted, rows: rows)
            self.refreshInspector()
            self.rowFormattingTask = nil
        }
    }

    nonisolated private static func sortedProcesses(_ processes: [ProcessSnapshot]) -> [ProcessSnapshot] {
        processes.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func makeRow(_ process: ProcessSnapshot, snapshot: MonitoringSnapshot) -> AccessibleTableRow {
        let networkCapability = snapshot.capabilities[.processNetwork]
        let gpuCapability = snapshot.capabilities[.processGPUTime]
        let network = process.advancedMetrics[.processNetwork] ?? MetricReading(
            unavailable: .bytesPerSecond,
            timestamp: snapshot.timestamp,
            reason: networkCapability?.reason ?? .notCollected,
            detail: networkCapability?.detail
        )
        let gpu = process.advancedMetrics[.processGPUTime] ?? MetricReading(
            unavailable: .seconds,
            timestamp: snapshot.timestamp,
            reason: gpuCapability?.reason ?? .notCollected,
            detail: gpuCapability?.detail
        )
        let diskValues = [process.diskReadBytesPerSecond.value, process.diskWriteBytesPerSecond.value].compactMap { $0 }
        let diskSortKey = ComparableSortKey.numeric(diskValues.isEmpty ? nil : diskValues.reduce(0, +))
        // Cells show the number (or "—"); the reason for a partial or missing value goes to the tooltip.
        let cpu = MetricCellPresentation(process.cpuPercent)
        let memory = MetricCellPresentation(process.memoryBytes)
        let disk = ProcessRowModel.diskPresentation(read: process.diskReadBytesPerSecond,
                                                    write: process.diskWriteBytesPerSecond)
        let networkCell = MetricCellPresentation(network)
        let gpuCell = MetricCellPresentation(gpu)
        let threadText = process.threadCount.map { String($0) } ?? "—"
        let archText = ProcessInspectorModel.architectureLabel(process.architecture)
        let cpuTimeReading = process.cpuTotalSeconds
            ?? MetricReading(unavailable: .seconds, timestamp: snapshot.timestamp, reason: .notCollected)
        let cpuTimeCell = MetricCellPresentation(cpuTimeReading)
        let ownerName = UIFormat.ownerName(process.ownerUID)
        let executablePath = process.executablePath ?? String(localized: "Unavailable")
        return AccessibleTableRow(
            id: "details.process.\(process.id.pid)",
            values: [
                process.name,
                String(process.id.pid),
                ownerName,
                process.parentIdentity.map { String($0.pid) } ?? "—",
                threadText,
                archText,
                cpuTimeCell.valueText,
                cpu.valueText,
                memory.valueText,
                disk.valueText,
                networkCell.valueText,
                gpuCell.valueText,
                executablePath
            ],
            sortKeys: [
                .text(process.name),
                .number(Double(process.id.pid)),
                .text(ownerName),
                .numeric(process.parentIdentity.map { Double($0.pid) }),
                .numeric(process.threadCount.map { Double($0) }),
                .text(archText),
                .numeric(process.cpuTotalSeconds?.value),
                .numeric(process.cpuPercent.value),
                .numeric(process.memoryBytes.value),
                diskSortKey,
                .numeric(network.value),
                .numeric(gpu.value),
                .text(executablePath)
            ],
            icon: AppIconProvider.icon(forBundlePath: DetailsPresentation.appBundlePath(forExecutable: process.executablePath)),
            cellDetails: [
                nil, nil, nil, nil, nil, nil,
                AccessibleTableCellDetail(cpuTimeCell),
                AccessibleTableCellDetail(cpu),
                AccessibleTableCellDetail(memory),
                AccessibleTableCellDetail(disk),
                AccessibleTableCellDetail(networkCell),
                AccessibleTableCellDetail(gpuCell),
                nil
            ]
        )
    }

    private func installRows(sorted: [ProcessSnapshot], rows: [AccessibleTableRow]) {
        processIdentityByRowID = Dictionary(sorted.map {
            ("details.process.\($0.id.pid)", $0.id)
        }, uniquingKeysWith: { first, _ in first })
        rowIDByProcessIdentity = Dictionary(sorted.map {
            ($0.id, "details.process.\($0.id.pid)")
        }, uniquingKeysWith: { first, _ in first })
        processByRowID = Dictionary(sorted.map {
            ("details.process.\($0.id.pid)", $0)
        }, uniquingKeysWith: { first, _ in first })
        searchTextByRowID = Dictionary(sorted.map {
            ("details.process.\($0.id.pid)", Self.searchText(for: $0))
        }, uniquingKeysWith: { first, _ in first })
        allRows = rows
        filterRows()
    }

    /// Only these fields are searchable. Metric cells, hidden columns, parent PID and the "Unavailable"
    /// placeholders are not, so a query never matches text that is not about the process itself.
    private static func searchText(for process: ProcessSnapshot) -> [String] {
        var text = [process.name, String(process.id.pid)]
        if let ownerUID = process.ownerUID { text.append(UIFormat.ownerName(ownerUID)) }
        if let path = process.executablePath { text.append(path) }
        return text
    }

    private func updateCapabilityBanner(snapshot: MonitoringSnapshot) {
        let networkCapability = snapshot.capabilities[.processNetwork]
        let processAvailability = snapshot.capabilities[.processes]
        let time = UIFormat.time(snapshot.timestamp)
        if let processAvailability, !processAvailability.available {
            processesUnavailableText = UIFormat.availability(processAvailability)
            capability.clearButton()
            capability.setMessage(processesUnavailableText, style: .warning)
            return
        }

        processesUnavailableText = nil
        var text = "\(snapshot.processes.count) processes · updated \(time)"
        var offersHelperSetup = false
        if isUnavailable(networkCapability) {
            if networkNeedsHelper(networkCapability) {
                text += " · Per-process network needs the optional helper."
                offersHelperSetup = true
            } else {
                text += " · Network: \(UIFormat.availability(networkCapability))"
            }
        }
        // Missing optional features are information with a way forward, not a warning.
        capability.setMessage(text, style: .info)
        if offersHelperSetup {
            capability.setButton(title: String(localized: "Set Up Helper…")) {
                NSApp.sendAction(#selector(MainWindowController.showSettings(_:)), to: nil, from: nil)
            }
        } else {
            capability.clearButton()
        }
    }

    /// True when the network capability is missing because the optional helper is not installed or not running.
    private func networkNeedsHelper(_ availability: MetricAvailability?) -> Bool {
        guard let availability, !availability.available else { return false }
        return availability.reason == .unsupported
            || availability.reason == .notCollected
            || availability.detail == HelperSamplingClient.unavailableError
            || availability.detail == NativeAdvancedMetricsCollector.helperRequiredDetail
    }

    /// Selects a requested process only when its PID and start time still match the current snapshot.
    func selectProcess(identity: ProcessIdentity) {
        searchItem.searchField.stringValue = ""
        filterRows()

        guard let rowID = rowIDByProcessIdentity[identity],
              let row = model.rows.firstIndex(where: { $0.id == rowID }) else {
            table.deselectAll(nil)
            selectedRowID = nil
            selectedProcessIdentity = nil
            return
        }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
        selectedRowID = rowID
        selectedProcessIdentity = identity
    }

    /// Fills the row menu for the process in `row` and selects that row first, as right-click does in Processes.
    /// Internal so tests can drive it without a live click. A row with no process leaves the menu empty.
    func configureContextMenu(_ menu: NSMenu, clickedRow row: Int) {
        menu.removeAllItems()
        guard model.rows.indices.contains(row), let process = processByRowID[model.rows[row].id] else { return }
        if table.selectedRow != row {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        let hasPath = process.executablePath != nil
        let isFinder = ProcessesViewController.isRelaunchableFinder(process)
        let canTerminate = dependencies != nil && !ProcessesViewController.isProtectedFromQuit(process)

        let quitTitle = isFinder ? String(localized: "Relaunch Finder") : String(localized: "Quit Process")
        menu.addItem(contextItem(quitTitle, #selector(quitClickedProcess(_:)), process,
                                 enabled: dependencies != nil && (canTerminate || isFinder)))
        menu.addItem(contextItem(String(localized: "Force Quit…"), #selector(forceQuitClickedProcess(_:)), process,
                                 enabled: canTerminate && !isFinder))
        menu.addItem(.separator())
        menu.addItem(contextItem(String(localized: "Inspect…"), #selector(inspectClickedProcess(_:)), process))
        menu.addItem(contextItem(String(localized: "Show in Processes"), #selector(showSelectedProcessInProcesses(_:)), process))
        menu.addItem(.separator())
        menu.addItem(contextItem(String(localized: "Reveal in Finder"), #selector(revealProcessPath(_:)), process, enabled: hasPath))
        menu.addItem(contextItem(String(localized: "Copy Path"), #selector(copyProcessPath(_:)), process, enabled: hasPath))
        menu.addItem(contextItem(String(localized: "Copy PID"), #selector(copyProcessPID(_:)), process))
    }

    private func contextItem(_ title: String, _ action: Selector, _ process: ProcessSnapshot,
                             enabled: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = process
        item.isEnabled = enabled
        return item
    }

    @objc private func quitClickedProcess(_ sender: NSMenuItem) {
        guard let process = sender.representedObject as? ProcessSnapshot else { return }
        performProcessTermination(process, force: false)
    }

    @objc private func forceQuitClickedProcess(_ sender: NSMenuItem) {
        guard let process = sender.representedObject as? ProcessSnapshot else { return }
        performProcessTermination(process, force: true)
    }

    @objc private func inspectClickedProcess(_ sender: NSMenuItem) {
        guard let process = sender.representedObject as? ProcessSnapshot else { return }
        inspect(process: process)
    }

    /// Opens the Inspect popover for `process`, anchored to its row. Shared by the row menu and the Process menu.
    private func inspect(process: ProcessSnapshot) {
        guard let snapshot = currentSnapshot,
              let rowID = rowIDByProcessIdentity[process.id],
              let rowIndex = model.rows.firstIndex(where: { $0.id == rowID }) else { return }
        closeInspector()
        table.scrollRowToVisible(rowIndex)

        let controller = ProcessInspectorViewController()
        let popover = NSPopover()
        popover.behavior = .semitransient
        popover.delegate = self
        popover.contentViewController = controller
        inspectorPopover = popover
        inspectorController = controller
        inspectedProcessIdentity = process.id
        refreshInspector(snapshot: snapshot)
        guard inspectorPopover === popover else { return }
        popover.show(relativeTo: table.rect(ofRow: rowIndex), of: table, preferredEdge: .minY)
    }

    private func refreshInspector(snapshot explicitSnapshot: MonitoringSnapshot? = nil) {
        guard let inspectedIdentity = inspectedProcessIdentity,
              inspectorPopover != nil,
              let controller = inspectorController,
              let snapshot = explicitSnapshot ?? currentSnapshot else { return }
        guard let process = snapshot.processes.first(where: { $0.id == inspectedIdentity }),
              let rowID = rowIDByProcessIdentity[inspectedIdentity],
              model.rows.contains(where: { $0.id == rowID }) else {
            closeInspector()
            return
        }
        let rows = ProcessInspectorModel.rows(process: process, group: nil, snapshot: snapshot,
                                              ownerName: { UIFormat.ownerName($0) })
        let icon = AppIconProvider.icon(forBundlePath: DetailsPresentation.appBundlePath(forExecutable: process.executablePath))
        controller.update(title: process.name, icon: icon, executablePath: process.executablePath, rows: rows)
    }

    private func closeInspector() {
        let popover = inspectorPopover
        inspectorPopover = nil
        inspectorController = nil
        inspectedProcessIdentity = nil
        popover?.close()
    }

    func popoverDidClose(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover, popover === inspectorPopover else { return }
        inspectorPopover = nil
        inspectorController = nil
        inspectedProcessIdentity = nil
    }

    // MARK: Process menu

    /// The process behind the selected row, only while that row still shows the same live identity.
    private var selectedProcess: ProcessSnapshot? {
        guard let selectedRowID, let process = processByRowID[selectedRowID],
              selectedProcessIdentity == nil || selectedProcessIdentity == process.id else { return nil }
        return process
    }

    /// The Process menu's Quit, Force Quit and Inspect act on the selected row. They share the row menu's flows,
    /// which revalidate the process identity before anything is signalled.
    @objc func quitSelectedProcess(_ sender: Any?) {
        guard let process = selectedProcess else { return }
        performProcessTermination(process, force: false)
    }

    @objc func forceQuitSelectedProcess(_ sender: Any?) {
        guard let process = selectedProcess else { return }
        performProcessTermination(process, force: true)
    }

    @objc func inspectSelectedProcess(_ sender: Any?) {
        guard let process = selectedProcess else { return }
        inspect(process: process)
    }

    /// Same enablement as the row menu in `configureContextMenu`.
    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        let action = item.action
        let isQuit = action == #selector(quitSelectedProcess(_:))
        guard isQuit || action == #selector(forceQuitSelectedProcess(_:)) || action == #selector(inspectSelectedProcess(_:)) else {
            return true
        }
        let process = selectedProcess
        let isFinder = process.map(ProcessesViewController.isRelaunchableFinder) ?? false
        if isQuit {
            (item as? NSMenuItem)?.title = isFinder ? String(localized: "Relaunch Finder") : String(localized: "Quit Process")
        }
        guard let process else { return false }
        let canTerminate = dependencies != nil && !ProcessesViewController.isProtectedFromQuit(process)
        if isQuit { return dependencies != nil && (canTerminate || isFinder) }
        if action == #selector(forceQuitSelectedProcess(_:)) { return canTerminate && !isFinder }
        return true
    }

    private func performProcessTermination(_ process: ProcessSnapshot, force: Bool) {
        guard let dependencies else { return }
        if !force, ProcessesViewController.isRelaunchableFinder(process) {
            let window = view.window
            Task {
                await ProcessesViewController.presentFinderRelaunchFlow(identity: process.id,
                                                                      on: window,
                                                                      dependencies: dependencies)
            }
            return
        }
        guard !ProcessesViewController.isProtectedFromQuit(process) else { return }
        let window = view.window
        Task {
            await ProcessesViewController.presentTerminationFlow(process: process,
                                                                 force: force,
                                                                 on: window,
                                                                 dependencies: dependencies)
        }
    }

    @objc private func showSelectedProcessInProcesses(_ sender: NSMenuItem) {
        guard let process = sender.representedObject as? ProcessSnapshot,
              let root = view.window?.contentViewController as? RootViewController else { return }
        root.showProcessInProcesses(process.id)
    }

    @objc private func revealProcessPath(_ sender: NSMenuItem) {
        guard let path = (sender.representedObject as? ProcessSnapshot)?.executablePath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func copyProcessPath(_ sender: NSMenuItem) {
        guard let path = (sender.representedObject as? ProcessSnapshot)?.executablePath else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    @objc private func copyProcessPID(_ sender: NSMenuItem) {
        guard let process = sender.representedObject as? ProcessSnapshot else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(String(process.id.pid), forType: .string)
    }

    private func isUnavailable(_ availability: MetricAvailability?) -> Bool {
        availability?.available == false
    }

    /// Capability-based visibility is only the default; an explicit user choice wins across capability changes.
    private func applyColumnVisibility(networkUnavailable: Bool, gpuUnavailable: Bool) {
        model.setColumnHidden("network", columnVisibilityOverrides["network"] ?? networkUnavailable)
        model.setColumnHidden("gpu", columnVisibilityOverrides["gpu"] ?? gpuUnavailable)
    }

    private func setColumnVisibilityPreference(_ key: String, hidden: Bool) {
        columnVisibilityOverrides[key] = hidden
        columnPreferencesDefaults?.set(columnVisibilityOverrides, forKey: Self.columnVisibilityDefaultsKey)
    }

    @objc private func filterRows() {
        let query = searchItem.searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = allRows.filter { row in
            query.isEmpty || searchTextByRowID[row.id]?.contains { $0.localizedCaseInsensitiveContains(query) } == true
        }
        updateEmptyState(query: query, matchCount: rows.count)
        let previousSelection = selectedRowID
        let previousIdentity = selectedProcessIdentity
        model.replaceRows(rows, in: table)
        if let previousSelection,
           let rowIndex = model.rows.firstIndex(where: { $0.id == previousSelection }),
           previousIdentity == nil || processIdentityByRowID[previousSelection] == previousIdentity {
            table.selectRowIndexes(IndexSet(integer: rowIndex), byExtendingSelection: false)
            selectedRowID = previousSelection
            selectedProcessIdentity = processIdentityByRowID[previousSelection]
        } else {
            table.deselectAll(nil)
            selectedRowID = nil
            selectedProcessIdentity = nil
        }
    }

    private func updateEmptyState(query: String, matchCount: Int) {
        guard matchCount == 0 else { return }
        if let processesUnavailableText {
            model.configureEmptyState(symbolName: "exclamationmark.triangle", title: String(localized: "Processes unavailable"),
                                      caption: processesUnavailableText)
        } else if !query.isEmpty {
            model.configureEmptyState(symbolName: "magnifyingglass", title: String(localized: "No processes match \"\(query)\""),
                                      caption: String(localized: "Try a different name, path, owner, or PID."))
        } else {
            model.configureEmptyState(symbolName: "list.bullet.rectangle", title: String(localized: "No processes"),
                                      caption: String(localized: "Process discovery returned no rows."))
        }
    }
}

extension DetailsViewController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        configureContextMenu(menu, clickedRow: table.clickedRow)
    }
}

extension DetailsViewController: PageToolbarProviding {
    var toolbarItemIdentifiers: [NSToolbarItem.Identifier] {
        [Self.searchIdentifier]
    }

    func toolbarItem(for identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        identifier == Self.searchIdentifier ? searchItem : nil
    }
}
