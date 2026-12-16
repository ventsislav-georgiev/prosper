// Owns the menu-bar Calendar end to end: the NSStatusItem with its SwiftUI
// icon (day badge / outline / glyph / custom pattern), the transient popover
// with the Itsycal-style month grid + agenda, day-change/wake observers plus a
// minute tick (only while a time-bearing custom pattern is shown), and the
// EventKit fetch orchestration. Gated by the com.prosper.calendar system
// extension (ships default-disabled): `extLive` is set by AppDelegate at launch
// and on every extension toggle; `reload()` brings the feature up or tears it
// fully down — a disabled install never touches EventKit at all.

import AppKit
import ProsperEngineKernel
import Combine
import SwiftUI

extension Notification.Name {
    /// Posted by the settings pane when the calendar style changes.
    static let calendarBarConfigChanged = Notification.Name("calendarBarConfigChanged")
}

/// Shared observable state for the menu-bar icon + popup. The controller pushes
/// style/date/event changes here; all hosted SwiftUI views observe this one
/// object so the icon and any open popup redraw together.
@MainActor
final class CalendarBarStore: ObservableObject {
    @Published var style: CalendarBarStyle
    @Published var today: Date
    @Published var now: Date          // minute-tick for time-bearing patterns
    @Published var monthAnchor: Date  // any date inside the displayed month
    @Published var selectedDay: Date {
        // Back to the list when the user picks another day.
        didSet { if selectedDay != oldValue { detailEventID = nil } }
    }
    @Published var eventsByDay: [Date: [CalendarEventInfo]] = [:] {
        // #928: a refetch that no longer has the open event closes its detail, unless the event
        // only changed its identifier (moved calendar, server sync): see sameEventID.
        didSet {
            if let id = detailEventID, detailEvent == nil {
                detailEventID = Self.sameEventID(id, was: oldValue, now: eventsByDay)
            }
        }
    }
    @Published var pinned = false     // popover survives focus loss while set
    @Published var accessGranted = CalendarEventCenter.authorized
    /// #928: the open event detail's id. Held here, not in the popup's @State, because Themed
    /// rebuilds the popup's subtree on a theme switch and a pinned popup stays open through one.
    @Published var detailEventID: String?

    var calendar = Calendar.autoupdatingCurrent

    /// The open detail's event, looked up in the fetched events: nil when none is open or it is gone.
    var detailEvent: CalendarEventInfo? {
        guard let id = detailEventID else { return nil }
        return eventsByDay.values.lazy.flatMap { $0 }.first { $0.id == id }
    }

    /// #928 N928-a: the new id of the event `id` named in `old` when that id is gone from `new`.
    /// Same day, title, start, end and all-day flag, and exactly ONE such event in the day's old
    /// list (the open one: a pre-existing twin is never taken for it) and exactly ONE in the new
    /// list; zero or two or more give nil (the detail closes: never a guess between two).
    nonisolated static func sameEventID(_ id: String, was old: [Date: [CalendarEventInfo]],
                                        now new: [Date: [CalendarEventInfo]]) -> String? {
        guard let (day, open) = old.lazy.compactMap({ entry in entry.value.first { $0.id == id }.map { (entry.key, $0) } }).first
        else { return nil }
        let same = { (e: CalendarEventInfo) in
            e.title == open.title && e.startDate == open.startDate && e.endDate == open.endDate
                && e.isAllDay == open.isAllDay
        }
        guard (old[day] ?? []).filter(same).count == 1 else { return nil }
        let hits = (new[day] ?? []).filter(same)
        return hits.count == 1 ? hits.first?.id : nil
    }

    init(style: CalendarBarStyle) {
        self.style = style
        let start = Calendar.autoupdatingCurrent.startOfDay(for: Date())
        today = start
        now = Date()
        monthAnchor = start
        selectedDay = start
    }

    /// Colors for the event dots under a day cell (max 3, Itsycal rule).
    /// Colored mode: one dot per distinct calendar. Plain mode: empty array —
    /// the cell draws a single text-colored dot when the day has events.
    func dotColors(for day: Date) -> [RGBAColor] {
        guard let events = eventsByDay[day], !events.isEmpty else { return [] }
        guard style.useColoredDots else { return [] }
        var seen: Set<String> = []
        var colors: [RGBAColor] = []
        for e in events where !seen.contains(e.calendarID) {
            seen.insert(e.calendarID)
            colors.append(e.color)
            if colors.count == 3 { break }
        }
        return colors
    }

    func hasEvents(on day: Date) -> Bool { !(eventsByDay[day]?.isEmpty ?? true) }
}

@MainActor
final class CalendarBarController {
    static let shared = CalendarBarController()

    /// Whether the calendar extension is enabled + trusted. Set by AppDelegate
    /// at launch and from onEnabledChanged — same gate shape as MenuBarManager.
    var extLive = false

    /// Opens the Settings window (wired by AppDelegate; the controller has no
    /// AppDelegate reference of its own).
    var openSettingsHandler: (() -> Void)?

    private let store = CalendarBarStore(style: CalendarBarStyleStore.load())
    private let eventCenter = CalendarEventCenter()
    private var item: NSStatusItem?
    private var host: NSHostingView<CalendarIconWidget>?
    private lazy var popover: NSPopover = {
        let p = NSPopover()
        p.behavior = .transient
        p.animates = false
        p.delegate = popoverDelegate
        return p
    }()
    private lazy var popoverDelegate = CalendarPopoverDelegate { [weak self] in
        guard let self else { return }
        self.updateOutsideClickMonitor()
        if !self.popover.isShown { self.expanded.cancelSessions() }   // #197: we closed → end the session
        // Drop the hosting controller once truly closed so the SwiftUI view
        // deallocs (idle-CPU teardown rule — a closed-but-alive hosting view
        // keeps rendering). Deferred + re-guarded to survive reshow races.
        if !self.popover.isShown {
            DispatchQueue.main.async {
                if !self.popover.isShown { self.popover.contentViewController = nil }
            }
        }
    }
    /// #149: shared outside-click dismisser (window-owner rule); a pinned popover never closes.
    private lazy var outsideClick = PopoverOutsideClickDismisser(
        popover: popover, canDismiss: { [weak self] in !(self?.store.pinned ?? false) },
        systemOwnedFrames: { [weak self] p in self?.expanded.itemFrames(at: p) ?? [] })
    /// #197: macOS 27 opens/closes through the status item's session. Pinned =
    /// outside any session: pinning (or opening pinned) cancels it, and the
    /// didEnd that follows — or one from another status menu opening — keeps
    /// the window. A click on the icon then begins a new session on a shown
    /// popover, which `togglePopup` reads as close, exactly as below 27.
    private lazy var expanded = ExpandedInterfaceBridge(
        begin: { [weak self] _ in self?.togglePopup() },
        end: { [weak self] _ in
            guard let self, ExpandedInterfacePolicy.hidesOnEnd(pinned: store.pinned,
                                                                showingThisItem: popover.isShown)
            else { return }
            popover.performClose(nil)
        }, hostSlots: { ExpandedInterfaceBridge.liveHostSlots() })   // #978
    private var minuteTimer: DispatchSourceTimer?
    /// Process-lifetime observers; the controller is a singleton, never removed.
    private var configObserver: NSObjectProtocol?
    private var dayChangeObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var selectionObserver: AnyCancellable?
    private var lastIconWidthKey = ""

    private init() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .calendarBarConfigChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        // Midnight rollover. A mach-time DispatchSourceTimer pauses during
        // sleep, so a Mac asleep over midnight kept showing yesterday until the
        // timer finally fired hours late. NSCalendarDayChanged covers midnight,
        // a wake that crossed midnight, and timezone/clock changes.
        dayChangeObserver = NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rollToToday() }
        }
        // Wake also re-syncs `now` so a time-bearing pattern doesn't show the
        // pre-sleep minute until its next tick.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rollToToday() }
        }
        eventCenter.onStoreChanged = { [weak self] in self?.refetch() }
        // Agenda is anchored to the selected day — refetch when it moves so the
        // span past the visible grid has events. receive(on:) defers past the
        // @Published willSet so refetch reads the NEW value.
        selectionObserver = store.$selectedDay.removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refetch() }
    }

    /// Bring the feature to match extension state + style. Idempotent — called
    /// at launch, on extension toggle, and on every settings change.
    func reload() {
        store.style = CalendarBarStyleStore.load()
        guard extLive else { teardown(); return }

        if !CalendarEventCenter.authorized {
            // First enable: request the TCC grant now so the popup has data.
            // The status item still appears immediately; events fill in on grant.
            eventCenter.requestAccess { [weak self] granted in
                self?.store.accessGranted = granted
                if granted { self?.refetch() }
            }
        }

        syncItem()
        rollToToday()
        syncMinuteTimer()
        refetch()
    }

    // MARK: - Status item

    private func syncItem() {
        if item == nil {
            let item = ProsperStatusItems.bar.statusItem(withLength: NSStatusItem.variableLength)
            item.autosaveName = "ProsperCalendar"
            // .content: stays in the menubar-management ordering/preview set.
            ProsperStatusItems.register(item, role: .content, name: "Calendar")
            if let button = item.button {
                let host = NSHostingView(rootView: CalendarIconWidget(store: store))
                host.translatesAutoresizingMaskIntoConstraints = false
                button.addSubview(host)
                NSLayoutConstraint.activate([
                    host.leadingAnchor.constraint(equalTo: button.leadingAnchor),
                    host.trailingAnchor.constraint(equalTo: button.trailingAnchor),
                    host.topAnchor.constraint(equalTo: button.topAnchor),
                    host.bottomAnchor.constraint(equalTo: button.bottomAnchor),
                ])
                if !expanded.install(on: item) {
                    button.target = self
                    button.action = #selector(itemClicked(_:))
                }
                self.host = host
            }
            self.item = item
        }
        resizeItem()
    }

    /// Width memo keyed on the width-driving text — a `length` write relayouts
    /// the whole menu bar, so only write when the rendered text actually moved.
    private func resizeItem() {
        guard let item, let host else { return }
        let key = CalendarIconWidget.widthKey(style: store.style, today: store.today,
                                              now: store.now, calendar: store.calendar)
            + "|\(ThemeRuntime.scale)"
        guard key != lastIconWidthKey else { return }
        lastIconWidthKey = key
        host.layoutSubtreeIfNeeded()
        let w = host.fittingSize.width
        if w > 0, abs(item.length - w) > 0.5 { item.length = w }
    }

    @objc private func itemClicked(_ sender: NSStatusBarButton) {
        // #149: the outside-click monitor already closed us on this very click
        // (the menu bar is WindowServer's, not ours) — don't reopen. Here and not
        // in togglePopup: the keyboard shortcut path never involves the monitor.
        if outsideClick.dismissed(by: NSApp.currentEvent) { return }
        togglePopup()
    }

    /// Toggle the popup — the status-item click (and its macOS 27 session begin). The
    /// rebindable global shortcut has its own `toggleFromShortcut` (#1113).
    func togglePopup() {
        if popover.isShown { popover.performClose(nil); return }
        showPopup()
    }

    /// #1113: the hotkey follows WindowToggle's rule: closed opens, shown but not key (a pinned popup
    /// the user clicked away from) becomes key again, key closes.
    func toggleFromShortcut() {
        let win = popupWindow()
        WindowToggle.apply(win, open: { shortcutEffect(.open, win) }, focus: { shortcutEffect(.focus, win) },
                           close: { shortcutEffect(.close, win) })
    }

    // Seams (#1113): the hotkey's read (the shown popover's window, nil while closed) and its effects,
    // so a test needs no status item and shows no popover.
    lazy var popupWindow: () -> NSWindow? = { [unowned self] in
        self.popover.isShown ? self.popover.contentViewController?.view.window : nil
    }
    lazy var shortcutEffect: (WindowToggle.Effect, NSWindow?) -> Void = { [unowned self] effect, win in
        switch effect {
        case .open: self.showPopup()
        case .focus: win?.makeKey()   // as the open path below: key, without activating the app
        case .close: self.popover.performClose(nil)
        }
    }

    private func showPopup() {
        guard let button = item?.button else { return }
        // #195: click → popover transaction committed.
        let signpost = Perf.signposter.beginInterval("popover.show", id: Perf.signposter.makeSignpostID(), "calendar")
        CATransaction.setCompletionBlock { Perf.signposter.endInterval("popover.show", signpost) }
        // Reset navigation to today on open (Itsycal behaviour), on the list (#928: the detail's
        // id outlives the popup now, so a fresh show closes it as the fresh @State used to).
        store.detailEventID = nil
        store.today = store.calendar.startOfDay(for: Date())
        store.monthAnchor = store.today
        store.selectedDay = store.today
        refetch()
        let popup = CalendarPopupView(
            store: store,
            onMonthChanged: { [weak self] in self?.refetch() },
            onPinChanged: { [weak self] pinned in
                self?.popover.behavior = pinned ? .applicationDefined : .transient
                if pinned { self?.expanded.cancelSessions() }   // #197
                self?.updateOutsideClickMonitor()   // #197: re-arm/disarm outside-click dismisser on pin toggle
            },
            onOpenSettings: { [weak self] in
                self?.popover.performClose(nil)
                self?.openSettingsHandler?()
            },
            onClose: { [weak self] in self?.popover.performClose(nil) },
            onRowsChanged: { [weak self] rows in self?.persistRows(rows) })
        // Themed (#753): a pinned popover outlives a theme switch; ThemeStore re-skins
        // its appearance, and Themed rebuilds the content on the new palette.
        let host = NSHostingController(rootView: Themed { popup })
        // Size the popover to the SwiftUI content BEFORE anchoring — without
        // this the first show anchors a 0×0 popover that then grows offscreen.
        host.sizingOptions = [.preferredContentSize]
        popover.behavior = store.pinned ? .applicationDefined : .transient
        popover.contentViewController = host
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // Accessory-app popover: without key status the first click inside only
        // activates the window and SwiftUI never sees it ("first click on
        // another day does nothing"). Make it key on open.
        host.view.window?.makeKey()
        if store.pinned { expanded.cancelSessions() }   // #197: pinned lives outside a session
    }

    /// Persist a grid-row resize (drag handle) without routing through the pane.
    private func persistRows(_ rows: Int) {
        var style = CalendarBarStyleStore.load()
        style.gridRows = rows
        CalendarBarStyleStore.save(style)
        store.style.gridRows = rows
        refetch()   // more rows = wider visible range
    }

    /// Outside-click dismisser: as an LSUIElement accessory app the transient
    /// popover doesn't reliably see dismissing clicks on the desktop, so close
    /// explicitly. #149: clicks on our own windows are kept by owner pid —
    /// macOS 27 delivers them to the global monitor too. Skipped while pinned.
    private func updateOutsideClickMonitor() {
        outsideClick.setArmed(popover.isShown && !store.pinned)
    }

    // MARK: - Timers

    /// Re-anchor "today"/`now` and re-render — midnight, wake, timezone/clock
    /// change, and `reload()`.
    private func rollToToday() {
        guard extLive, item != nil else { return }
        store.now = Date()
        let day = store.calendar.startOfDay(for: Date())
        if store.today != day {
            store.today = day
            refetch()
        }
        resizeItem()
    }

    /// A per-minute tick only while a custom pattern renders time fields —
    /// day-number modes never pay a timer. Second-precision patterns are
    /// deliberately ticked per-minute too (a menu-bar seconds clock is out of
    /// scope; the field still shows, just updates once a minute).
    private func syncMinuteTimer() {
        let needsTick = store.style.iconMode == .pattern
            && CalendarIconWidget.patternHasTimeFields(store.style.datetimePattern)
        if needsTick {
            guard minuteTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: .main)
            let toNextMinute = 60 - Date().timeIntervalSince1970
                .truncatingRemainder(dividingBy: 60)
            timer.schedule(deadline: .now() + toNextMinute, repeating: 60, leeway: .seconds(1))
            timer.setEventHandler { [weak self] in
                self?.store.now = Date()
                self?.resizeItem()
            }
            timer.resume()
            minuteTimer = timer
        } else {
            minuteTimer?.cancel()
            minuteTimer = nil
        }
    }

    // MARK: - Events

    /// Fetch the union of the visible grid and the agenda span in one go.
    /// Whole-range refetch on every navigation — an EventKit month query is
    /// single-digit milliseconds and runs off-main; the Itsycal-style
    /// incremental Julian cache is an upgrade path if it ever shows up in a
    /// profile.
    private func refetch() {
        guard extLive, CalendarEventCenter.authorized else { return }
        let calendar = store.calendar
        let style = store.style
        let gridStart = CalendarGridMath.gridStart(
            anchor: store.monthAnchor, firstWeekday: style.resolvedFirstWeekday,
            calendar: calendar)
        let gridEnd = calendar.date(byAdding: .day, value: style.gridRows * 7, to: gridStart)!
        let agendaEnd = calendar.date(byAdding: .day, value: max(style.agendaDays, 1),
                                      to: store.selectedDay)!
        let range = DateInterval(start: min(gridStart, store.selectedDay),
                                 end: max(gridEnd, agendaEnd))
        eventCenter.fetchEvents(range: range,
                                selectedCalendarIDs: style.selectedCalendarIDs,
                                calendar: calendar) { [weak self] byDay in
            self?.store.eventsByDay = byDay
        }
    }

    /// Calendar checklist data for the settings pane.
    func calendarGroups() -> [CalendarSourceGroup] { eventCenter.calendarGroups() }

    /// Settings-pane hook: request access when the user interacts with the
    /// checklist before the first grant.
    func requestAccess(_ completion: @escaping @MainActor (Bool) -> Void) {
        eventCenter.requestAccess { [weak self] granted in
            self?.store.accessGranted = granted
            if granted { self?.refetch() }
            completion(granted)
        }
    }

    private func teardown() {
        minuteTimer?.cancel(); minuteTimer = nil
        if let item { ProsperStatusItems.bar.removeStatusItem(item) }
        item = nil; host = nil
        lastIconWidthKey = ""
        store.eventsByDay = [:]
        if popover.isShown { popover.performClose(nil) }
    }
}

/// Bridges NSPopover open/close to the outside-click monitor + teardown.
private final class CalendarPopoverDelegate: NSObject, NSPopoverDelegate {
    let reconcile: () -> Void
    init(_ reconcile: @escaping () -> Void) { self.reconcile = reconcile }
    func popoverDidShow(_ n: Notification) { reconcile() }
    func popoverDidClose(_ n: Notification) { reconcile() }
}
