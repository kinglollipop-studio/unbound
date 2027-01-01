#if os(iOS)
import Foundation

enum OCCompanionFeatures {
    // XcodeGen adds this only to builds that embed the widgets and Watch companion.
    static let included = Bundle.main.url(forResource: "UnboundCompanionFeatures", withExtension: "txt") != nil
}
#endif
