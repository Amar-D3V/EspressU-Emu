// Copyright (c) 2026 EspressU (https://espressu.dev). EspressU Licence: non-commercial use only.
// Anything that contains or is derived from this file must be fully open source, keep this file
// under the EspressU Licence, keep this notice in every copy, and credit EspressU (https://espressu.dev).
// Full text: LICENSES/EspressU-Licence.txt. Not covered by MPL-2.0.

import Foundation

/// Graphics and diagnostics options the front end hands to the core (HostTuning).
/// Freeing memory on warnings, the GPU fault history and skipping duplicate JIT work and keeping the TV smooth
/// with both screens used to be experimental switches and are always on now.
enum PerformanceTuning {
    /// Experimental > Frame generation: EspressU's own frame interpolation for the TV picture (MetalFrameGen in the core).
    static let frameGenerationKey = "espressu.tuning.frameInterpolation"
    static let frameGenerationDefault = true
    /// Experimental > Async texture loading: BC textures are converted on background threads (LatteTextureAsyncLoad).
    static let asyncTexturesKey = "espressu.tuning.asyncTextures"
    static let asyncTexturesDefault = true
    /// Experimental > Upload textures ahead of the frame: new textures are filled in a command buffer submitted before
    /// the frame's, so loading them does not end the open render pass (MetalRenderer early uploads).
    static let earlyTextureUploadsKey = "espressu.tuning.earlyTextureUploads"
    static let earlyTextureUploadsDefault = true
    /// Experimental > Compress textures on the GPU: guest textures are created so Apple GPUs can keep them losslessly
    /// compressed (no pixel format view usage). Applies to textures created after the change.
    static let losslessTextureCompressionKey = "espressu.tuning.losslessTextureCompression"
    static let losslessTextureCompressionDefault = true
    /// Experimental > Frame generation > Hold back when the GPU is full: at most one generated picture per real frame
    /// while the game keeps the GPU busy (MetalFrameGen brake).
    static let frameGenGpuBrakeKey = "espressu.tuning.frameGenGpuBrake"
    static let frameGenGpuBrakeDefault = true
    static let padLowResolutionKey = "espressu.tuning.padLowResolution"
    static let padLowResolutionDefault = false
    /// "Logs" in Device report and logs: a summary line in the EspressU report every few seconds.
    static let logsKey = "espressu.logs.enabled"
    static let logsDefault = true

    static var advancedSettings: [AdvancedSetting] {
        [
            AdvancedSetting(frameGenerationKey, frameGenerationDefault),
            AdvancedSetting(asyncTexturesKey, asyncTexturesDefault),
            AdvancedSetting(earlyTextureUploadsKey, earlyTextureUploadsDefault),
            AdvancedSetting(losslessTextureCompressionKey, losslessTextureCompressionDefault),
            AdvancedSetting(frameGenGpuBrakeKey, frameGenGpuBrakeDefault),
            AdvancedSetting(padLowResolutionKey, padLowResolutionDefault),
            AdvancedSetting(logsKey, logsDefault),
        ]
    }

    static func bool(_ key: String, _ fallback: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }

    static func applyToBridge() {
        applyAlwaysOn()
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_FRAME_GENERATION,
                               bool(frameGenerationKey, frameGenerationDefault) ? 1 : 0)
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_ASYNC_TEXTURES,
                               bool(asyncTexturesKey, asyncTexturesDefault) ? 1 : 0)
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_EARLY_TEXTURE_UPLOADS,
                               bool(earlyTextureUploadsKey, earlyTextureUploadsDefault) ? 1 : 0)
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_LOSSLESS_TEXTURE_COMPRESSION,
                               bool(losslessTextureCompressionKey, losslessTextureCompressionDefault) ? 1 : 0)
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_FRAME_GEN_GPU_BRAKE,
                               bool(frameGenGpuBrakeKey, frameGenGpuBrakeDefault) ? 1 : 0)
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_PAD_LOW_RESOLUTION,
                               bool(padLowResolutionKey, padLowResolutionDefault) ? 1 : 0)
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_DIAGNOSTICS_LOG,
                               bool(logsKey, logsDefault) ? 1 : 0)
    }

    static func applyDefaultsToBridge() {
        applyAlwaysOn()
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_FRAME_GENERATION, frameGenerationDefault ? 1 : 0)
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_ASYNC_TEXTURES, asyncTexturesDefault ? 1 : 0)
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_EARLY_TEXTURE_UPLOADS, earlyTextureUploadsDefault ? 1 : 0)
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_LOSSLESS_TEXTURE_COMPRESSION, losslessTextureCompressionDefault ? 1 : 0)
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_FRAME_GEN_GPU_BRAKE, frameGenGpuBrakeDefault ? 1 : 0)
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_PAD_LOW_RESOLUTION, padLowResolutionDefault ? 1 : 0)
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_DIAGNOSTICS_LOG, logsDefault ? 1 : 0)
    }

    private static func applyAlwaysOn() {
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_FREE_MEMORY_ON_WARNING, 1)
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_GPU_FAULT_HISTORY, 1)
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_JIT_SKIP_OVERLAPS, 1)
        cemu_bridge_set_tuning(CEMU_BRIDGE_TUNING_PAD_PRESENT_PACING, 1)
    }
}
