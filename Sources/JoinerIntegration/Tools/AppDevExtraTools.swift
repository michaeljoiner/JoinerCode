import Foundation
import JoinerProtocol

// v2 app development tools (UI tree, flows, logs, perf, screenshot studio). Return nil for names this file does not own.
// Implementations live in AppDevUITools.swift (UI, logs, crashes, perf) and AppDevStudioTools.swift (devices, flows, store).
extension JoinerToolRouter {
    func dispatchAppDevExtra(name: String, args a: ToolArgs, session: SessionID?) async throws -> ToolOutput? {
        switch name {
        case "ui_tree": return try await uiTree(a, session)
        case "ui_tap": return try await uiTap(a, session)
        case "ui_type": return try await uiType(a, session)
        case "ui_wait_for": return try await uiWaitFor(a, session)
        case "ui_assert": return try await uiAssert(a, session)
        case "app_logs": return try await appLogs(a, session)
        case "device_appearance": return try await deviceAppearance(a, session)
        case "crash_list": return try await crashList(a, session)
        case "crash_read": return try await crashRead(a, session)
        case "perf_trace": return try await perfTrace(a, session)
        case "emu_snapshot": return try await emuSnapshot(a)
        case "emu_animations": return try await emuAnimations(a)
        case "emu_rotate": return try await emuRotate(a)
        case "emu_record": return try await emuRecord(a, session)
        case "sim_home": return try await simHome(a)
        case "sim_clone": return try await simClone(a)
        case "sim_erase": return try await simErase(a)
        case "sim_golden": return try await simGolden(a, session)
        case "flow_list": return try await flowList(a, session)
        case "flow_run": return try await flowRun(a, session)
        case "flow_record": return try await flowRecord(a, session)
        case "proof_sheet": return try await proofSheet(a, session)
        case "flow_write": return try await flowWrite(a, session)
        case "store_capture": return try await storeCapture(a, session)
        case "store_frame": return try await storeFrame(a, session)
        case "app_preview_make": return try await appPreviewMake(a, session)
        default: return nil
        }
    }
}
