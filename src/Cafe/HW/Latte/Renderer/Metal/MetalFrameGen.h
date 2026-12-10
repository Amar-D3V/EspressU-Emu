// Copyright (c) 2026 EspressU (https://espressu.dev). EspressU Licence: non-commercial use only.
// Anything that contains or is derived from this file must be fully open source, keep this file
// under the EspressU Licence, keep this notice in every copy, and credit EspressU (https://espressu.dev).
// Full text: LICENSES/EspressU-Licence.txt. Not covered by MPL-2.0.

#pragma once

#include <cstdint>
#include <memory>

namespace CA { class MetalLayer; }
namespace MTL
{
	class CommandBuffer;
	class Device;
	class Texture;
}

class MetalFrameGen
{
public:
	MetalFrameGen(MTL::Device* device, CA::MetalLayer* layer);
	~MetalFrameGen();

	MetalFrameGen(const MetalFrameGen&) = delete;
	MetalFrameGen& operator=(const MetalFrameGen&) = delete;

	// The render thread writes a composed TV image into this texture. When the
	// presenter owns the layer, a null texture means to skip this capture.
	MTL::Texture* BeginCapture(uint32_t width, uint32_t height, bool srgb);
	bool OwnsLayer() const;
	void SubmitCapture(MTL::CommandBuffer* commandBuffer);
	void RelieveMemoryPressure();

	struct Rates
	{
		double output = 0.0;
		double generated = 0.0; // shown per second beyond the game's own frames
		double game = 0.0;      // frames per second the game delivered
	};
	static Rates DisplayRates();

private:
	void InvalidateHistory();
	struct State;
	std::unique_ptr<State> m_state;
};
