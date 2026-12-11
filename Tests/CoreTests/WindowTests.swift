import AppKit
import XCTest
@testable import Microgravity

@MainActor
final class WindowTests: XCTestCase {
    /// Each test gets its own autosave name: the hosted app already owns the "Main" name, and
    /// AppKit refuses a name that a live window uses.
    private func uniqueAutosaveName() -> String {
        "WindowTests-\(UUID().uuidString)"
    }

    func testMainWindowOpensAtDefaultSizeAndAutosaves() {
        let name = uniqueAutosaveName()
        Self.clearSavedFrame(name)
        addTeardownBlock { Self.clearSavedFrame(name) }

        let controller = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: name)
        let window = try! XCTUnwrap(controller.window)
        defer { window.close() }

        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, NSSize(width: 1280, height: 820))
        XCTAssertEqual(window.contentMinSize, NSSize(width: 960, height: 600))
        XCTAssertEqual(window.frameAutosaveName, name)
        XCTAssertEqual(MainWindowController.frameAutosaveName, "Main")
        XCTAssertEqual(window.title, "Microgravity")
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertEqual(window.toolbarStyle, .unified)
        XCTAssertNotNil(window.toolbar)
    }

    func testMainWindowRestoresTheAutosavedFrameOnNextLaunch() {
        let name = uniqueAutosaveName()
        Self.clearSavedFrame(name)
        addTeardownBlock { Self.clearSavedFrame(name) }

        let first = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: name)
        let firstWindow = try! XCTUnwrap(first.window)
        let frame = NSRect(x: 80, y: 90, width: 1100, height: 700)
        firstWindow.setFrame(frame, display: false)
        firstWindow.saveFrame(usingName: name)
        // Release the name so the next window can claim it, as a quit-and-relaunch would.
        firstWindow.setFrameAutosaveName("")
        firstWindow.close()

        let second = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: name)
        let secondWindow = try! XCTUnwrap(second.window)
        defer { secondWindow.close() }
        XCTAssertEqual(secondWindow.frameAutosaveName, name)
        XCTAssertEqual(secondWindow.frame.size, frame.size)
    }

    func testMainWindowKeepsCurrentFrameWhenChangingPages() {
        let name = uniqueAutosaveName()
        Self.clearSavedFrame(name)
        addTeardownBlock { Self.clearSavedFrame(name) }

        let controller = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: name)
        let window = try! XCTUnwrap(controller.window)
        defer {
            window.setFrameAutosaveName("")
            window.close()
        }
        controller.showWindow(nil)
        let userFrame = NSRect(x: 105, y: 115, width: 1100, height: 700)
        window.setFrame(userFrame, display: false)
        let root = controller.root

        root.sidebar.select(.settings)
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(window.frame, userFrame,
                       "The native sidebar selection delegate must preserve the user's window frame.")

        let processesMenuItem = NSMenuItem()
        processesMenuItem.tag = try! XCTUnwrap(DashboardPage.allCases.firstIndex(of: .processes))
        controller.showPage(processesMenuItem)
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(window.frame, userFrame,
                       "Menu navigation must preserve the user's current window frame too.")
    }

    func testMainWindowKeepsExactFramesAcrossNavigationAndAppearanceChanges() {
        // Sets NSApp.appearance directly so the test never writes the app defaults domain.
        let savedNSAppearance = NSApp.appearance
        addTeardownBlock { NSApp.appearance = savedNSAppearance }

        let custom = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: nil)
        let customWindow = try! XCTUnwrap(custom.window)
        custom.showWindow(nil)
        let customFrame = NSRect(x: 105, y: 115, width: 1100, height: 700)
        customWindow.setFrame(customFrame, display: false)
        assertFrameSurvivesInteractions(custom, expected: customFrame)
        customWindow.close()

        let minimum = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: nil,
                                           initialContentSize: MainWindowController.minimumContentSize)
        let minimumWindow = try! XCTUnwrap(minimum.window)
        minimum.showWindow(nil)
        settle(minimumWindow)
        XCTAssertEqual(minimumWindow.frame.size, NSSize(width: 960, height: 600))
        assertFrameSurvivesInteractions(minimum, expected: minimumWindow.frame)
        minimumWindow.close()
    }

    func testMinimumWindowReexpandsToCustomFrame() {
        let controller = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: nil,
                                              initialContentSize: MainWindowController.minimumContentSize)
        let window = try! XCTUnwrap(controller.window)
        defer { window.close() }
        controller.showWindow(nil)
        settle(window)
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, NSSize(width: 960, height: 600))

        let expanded = NSRect(x: 105, y: 115, width: 1100, height: 700)
        window.setFrame(expanded, display: false)
        settle(window)
        XCTAssertEqual(window.frame, expanded, "Growing back from the minimum must keep the requested frame.")
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, NSSize(width: 1100, height: 700))
    }

    func testFixtureContentSizeParserAcceptsValidSizesAndRejectsMalformedOrSmallValues() {
        XCTAssertEqual(MainWindowController.parseFixtureContentSize("960x600"), NSSize(width: 960, height: 600))
        XCTAssertEqual(MainWindowController.parseFixtureContentSize("1100x700"), NSSize(width: 1100, height: 700))

        for value in ["", "960", "960x", "x600", "960x600x1", "960X600", "960*600", "960.5x600",
                      " 960x600", "+960x600", "-960x600", "abcxdef", "959x600", "960x599", "600x960"] {
            XCTAssertNil(MainWindowController.parseFixtureContentSize(value), "Accepted malformed size \(value)")
        }

        XCTAssertEqual(MainWindowController.fixtureContentSize(fromArguments: [
            "--ui-test-fixtures", "--ui-test-window-content-size=1100x700"
        ]), NSSize(width: 1100, height: 700))
        XCTAssertNil(MainWindowController.fixtureContentSize(fromArguments: ["--ui-test-fixtures"]))
        XCTAssertNil(MainWindowController.fixtureContentSize(fromArguments: ["--ui-test-window-content-size=900x600"]))
    }

    func testWindowOpenedAtMinimumInitialContentSizeHasExactContentFrameAndConstraints() {
        let controller = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: nil,
                                              initialContentSize: MainWindowController.minimumContentSize)
        let window = try! XCTUnwrap(controller.window)
        defer { window.close() }
        controller.showWindow(nil)
        settle(window)

        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, NSSize(width: 960, height: 600))
        XCTAssertEqual(window.frame.size, NSSize(width: 960, height: 600))
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertEqual(window.contentMinSize, NSSize(width: 960, height: 600))
    }

    /// Collapsing or expanding the sidebar must only narrow or widen the page, never move or resize the window.
    func testSidebarToggleKeepsWindowFrameAndWidensThePageOnEveryPage() {
        for size in [MainWindowController.defaultContentSize, MainWindowController.minimumContentSize] {
            for page in DashboardPage.allCases {
                assertSidebarToggleKeepsWindowFrame(page: page, contentSize: size)
            }
        }
    }

    /// Each page gets a fresh window so one page's resize cannot leak into the next check.
    private func assertSidebarToggleKeepsWindowFrame(page: DashboardPage, contentSize: NSSize) {
        let controller = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: nil,
                                              initialContentSize: contentSize)
        let window = try! XCTUnwrap(controller.window)
        defer { window.close() }
        controller.showWindow(nil)
        controller.root.select(page)
        settle(window)
        let splitController = try! XCTUnwrap(controller.root.children.compactMap { $0 as? NSSplitViewController }.first)
        let sidebarItem = splitController.splitViewItems[0]
        let label = "\(page) at \(contentSize.width)x\(contentSize.height)"
        let expandedFrame = window.frame
        let expandedPageWidth = pageWidth(controller)
        let sidebarWidth = sidebarWidth(controller)

        // Set directly: the animated toggle does not finish inside the test run loop.
        sidebarItem.isCollapsed = true
        settle(window)
        XCTAssertTrue(sidebarItem.isCollapsed, "\(label): sidebar should collapse")
        XCTAssertEqual(window.frame, expandedFrame, "\(label): collapsing the sidebar moved or resized the window")
        XCTAssertEqual(pageWidth(controller) - expandedPageWidth, sidebarWidth, accuracy: 1,
                       "\(label): collapsing should widen the page by the sidebar width")

        sidebarItem.isCollapsed = false
        settle(window)
        XCTAssertFalse(sidebarItem.isCollapsed, "\(label): sidebar should expand")
        XCTAssertEqual(window.frame, expandedFrame, "\(label): expanding the sidebar moved or resized the window")
        XCTAssertEqual(pageWidth(controller), expandedPageWidth, accuracy: 1,
                       "\(label): expanding should narrow the page back")
    }

    private func pageWidth(_ controller: MainWindowController) -> CGFloat {
        guard let page = controller.root.currentPageController?.view else { return 0 }
        return page.convert(page.bounds, to: nil).width
    }

    private func sidebarWidth(_ controller: MainWindowController) -> CGFloat {
        let sidebar = controller.root.sidebar.view
        return sidebar.convert(sidebar.bounds, to: nil).width
    }

    /// The sidebar reads top to bottom in `DashboardPage` order, so View-menu ⌘1…⌘8 match what the user sees.
    func testSidebarListsPagesInTheViewMenuShortcutOrder() {
        let controller = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: nil)
        let window = try! XCTUnwrap(controller.window)
        defer { window.close() }
        controller.showWindow(nil)
        settle(window)

        var cells: [NSTableCellView] = []
        collectNavigationCells(in: window.contentView, into: &cells)
        let listed = cells
            .sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
            .compactMap { $0.identifier?.rawValue }
        XCTAssertEqual(listed, DashboardPage.allCases.map { "navigation.item.\($0.rawValue)" })
    }

    /// Process menu actions must reach the Processes page while focus is in the sidebar, not only inside its table.
    func testProcessActionsReachTheProcessesPageFromTheSidebarAndNotFromOtherPages() {
        let controller = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: nil)
        let window = try! XCTUnwrap(controller.window)
        defer { window.close() }
        controller.showWindow(nil)
        controller.root.select(.processes)
        settle(window)
        let processes = try! XCTUnwrap(controller.root.currentPageController as? ProcessesViewController)

        let sidebarOutline = try! XCTUnwrap(firstOutlineView(in: controller.root.sidebar.view))
        XCTAssertTrue(window.makeFirstResponder(sidebarOutline))
        XCTAssertTrue(window.firstResponder === sidebarOutline)

        let processActions: [Selector] = [
            #selector(ProcessesViewController.quitSelectedProcess(_:)),
            #selector(ProcessesViewController.forceQuitSelectedProcess(_:)),
            #selector(ProcessesViewController.showSelectedProcessInDetails(_:)),
            #selector(ProcessesViewController.inspectSelectedProcess(_:)),
            #selector(ProcessesViewController.revealSelectedProcess(_:)),
            #selector(ProcessesViewController.copySelectedPath(_:))
        ]
        for action in processActions {
            XCTAssertTrue(actionTarget(action, from: window) === processes, "\(action) should reach Processes from the sidebar")
        }
        XCTAssertNil(controller.supplementalTarget(forAction: NSSelectorFromString("copy:"), sender: nil),
                     "Unrelated actions must not be forwarded to the Processes page")

        controller.root.select(.settings)
        settle(window)
        XCTAssertNil(actionTarget(#selector(ProcessesViewController.quitSelectedProcess(_:)), from: window),
                     "Quit Process must not be forwarded while another page is shown")
    }

    /// Details implements only Quit, Force Quit and Inspect; Processes-only actions and every other page get nothing.
    func testDetailsReceivesOnlyQuitForceQuitAndInspectFromTheProcessMenu() throws {
        let controller = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: nil)
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        controller.showWindow(nil)
        controller.root.select(.details)
        settle(window)
        let details = try XCTUnwrap(controller.root.currentPageController as? DetailsViewController)
        let sidebarOutline = try XCTUnwrap(firstOutlineView(in: controller.root.sidebar.view))
        XCTAssertTrue(window.makeFirstResponder(sidebarOutline))

        let forwarded: [Selector] = [
            #selector(ProcessesViewController.quitSelectedProcess(_:)),
            #selector(ProcessesViewController.forceQuitSelectedProcess(_:)),
            #selector(ProcessesViewController.inspectSelectedProcess(_:))
        ]
        for action in forwarded {
            XCTAssertTrue(actionTarget(action, from: window) === details, "\(action) should reach Details")
        }
        let processesOnly: [Selector] = [
            #selector(ProcessesViewController.showSelectedProcessInDetails(_:)),
            #selector(ProcessesViewController.revealSelectedProcess(_:)),
            #selector(ProcessesViewController.copySelectedPath(_:))
        ]
        for action in processesOnly {
            XCTAssertFalse(details.responds(to: action), "Details must not publicly implement \(action)")
            XCTAssertNil(actionTarget(action, from: window), "\(action) must not reach Details")
        }

        for page in DashboardPage.allCases where page != .processes && page != .details {
            controller.root.select(page)
            settle(window)
            for action in forwarded + processesOnly {
                XCTAssertNil(actionTarget(action, from: window), "\(action) must not be forwarded on \(page)")
            }
        }
    }

    // MARK: Find (Edit menu, ⌘F)

    func testEditMenuFindOwnsCommandFAndProcessMenuNoLongerHasFindProcess() throws {
        let menu = MainMenu.make()
        let edit = try XCTUnwrap(menu.items.first { $0.title == "Edit" }?.submenu)
        let find = try XCTUnwrap(edit.items.first { $0.action == #selector(MainWindowController.focusPageSearch(_:)) })
        XCTAssertEqual(find.title, "Find")
        XCTAssertEqual(find.keyEquivalent, "f")
        XCTAssertEqual(find.keyEquivalentModifierMask, [.command])
        XCTAssertNil(find.target, "Find must travel the responder chain to the window controller")
        let selectAll = try XCTUnwrap(edit.items.firstIndex { $0.title == "Select All" })
        XCTAssertTrue(edit.items[selectAll + 1].isSeparatorItem)
        XCTAssertEqual(edit.items.firstIndex(of: find), selectAll + 2)

        let process = try XCTUnwrap(menu.items.first { $0.title == "Process" }?.submenu)
        XCTAssertNil(process.items.first { $0.title == "Find Process" })
        XCTAssertFalse(process.items.first?.isSeparatorItem ?? false, "Removing Find Process must not leave a leading separator")

        let commandF = allMenuItems(in: menu).filter { $0.keyEquivalent == "f" && $0.keyEquivalentModifierMask == [.command] }
        XCTAssertEqual(commandF.count, 1, "⌘F must belong to Find alone")
        XCTAssertTrue(commandF.first === find)
    }

    func testFindIsEnabledOnlyOnPagesWithASearchField() throws {
        let controller = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: nil)
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        controller.showWindow(nil)
        let find = try makeFindMenuItem()
        let withSearch: Set<DashboardPage> = [.processes, .details, .history, .startup, .services, .users]
        XCTAssertEqual(DashboardPage.allCases.count, 8, "A new page needs a Find decision")
        for page in DashboardPage.allCases {
            controller.root.select(page)
            settle(window)
            XCTAssertEqual(controller.validateUserInterfaceItem(find), withSearch.contains(page), "Find on \(page)")
            XCTAssertEqual(searchItem(in: window) != nil, withSearch.contains(page), "search item on \(page)")
        }
    }

    func testFindDoesNothingOnPagesWithoutASearchField() throws {
        let controller = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: nil)
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        controller.showWindow(nil)
        for page in [DashboardPage.performance, .settings] {
            controller.root.select(page)
            settle(window)
            let sidebarOutline = try XCTUnwrap(firstOutlineView(in: controller.root.sidebar.view))
            XCTAssertTrue(window.makeFirstResponder(sidebarOutline))
            controller.focusPageSearch(nil)
            settle(window)
            XCTAssertTrue(window.firstResponder === sidebarOutline, "Find must not move focus on \(page)")
        }
    }

    func testFindFocusesTheSearchFieldOnEverySearchPageFromTheSidebar() throws {
        let controller = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: nil)
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        controller.showWindow(nil)
        let sidebarOutline = try XCTUnwrap(firstOutlineView(in: controller.root.sidebar.view))
        for page in [DashboardPage.processes, .details, .history, .startup, .services, .users] {
            controller.root.select(page)
            settle(window)
            XCTAssertTrue(window.makeFirstResponder(sidebarOutline))
            XCTAssertTrue(actionTarget(#selector(MainWindowController.focusPageSearch(_:)), from: window) === controller,
                          "Find must reach the window controller from the sidebar on \(page)")
            let item = try XCTUnwrap(searchItem(in: window), "\(page) search item")
            controller.focusPageSearch(nil)
            settle(window)
            XCTAssertTrue(isEditing(item.searchField, in: window), "Find should focus the \(page) search field")
        }
    }

    func testFindFocusesTheSearchFieldWhileATableHasFocus() throws {
        let controller = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: nil)
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        controller.showWindow(nil)
        for page in [DashboardPage.processes, .details] {
            controller.root.select(page)
            settle(window)
            let pageView = try XCTUnwrap(controller.root.currentPageController?.view)
            let table = try XCTUnwrap(firstTableView(in: pageView), "\(page) table")
            XCTAssertTrue(window.makeFirstResponder(table))
            XCTAssertTrue(actionTarget(#selector(MainWindowController.focusPageSearch(_:)), from: window) === controller,
                          "A table must not swallow Find on \(page)")
            controller.focusPageSearch(nil)
            settle(window)
            let item = try XCTUnwrap(searchItem(in: window))
            XCTAssertTrue(isEditing(item.searchField, in: window), "Find should focus the \(page) search field")
        }
    }

    func testFindTargetsTheCurrentPageAfterThePageChanges() throws {
        let controller = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: nil)
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        controller.showWindow(nil)
        controller.root.select(.processes)
        settle(window)
        let processesField = try XCTUnwrap(searchItem(in: window)).searchField
        controller.root.select(.details)
        settle(window)
        let detailsItem = try XCTUnwrap(searchItem(in: window))
        XCTAssertFalse(detailsItem.searchField === processesField)
        XCTAssertEqual(detailsItem.searchField.accessibilityIdentifier(), "details.search")

        controller.focusPageSearch(nil)
        settle(window)
        XCTAssertTrue(isEditing(detailsItem.searchField, in: window))
        XCTAssertFalse(isEditing(processesField, in: window), "The detached Processes field must not be focused")

        controller.root.select(.performance)
        settle(window)
        XCTAssertNil(searchItem(in: window), "A page without search leaves no stale search item")
        XCTAssertFalse(controller.validateUserInterfaceItem(try makeFindMenuItem()))
    }

    func testFindExpandsACollapsedSearchItemAtMinimumWindowWidth() throws {
        let controller = MainWindowController(dependencies: makeDependencies(), frameAutosaveName: nil)
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        controller.showWindow(nil)
        window.setContentSize(MainWindowController.minimumContentSize)
        for page in [DashboardPage.processes, .details, .history, .startup, .services, .users] {
            controller.root.select(page)
            settle(window)
            controller.focusPageSearch(nil)
            settle(window)
            let item = try XCTUnwrap(searchItem(in: window))
            XCTAssertTrue(isEditing(item.searchField, in: window), "Find should focus the \(page) field at minimum width")
        }
    }

    // MARK: Shell menus and sampling controls

    func testViewMenuSamplingItemsHaveShortcutsAndOneRefreshItemPerInterval() throws {
        let view = try XCTUnwrap(MainMenu.make().items.first { $0.title == "View" }?.submenu)
        let pause = try XCTUnwrap(menuItem(action: #selector(MainWindowController.toggleSampling(_:)), in: view))
        XCTAssertEqual(pause.title, "Pause Sampling")
        XCTAssertEqual(pause.keyEquivalent, "p")
        XCTAssertEqual(pause.keyEquivalentModifierMask, [.command, .option])

        let refresh = try XCTUnwrap(view.items.first { $0.title == "Refresh Interval" }?.submenu)
        XCTAssertEqual(refresh.items.map(\.title), MonitoringInterval.allCases.map(SamplingControls.longTitle))
        XCTAssertEqual(refresh.items.map(\.tag), Array(0..<MonitoringInterval.allCases.count))
        XCTAssertTrue(refresh.items.allSatisfy { $0.action == #selector(MainWindowController.setRefreshInterval(_:)) })
    }

    func testProcessMenuInspectUsesOptionCommandIAndNoOtherItemTakesTheNewShortcuts() throws {
        let menu = MainMenu.make()
        let process = try XCTUnwrap(menu.items.first { $0.title == "Process" }?.submenu)
        let inspect = try XCTUnwrap(menuItem(action: #selector(ProcessesViewController.inspectSelectedProcess(_:)), in: process))
        XCTAssertEqual(inspect.title, "Inspect…")
        XCTAssertEqual(inspect.keyEquivalent, "i")
        XCTAssertEqual(inspect.keyEquivalentModifierMask, [.command, .option])

        let items = allMenuItems(in: menu)
        let optionCommandP = items.filter { $0.keyEquivalent == "p" && $0.keyEquivalentModifierMask == [.command, .option] }
        let optionCommandI = items.filter { $0.keyEquivalent == "i" && $0.keyEquivalentModifierMask == [.command, .option] }
        XCTAssertEqual(optionCommandP.count, 1, "⌥⌘P must belong to Pause Sampling alone")
        XCTAssertEqual(optionCommandI.count, 1, "⌥⌘I must belong to Inspect alone")
    }

    func testToggleSamplingFlipsThePauseStateAndPostsSamplingStateChanged() {
        let (dependencies, store) = makeShellDependencies()
        let controller = MainWindowController(dependencies: dependencies, frameAutosaveName: nil)
        defer { controller.window?.close() }
        let posted = NotificationCounter()
        let observer = NotificationCenter.default.addObserver(forName: .samplingStateDidChange, object: nil, queue: nil) { _ in
            posted.value += 1
        }
        addTeardownBlock { NotificationCenter.default.removeObserver(observer) }

        let pause = NSMenuItem(title: "Pause Sampling", action: #selector(MainWindowController.toggleSampling(_:)), keyEquivalent: "p")
        XCTAssertFalse(store.isPaused)
        XCTAssertTrue(controller.validateUserInterfaceItem(pause))
        XCTAssertEqual(pause.title, "Pause Sampling")

        controller.toggleSampling(nil)
        XCTAssertTrue(store.isPaused)
        XCTAssertEqual(posted.value, 1)
        XCTAssertTrue(controller.validateUserInterfaceItem(pause))
        XCTAssertEqual(pause.title, "Resume Sampling")

        controller.toggleSampling(nil)
        XCTAssertFalse(store.isPaused)
        XCTAssertEqual(posted.value, 2)
        XCTAssertTrue(controller.validateUserInterfaceItem(pause))
        XCTAssertEqual(pause.title, "Pause Sampling")
    }

    func testRefreshIntervalItemsSetTheStoreIntervalAndCheckTheCurrentOne() throws {
        let defaults = UserDefaults.standard
        let key = SamplingControls.refreshIntervalDefaultsKey
        let priorInterval = defaults.object(forKey: key)
        addTeardownBlock {
            if let priorInterval { defaults.set(priorInterval, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        let (dependencies, store) = makeShellDependencies()
        let controller = MainWindowController(dependencies: dependencies, frameAutosaveName: nil)
        defer { controller.window?.close() }
        let refresh = try XCTUnwrap(MainMenu.make().items.first { $0.title == "View" }?.submenu?
            .items.first { $0.title == "Refresh Interval" }?.submenu)
        store.setInterval(.oneSecond)

        let twoSeconds = refresh.items[2]
        XCTAssertTrue(controller.validateUserInterfaceItem(twoSeconds))
        XCTAssertEqual(twoSeconds.state, .off)
        XCTAssertTrue(controller.validateUserInterfaceItem(refresh.items[1]))
        XCTAssertEqual(refresh.items[1].state, .on)

        controller.setRefreshInterval(twoSeconds)
        XCTAssertEqual(store.interval, .twoSeconds)
        XCTAssertEqual(defaults.double(forKey: key), MonitoringInterval.twoSeconds.rawValue)
        XCTAssertTrue(controller.validateUserInterfaceItem(twoSeconds))
        XCTAssertEqual(twoSeconds.state, .on)
        XCTAssertTrue(controller.validateUserInterfaceItem(refresh.items[1]))
        XCTAssertEqual(refresh.items[1].state, .off)
    }

    func testShowProcessInProcessesOpensThePageAndSelectsTheExactIdentity() throws {
        let (dependencies, store) = makeShellDependencies()
        let controller = MainWindowController(dependencies: dependencies, frameAutosaveName: nil)
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        controller.showWindow(nil)
        controller.root.select(.details)
        settle(window)
        let renderer = try XCTUnwrap(store.latestSnapshot?.processes.first { $0.id.pid == 411 })

        controller.root.showProcessInProcesses(renderer.id)
        settle(window)

        let processes = try XCTUnwrap(controller.root.currentPageController as? ProcessesViewController)
        let identity = try XCTUnwrap(view(withIdentifier: "process.selection.identity", in: processes.view) as? NSTextField)
        XCTAssertTrue(identity.accessibilityLabel()?.contains("PID 411,") == true)
    }

    func testAlwaysOnTopTogglesWindowLevelMenuValidationAndDefaultsOutsideFixtureMode() throws {
        let defaults = UserDefaults.standard
        let key = MainWindowController.alwaysOnTopDefaultsKey
        let prior = defaults.object(forKey: key)
        defaults.removeObject(forKey: key)
        addTeardownBlock {
            if let prior { defaults.set(prior, forKey: key) } else { defaults.removeObject(forKey: key) }
        }

        // Non-fixture mode persists Window > Always on Top across launches.
        let configuration = FixtureConfiguration(arguments: [])
        let store = FixtureMonitoringStore(configuration: configuration)
        let nonFixtureDependencies = AppDependencies(
            monitoringStore: store,
            processActions: FixtureProcessActioner(configuration: configuration),
            integrations: UnavailableSystemIntegrationAPI(),
            fixtureMode: false
        )
        let first = MainWindowController(dependencies: nonFixtureDependencies, frameAutosaveName: nil)
        let firstWindow = try XCTUnwrap(first.window)
        defer { firstWindow.close() }

        let viewMenu = try XCTUnwrap(MainMenu.make().items.first { $0.title == "View" }?.submenu)
        let menuItem = try XCTUnwrap(menuItem(action: #selector(MainWindowController.toggleAlwaysOnTop(_:)), in: viewMenu))
        XCTAssertEqual(menuItem.keyEquivalent, "t")
        XCTAssertEqual(menuItem.keyEquivalentModifierMask, [.command, .option])

        XCTAssertFalse(first.isAlwaysOnTop)
        XCTAssertEqual(firstWindow.level, .normal)
        XCTAssertTrue(first.validateUserInterfaceItem(menuItem))
        XCTAssertEqual(menuItem.state, .off)

        first.toggleAlwaysOnTop(menuItem)
        XCTAssertTrue(first.isAlwaysOnTop)
        XCTAssertEqual(firstWindow.level, .floating)
        XCTAssertTrue(defaults.bool(forKey: key))
        XCTAssertTrue(first.validateUserInterfaceItem(menuItem))
        XCTAssertEqual(menuItem.state, .on)

        // New non-fixture controller restores the persisted floating level.
        let restored = MainWindowController(dependencies: nonFixtureDependencies, frameAutosaveName: nil)
        let restoredWindow = try XCTUnwrap(restored.window)
        defer { restoredWindow.close() }
        XCTAssertTrue(restored.isAlwaysOnTop)
        XCTAssertEqual(restoredWindow.level, .floating)

        // Fixture mode ignores and never mutates the user default.
        let (fixtureDependencies, _) = makeShellDependencies()
        let fixtureController = MainWindowController(dependencies: fixtureDependencies, frameAutosaveName: nil)
        let fixtureWindow = try XCTUnwrap(fixtureController.window)
        defer { fixtureWindow.close() }
        XCTAssertFalse(fixtureController.isAlwaysOnTop)
        XCTAssertEqual(fixtureWindow.level, .normal)
        fixtureController.toggleAlwaysOnTop(menuItem)
        XCTAssertTrue(fixtureController.isAlwaysOnTop)
        XCTAssertTrue(defaults.bool(forKey: key))

        restored.toggleAlwaysOnTop(menuItem)
        XCTAssertFalse(restored.isAlwaysOnTop)
        XCTAssertEqual(restoredWindow.level, .normal)
        XCTAssertFalse(defaults.bool(forKey: key))
    }

    private final class NotificationCounter: @unchecked Sendable {
        var value = 0
    }

    private func makeShellDependencies() -> (AppDependencies, FixtureMonitoringStore) {
        let configuration = FixtureConfiguration(arguments: [])
        let store = FixtureMonitoringStore(configuration: configuration)
        let dependencies = AppDependencies(
            monitoringStore: store,
            processActions: FixtureProcessActioner(configuration: configuration),
            integrations: UnavailableSystemIntegrationAPI(),
            fixtureMode: true
        )
        return (dependencies, store)
    }

    private func allMenuItems(in menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { item -> [NSMenuItem] in
            [item] + (item.submenu.map { allMenuItems(in: $0) } ?? [])
        }
    }

    private func menuItem(action: Selector, in menu: NSMenu) -> NSMenuItem? {
        allMenuItems(in: menu).first { $0.action == action }
    }

    private func view(withIdentifier identifier: String, in root: NSView) -> NSView? {
        if root.accessibilityIdentifier() == identifier { return root }
        for subview in root.subviews {
            if let found = view(withIdentifier: identifier, in: subview) { return found }
        }
        return nil
    }

    /// Mirrors AppKit's lookup for a nil-target action: each responder answers if it implements the action,
    /// otherwise it may supply a target through `supplementalTarget(forAction:sender:)`.
    private func actionTarget(_ action: Selector, from window: NSWindow) -> AnyObject? {
        var responder: NSResponder? = window.firstResponder
        while let current = responder {
            if current.responds(to: action) { return current }
            if let supplied = current.supplementalTarget(forAction: action, sender: nil) as AnyObject? {
                return supplied
            }
            responder = current.nextResponder
        }
        return nil
    }

    private func makeFindMenuItem() throws -> NSMenuItem {
        let edit = try XCTUnwrap(MainMenu.make().items.first { $0.title == "Edit" }?.submenu)
        return try XCTUnwrap(edit.items.first { $0.action == #selector(MainWindowController.focusPageSearch(_:)) })
    }

    /// The search item among the window toolbar's current items, as the user sees it.
    private func searchItem(in window: NSWindow) -> NSSearchToolbarItem? {
        window.toolbar?.items.compactMap { $0 as? NSSearchToolbarItem }.first
    }

    /// True when the field, or the field editor it is using, is the window's first responder.
    private func isEditing(_ field: NSSearchField, in window: NSWindow) -> Bool {
        window.firstResponder === field || (window.firstResponder as? NSText)?.delegate === field
    }

    private func firstTableView(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for subview in view.subviews {
            if let found = firstTableView(in: subview) { return found }
        }
        return nil
    }

    private func firstOutlineView(in view: NSView?) -> NSOutlineView? {
        guard let view else { return nil }
        if let outline = view as? NSOutlineView { return outline }
        for subview in view.subviews {
            if let found = firstOutlineView(in: subview) { return found }
        }
        return nil
    }

    private func collectNavigationCells(in view: NSView?, into cells: inout [NSTableCellView]) {
        guard let view else { return }
        if let cell = view as? NSTableCellView, cell.identifier?.rawValue.hasPrefix("navigation.item.") == true {
            cells.append(cell)
        }
        for subview in view.subviews {
            collectNavigationCells(in: subview, into: &cells)
        }
    }

    /// Runs the same frame-preserving interactions the app performs: sidebar selection, menu navigation, and appearance.
    private func assertFrameSurvivesInteractions(_ controller: MainWindowController, expected: NSRect) {
        let window = try! XCTUnwrap(controller.window)
        for page in DashboardPage.allCases {
            controller.root.select(page)
            settle(window)
            XCTAssertEqual(window.frame, expected, "Sidebar selection of \(page) changed the window frame.")
        }

        for (index, page) in DashboardPage.allCases.enumerated() {
            let menuItem = NSMenuItem()
            menuItem.tag = index
            controller.showPage(menuItem)
            settle(window)
            XCTAssertEqual(window.frame, expected, "Menu navigation to \(page) changed the window frame.")
        }

        let appearances: [(name: String, appearance: NSAppearance?)] = [
            ("light", NSAppearance(named: .aqua)),
            ("dark", NSAppearance(named: .darkAqua)),
            ("system", nil)
        ]
        for (value, appearance) in appearances {
            NSApp.appearance = appearance
            settle(window)
            XCTAssertEqual(window.frame, expected, "Switching to \(value) appearance changed the window frame.")
        }
    }

    private func settle(_ window: NSWindow) {
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }

    private func makeDependencies() -> AppDependencies {
        let configuration = FixtureConfiguration(arguments: [])
        return AppDependencies(
            monitoringStore: FixtureMonitoringStore(configuration: configuration),
            processActions: FixtureProcessActioner(configuration: configuration),
            integrations: UnavailableSystemIntegrationAPI(),
            fixtureMode: true
        )
    }

    private static func clearSavedFrame(_ name: String) {
        UserDefaults.standard.removeObject(forKey: "NSWindow Frame \(name)")
    }
}
