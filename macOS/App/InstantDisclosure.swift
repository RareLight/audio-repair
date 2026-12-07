import SwiftUI

extension Binding where Value == Bool {
    var withoutExpansionAnimation: Binding<Bool> {
        Binding(get: { wrappedValue }, set: { value, incoming in
            var transaction = incoming
            transaction.animation = nil
            transaction.disablesAnimations = true
            self.transaction(transaction).wrappedValue = value
        })
    }
}
