import EpiczLUTCore

typealias EpiczLUT = EpiczLUTCore.EpiczLUT
typealias EpiczLUTAsset = EpiczLUTCore.EpiczLUTAsset
typealias EpiczLUTError = EpiczLUTCore.EpiczLUTError
typealias EpiczLUTPreset = EpiczLUTCore.EpiczLUTPreset
typealias EpiczLUTReference = EpiczLUTCore.EpiczLUTReference
typealias EpiczLUTStore = EpiczLUTCore.EpiczLUTStore

extension EpiczLUTStore {
    static func applicationSupport() throws -> Self {
        try applicationSupport(directoryName: AppInfo.dataFolderName)
    }
}
