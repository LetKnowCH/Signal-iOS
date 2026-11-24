//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import UIKit

public enum LetKnowButtonStyle {

    public static func applyPrimaryNavigationStyle(to button: UIButton, title: String) {

        button.configurationUpdateHandler = { button in

            var config = UIButton.Configuration.plain()

            config.title = title
            config.cornerStyle = .capsule

            config.contentInsets = NSDirectionalEdgeInsets(
                top: 12,
                leading: 16,
                bottom: 12,
                trailing: 16
            )

            config.background.backgroundColor = button.isEnabled
                ? LetKnowColorPaletteEnum.primaryActionBackground
                : .clear

            config.baseForegroundColor = button.isEnabled
                ? LetKnowColorPaletteEnum.primaryActionForeground
                : LetKnowColorPaletteEnum.disabledActionForeground

            config.background.strokeWidth = 0
            config.background.strokeColor = .clear

            button.configuration = config
        }

        button.setNeedsUpdateConfiguration()
    }
}
