import DotCore
import Foundation
import SwiftUI

/// The configuration the app is editing, as something SwiftUI can observe.
///
/// A `Binding` over a plain property changes nothing a window observes, so
/// ``config`` is published: every write by any writer redraws the page, and
/// ``onWrite`` is the one path every write takes, so the configuration is
/// timestamped and scheduled for saving whatever wrote it.
@MainActor
final class ConfigStore: ObservableObject {
    /// The configuration every surface reads and writes.
    @Published var config: DotConfig {
        didSet {
            guard config != oldValue else { return }
            onWrite?()
        }
    }

    /// Called once after every real write, whatever wrote it.
    ///
    /// The app delegate puts the change timestamp and the debounced save here,
    /// so a write cannot bypass them by not going through a particular binding.
    var onWrite: (@MainActor () -> Void)?

    /// Creates a store.
    ///
    /// - Parameter config: the configuration to start from.
    init(config: DotConfig = .default) {
        self.config = config
    }
}
