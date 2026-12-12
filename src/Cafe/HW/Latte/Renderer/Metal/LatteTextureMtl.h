#pragma once

#include <Metal/Metal.hpp>

#include "Cafe/HW/Latte/Core/LatteTexture.h"
#include "HW/Latte/ISA/LatteReg.h"
#include "util/ChunkedHeap/ChunkedHeap.h"

class LatteTextureMtl : public LatteTexture
{
public:
	LatteTextureMtl(class MetalRenderer* mtlRenderer, Latte::E_DIM dim, MPTR physAddress, MPTR physMipAddress, Latte::E_GX2SURFFMT format, uint32 width, uint32 height, uint32 depth, uint32 pitch, uint32 mipLevels,
		uint32 swizzle, Latte::E_HWTILEMODE tileMode, bool isDepth, bool isRenderTarget);
	~LatteTextureMtl();

	// Any use that can reach the GPU goes through here (or through a view, see LatteTextureViewMtl::GetSwizzledView),
	// which marks the texture as used: from then on its uploads must stay in order with the frame's other commands.
	MTL::Texture* GetTexture() const {
	    m_usedByGpu = true;
	    return m_texture;
	}

	// For reading properties and for the upload path itself: does not mark the texture as used.
	MTL::Texture* PeekTexture() const {
	    return m_texture;
	}

	void MarkUsedByGpu() const {
	    m_usedByGpu = true;
	}

	// True until the texture is first bound, drawn to, copied or read back. Uploads into such a texture can run in a
	// command buffer submitted ahead of the frame's, so they do not end the current render pass.
	bool IsUnusedByGpu() const {
	    return !m_usedByGpu;
	}

	uint32 m_retryInvertedHash = 0;
	uint32 m_retryLastFrame = 0;
	uint8 m_retryReason = 0;
	uint8 m_retryFailedFrames = 0;
	bool m_retryHashInverted = false;
	bool m_retryStopped = false;

	void AllocateOnHost() override;

	bool IsNullSubstitute() const {
	    return m_isNullSubstitute;
	}

protected:
	LatteTextureView* CreateView(Latte::E_DIM dim, Latte::E_GX2SURFFMT format, sint32 firstMip, sint32 mipCount, sint32 firstSlice, sint32 sliceCount) override;

private:
	class MetalRenderer* m_mtlr;

	MTL::Texture* m_texture;
	bool m_isNullSubstitute = false;
	mutable bool m_usedByGpu = false;
};
