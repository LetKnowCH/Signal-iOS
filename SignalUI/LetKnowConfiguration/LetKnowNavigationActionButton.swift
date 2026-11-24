import UIKit

public final class LetKnowNavigationActionButton: UIButton {

    public init(title: String, target: Any?, action: Selector) {
        super.init(frame: .zero)

        accessibilityLabel = title
        addTarget(target, action: action, for: .touchUpInside)
        isEnabled = false

        LetKnowButtonStyle.applyPrimaryNavigationStyle(to: self, title: title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }
}
