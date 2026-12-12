import Foundation
import NetworkExtension

// System Extension entry point: hand control to the Network Extension framework.
autoreleasepool {
    NEProvider.startSystemExtensionMode()
}
dispatchMain()
