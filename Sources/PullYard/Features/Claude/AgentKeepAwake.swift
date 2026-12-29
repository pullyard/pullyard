import Foundation
import IOKit.ps
import IOKit.pwr_mgt

@Observable
@MainActor
final class AgentKeepAwake {
    static let shared = AgentKeepAwake()

    private(set) var holding = false
    private(set) var busyCount = 0
    @ObservationIgnored private var assertions: [IOPMAssertionID] = []
    @ObservationIgnored private var activity: NSObjectProtocol?

    func update(busy: Int) {
        busyCount = busy
        let want = busy > 0 && (AgentDefaults.shared.keepAwake || PipelineCenter.shared.runsAlone)
        guard want != holding else { return }
        want ? acquire() : release()
    }

    func refresh() {
        update(busy: busyCount)
    }

    var onBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return false }
        return type == kIOPMBatteryPowerKey
    }

    private func acquire() {
        let reason = "PullYard agents are working" as CFString
        for type in ["PreventUserIdleSystemSleep", "PreventSystemSleep"] {
            var id = IOPMAssertionID(0)
            if IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &id) == kIOReturnSuccess {
                assertions.append(id)
            }
        }
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "PullYard agents are working")
        holding = true
    }

    private func release() {
        for id in assertions { IOPMAssertionRelease(id) }
        assertions.removeAll()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        holding = false
    }
}
