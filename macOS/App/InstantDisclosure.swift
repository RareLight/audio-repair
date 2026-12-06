import SwiftUI

extension View {
    func instantDisclosure(_ expanded: Bool) -> some View {
        transaction(value: expanded) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }
}
