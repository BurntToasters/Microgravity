import Foundation

/// Keeps App Nap from throttling the sampling timers while the window is hidden, minimized or covered.
/// A tick later than `CounterDeltaTracker.maximumInterval` becomes a sleep gap in graphs and App History.
/// The activity allows idle system and display sleep, so it never keeps the Mac awake.
@MainActor
final class SamplingActivityGuard {
    typealias Begin = (ProcessInfo.ActivityOptions, String) -> NSObjectProtocol
    typealias End = (NSObjectProtocol) -> Void

    private let begin: Begin
    private let end: End
    private var activity: NSObjectProtocol?

    var isActive: Bool { activity != nil }

    init(begin: @escaping Begin = { ProcessInfo.processInfo.beginActivity(options: $0, reason: $1) },
         end: @escaping End = { ProcessInfo.processInfo.endActivity($0) }) {
        self.begin = begin
        self.end = end
    }

    /// Holds at most one activity while `isSampling` is true and ends it otherwise. Repeating a value does nothing.
    func update(isSampling: Bool) {
        if isSampling {
            guard activity == nil else { return }
            activity = begin(.userInitiatedAllowingIdleSystemSleep, "Microgravity sampling")
        } else if let activity {
            self.activity = nil
            end(activity)
        }
    }
}
