#if SWIFT_PACKAGE
import EpiczLUTCore

// XcodeGen compiles these types directly into the app. Keep the same names in SwiftPM builds.
typealias EpiczLUT = EpiczLUTCore.EpiczLUT
typealias EpiczLUTAsset = EpiczLUTCore.EpiczLUTAsset
typealias EpiczLUTError = EpiczLUTCore.EpiczLUTError
typealias EpiczLUTPreset = EpiczLUTCore.EpiczLUTPreset
typealias EpiczLUTReference = EpiczLUTCore.EpiczLUTReference
typealias EpiczLUTStore = EpiczLUTCore.EpiczLUTStore
#endif
