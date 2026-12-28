import ServiceManagement

struct LoginItem {
    enum Result: Equatable {
        case done, approval, failed(String)
    }

    static let main = LoginItem(
        status: { SMAppService.mainApp.status },
        register: { try SMAppService.mainApp.register() },
        unregister: { try SMAppService.mainApp.unregister() },
        openSettings: { SMAppService.openSystemSettingsLoginItems() }
    )

    let status: () -> SMAppService.Status
    let register: () throws -> Void
    let unregister: () throws -> Void
    let openSettings: () -> Void

    var enabled: Bool { status() == .enabled }

    func enable() -> Result {
        switch status() {
        case .enabled: return .done
        case .requiresApproval: return .approval
        case .notRegistered, .notFound: return apply(register, expecting: .enabled)
        @unknown default: return .failed("无法读取登录项状态。")
        }
    }

    func toggle() -> Result {
        if enabled { return apply(unregister, expecting: .notRegistered) }
        return enable()
    }

    private func apply(_ change: () throws -> Void, expecting expected: SMAppService.Status) -> Result {
        do {
            try change()
        } catch {
            if expected == .enabled && status() == .requiresApproval { return .approval }
            return .failed(error.localizedDescription)
        }
        let actual = status()
        if actual == expected { return .done }
        if expected == .enabled && actual == .requiresApproval { return .approval }
        return .failed("系统尚未确认更改，请重新打开菜单查看当前状态。")
    }
}
