import SwiftUI
import UIKit

public struct CustomerlyView: UIViewControllerRepresentable {
    private let settings: CustomerlySettings

    public init(settings: CustomerlySettings) {
        self.settings = settings
    }

    public func makeUIViewController(context: Context) -> UIViewController {
        let viewController = HostViewController(identity: ContactIdentity(settings))
        viewController.view.isHidden = true
        viewController.view.frame = .zero
        viewController.view.backgroundColor = .clear
        Customerly.shared.load(settings: settings, parent: viewController)
        return viewController
    }

    public func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        let identity = ContactIdentity(settings)
        guard let host = uiViewController as? HostViewController, host.identity != identity else { return }
        host.identity = identity
        Customerly.shared.load(settings: settings, parent: host)
    }
}

/// Remembers the contact of the last render, so that a render with the same settings can't undo a `logout()`.
private final class HostViewController: UIViewController {
    var identity: ContactIdentity

    init(identity: ContactIdentity) {
        self.identity = identity
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}
