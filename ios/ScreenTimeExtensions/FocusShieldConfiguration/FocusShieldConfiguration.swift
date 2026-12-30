import Foundation
import ManagedSettings
import ManagedSettingsUI
import UIKit

/// The overlay the system draws on a shielded app. It reads the shared end
/// time so the copy stays true whether the shield came from a manual session
/// or from the plan.
final class FocusShieldConfiguration: ShieldConfigurationDataSource {
    override func configuration(shielding application: Application) -> ShieldConfiguration {
        make()
    }

    override func configuration(shielding application: Application, in category: ActivityCategory) -> ShieldConfiguration {
        make()
    }

    override func configuration(shielding webDomain: WebDomain) -> ShieldConfiguration {
        make()
    }

    override func configuration(shielding webDomain: WebDomain, in category: ActivityCategory) -> ShieldConfiguration {
        make()
    }

    private func make() -> ShieldConfiguration {
        let subtitle: String
        if let minutes = FocusShared.remainingMinutes() {
            subtitle = "还剩 \(minutes) 分钟 · 到点自动解锁"
        } else {
            subtitle = "专注时段 · 到点自动解锁"
        }
        return ShieldConfiguration(
            backgroundBlurStyle: .systemMaterialDark,
            backgroundColor: UIColor.black.withAlphaComponent(0.82),
            icon: UIImage(systemName: "moon.stars.fill")?.withTintColor(.systemIndigo, renderingMode: .alwaysOriginal),
            title: .init(text: "bnote 专注中", color: .white),
            subtitle: .init(text: subtitle, color: UIColor.white.withAlphaComponent(0.7)),
            primaryButtonLabel: .init(text: "关闭", color: .white),
            primaryButtonBackgroundColor: .systemIndigo
        )
    }
}
