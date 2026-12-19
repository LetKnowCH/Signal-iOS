//
// Copyright 2026 Signal Messenger, LLC
// SPDX-License-Identifier: AGPL-3.0-only
//

import SignalServiceKit
import SignalUI

#if USE_DEBUG_UI

final class DebugUIKeyTransparency: DebugUIPage {
    let name = "Key Transparency"

    func section(thread: TSThread?) -> OWSTableSection? {
        let keyTransparencyManager = DependenciesBridge.shared.keyTransparencyManager

        #if DEBUG
        let diagnosticItems: [OWSTableItem] = if TSConstants.isUsingLetKnowService,
            case .staging = TSConstants.libSignalEnv
        {
            [OWSTableItem(title: "LetKnow SVRB diagnostic (no backup write)", actionBlock: {
                guard let frontmostVC = CurrentAppContext().frontmostViewController() else { return }
                Task { @MainActor in
                    let result = await LetKnowSVRBDiagnosticService.run()
                    frontmostVC.presentToast(text: result)
                }
            })]
        } else {
            []
        }
        #else
        let diagnosticItems: [OWSTableItem] = []
        #endif

        let items: [OWSTableItem] = diagnosticItems + [
            OWSTableItem(title: "Pretend self-check failed", actionBlock: {
                keyTransparencyManager.debugUI_setSelfCheckFailed()
            }),
            OWSTableItem(title: "Perform self-check", actionBlock: {
                guard let frontmostVC = CurrentAppContext().frontmostViewController() else {
                    return
                }

                Task { @MainActor in
                    do {
                        try await keyTransparencyManager.debugUI_prepareAndPerformSelfCheck()
                        frontmostVC.presentToast(text: "Self-check succeeded!")
                    } catch {
                        frontmostVC.presentToast(text: "Self-check failed!")
                    }
                }
            }),
        ]

        return OWSTableSection(items: items)
    }
}

#endif
