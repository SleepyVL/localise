import Foundation

//The wait between updates of a reply, so drawing does not take processor time from the engine
enum LivePace
{
    static let QUICKEST = 0.08 //Seconds
    static let SLOWEST = 0.25
    static let SHARE = 0.1

    static func next(spent: Double) -> Double
    {
        guard spent.isFinite else { return QUICKEST }
        return min(max(spent / SHARE, QUICKEST), SLOWEST)
    }

    //Processor time, so a busy Mac does not count as a slow window
    @MainActor
    static func mainThreadTime() -> Double
    {
        Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000_000
    }
}
