// Copyright (c) 2026 EspressU (https://espressu.dev). EspressU Licence: non-commercial use only.
// Anything that contains or is derived from this file must be fully open source, keep this file
// under the EspressU Licence, keep this notice in every copy, and credit EspressU (https://espressu.dev).
// Full text: LICENSES/EspressU-Licence.txt. Not covered by MPL-2.0.

#include "Common/precompiled.h"
#include "Cafe/HW/Latte/Renderer/Metal/MetalFrameGen.h"
#include "Cafe/HW/Latte/Renderer/Metal/MetalFrameGenShaders.h"
#include "Cafe/HW/Latte/Core/HostTuning.h"
#include "Cafe/HW/Latte/Core/LatteWaitInfo.h"
#include "Cafe/HW/Latte/Core/PerfTelemetry.h"
#include "gui/interface/WindowSystem.h"

#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#include <os/proc.h>
#include <pthread/qos.h>
#endif

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <condition_variable>
#include <deque>
#include <mutex>
#include <thread>
#include <vector>

namespace
{
	constexpr size_t kHistory = 4;
	constexpr size_t kCaptureSlots = kHistory + 2;
	constexpr uint32_t kMatchingExtent = 320;
	constexpr double kHistoryGap = 0.25;

	// Matches the shaders' Params.
	struct Params
	{
		float texel[2];
		float t, unused;
	};

	struct MaskSize
	{
		uint32_t width, height;
	};

	id<MTLTexture> makeTexture(id<MTLDevice> device, MTLPixelFormat format, uint32_t width, uint32_t height, MTLTextureUsage usage)
	{
		auto descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
		descriptor.storageMode = MTLStorageModePrivate;
		descriptor.usage = usage;
		return [device newTextureWithDescriptor:descriptor];
	}

	struct Pipelines
	{
		id<MTLComputePipelineState> luma, match, scout, seeds, models, consensus, regularize, wide, propagate, upsample, project, hud;
		std::array<id<MTLRenderPipelineState>, 2> copy{}, interpolate{};

		bool Build(id<MTLDevice> device)
		{
			NSError* error = nil;
			auto library = [device newLibraryWithSource:[NSString stringWithUTF8String:kFrameGenShaderSource] options:nil error:&error];
			if (!library)
			{
				NSLog(@"EspressU frame generation shaders: %@", error);
				return false;
			}
			auto compute = [&](NSString* name) {
				NSError* failure = nil;
				auto pipeline = [device newComputePipelineStateWithFunction:[library newFunctionWithName:name] error:&failure];
				if (!pipeline)
					NSLog(@"EspressU frame generation %@: %@", name, failure);
				return pipeline;
			};
			luma = compute(@"fg_luma");
			match = compute(@"fg_match");
			scout = compute(@"fg_scout");
			seeds = compute(@"fg_seeds");
			models = compute(@"fg_models");
			consensus = compute(@"fg_consensus");
			regularize = compute(@"fg_regularize");
			wide = compute(@"fg_wide");
			propagate = compute(@"fg_propagate");
			upsample = compute(@"fg_upsample");
			project = compute(@"fg_project");
			hud = compute(@"fg_hud");

			auto vertex = [library newFunctionWithName:@"fg_vertex"];
			auto makeRender = [&](NSString* name, MTLPixelFormat format) {
				auto descriptor = [MTLRenderPipelineDescriptor new];
				descriptor.vertexFunction = vertex;
				descriptor.fragmentFunction = [library newFunctionWithName:name];
				descriptor.colorAttachments[0].pixelFormat = format;
				NSError* failure = nil;
				auto pipeline = [device newRenderPipelineStateWithDescriptor:descriptor error:&failure];
				if (!pipeline)
					NSLog(@"EspressU frame generation %@: %@", name, failure);
				return pipeline;
			};
			for (size_t i = 0; i < copy.size(); ++i)
			{
				auto format = i == 0 ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatBGRA8Unorm_sRGB;
				copy[i] = makeRender(@"fg_copy", format);
				interpolate[i] = makeRender(@"fg_present", format);
			}
			return luma && match && scout && seeds && models && consensus && regularize && wide && propagate && upsample &&
				project && hud && copy[0] && copy[1] && interpolate[0] && interpolate[1];
		}
	};

	// The motion between one pair of source images, in both directions, plus the
	// per-display-slot splat buffers and HUD mask.
	struct Motion
	{
		static constexpr uint32_t kHypotheses = 384;

		struct Direction
		{
			id<MTLTexture> luma, local, scouts, seeds, models, camera, dense, wide, field, resolved;
			id<MTLBuffer> splat;
		};
		std::array<Direction, 2> directions{};
		uint32_t width = 0, height = 0;
		id<MTLBuffer> mask;
		uint32_t maskWidth = 0, maskHeight = 0;
		uint64_t first = 0, second = 0;

		bool Prepare(id<MTLDevice> device, id<MTLTexture> source)
		{
			const double scale = std::min(1.0, double(kMatchingExtent) / double(std::max(source.width, source.height)));
			const uint32_t w = std::max(1u, uint32_t(std::ceil(source.width * scale)));
			const uint32_t h = std::max(1u, uint32_t(std::ceil(source.height * scale)));
			if (!(width == w && height == h && directions[1].splat))
			{
				directions = {};
				width = w;
				height = h;
				first = second = 0;
				constexpr auto usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
				const uint32_t regions[2] = {(w + 7) / 8, (h + 7) / 8}, cells[2] = {(w + 3) / 4, (h + 3) / 4};
				for (auto& d : directions)
				{
					d.luma = makeTexture(device, MTLPixelFormatR16Float, w, h, usage);
					d.local = makeTexture(device, MTLPixelFormatRGBA32Float, regions[0], regions[1], usage);
					d.scouts = makeTexture(device, MTLPixelFormatRGBA16Float, regions[0], regions[1], usage);
					d.seeds = makeTexture(device, MTLPixelFormatRGBA32Float, 3, kHypotheses, usage);
					d.models = makeTexture(device, MTLPixelFormatRGBA16Float, 3, kHypotheses, usage);
					d.camera = makeTexture(device, MTLPixelFormatRGBA16Float, 3, 1, usage);
					d.dense = makeTexture(device, MTLPixelFormatRGBA16Float, cells[0], cells[1], usage);
					d.wide = makeTexture(device, MTLPixelFormatRGBA16Float, (w + 15) / 16, (h + 15) / 16, usage);
					d.field = makeTexture(device, MTLPixelFormatRGBA16Float, cells[0], cells[1], usage);
					d.resolved = makeTexture(device, MTLPixelFormatRGBA16Float, w, h, usage);
					d.splat = [device newBufferWithLength:size_t(w) * h * sizeof(uint32_t) options:MTLResourceStorageModePrivate];
					if (!d.luma || !d.local || !d.scouts || !d.seeds || !d.models || !d.camera || !d.dense || !d.wide || !d.field || !d.resolved || !d.splat)
					{
						directions = {};
						width = height = 0;
						return false;
					}
				}
			}
			const uint32_t outW = (uint32_t)source.width, outH = (uint32_t)source.height;
			if (!mask || maskWidth != outW || maskHeight != outH)
			{
				mask = [device newBufferWithLength:size_t(outW) * outH options:MTLResourceStorageModePrivate];
				maskWidth = outW;
				maskHeight = outH;
			}
			return mask != nil;
		}

		// All stages of both directions in one concurrent compute pass. The two
		// directions share nothing (except the consensus), so each stage of one
		// overlaps the same stage of the other; barriers separate the stages.
		void Analyze(id<MTLCommandBuffer> command, const Pipelines& pipelines, id<MTLTexture> a, id<MTLTexture> b, uint64_t idA, uint64_t idB)
		{
			if (first == idA && second == idB)
				return;
			first = idA;
			second = idB;
			auto encoder = [command computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent];
			const id<MTLTexture> from[2] = {a, b}, to[2] = {b, a};
			auto barrier = [&] { [encoder memoryBarrierWithScope:MTLBarrierScopeTextures | MTLBarrierScopeBuffers]; };
			auto bind = [&](id<MTLComputePipelineState> pipeline, size_t i, id<MTLTexture> t0, id<MTLTexture> t1, id<MTLTexture> t2,
							 id<MTLTexture> t3 = nil, id<MTLTexture> t4 = nil) {
				[encoder setComputePipelineState:pipeline];
				[encoder setTexture:t0 atIndex:0];
				[encoder setTexture:t1 atIndex:1];
				[encoder setTexture:t2 atIndex:2];
				[encoder setTexture:t3 atIndex:3];
				[encoder setTexture:t4 atIndex:4];
				[encoder setTexture:from[i] atIndex:5];
				[encoder setTexture:to[i] atIndex:6];
			};
			auto threads = [&](uint32_t x, uint32_t y) {
				[encoder dispatchThreads:MTLSizeMake(x, y, 1) threadsPerThreadgroup:y == 1 ? MTLSizeMake(64, 1, 1) : MTLSizeMake(8, 8, 1)];
			};
			auto groups = [&](uint32_t x, uint32_t y, uint32_t perGroup) {
				[encoder dispatchThreadgroups:MTLSizeMake(x, y, 1) threadsPerThreadgroup:MTLSizeMake(perGroup, 1, 1)];
			};
			auto& d = directions;
			const uint32_t regionsW = (uint32_t)d[0].local.width, regionsH = (uint32_t)d[0].local.height;
			const uint32_t cellsW = (uint32_t)d[0].dense.width, cellsH = (uint32_t)d[0].dense.height;

			for (size_t i = 0; i < 2; ++i)
			{
				bind(pipelines.luma, i, from[i], d[i].luma, nil);
				threads(width, height);
			}
			barrier();
			for (size_t i = 0; i < 2; ++i)
			{
				bind(pipelines.match, i, d[i].luma, nil, d[i].local);
				groups((regionsW + 1) / 2, regionsH, 64);
			}
			barrier();
			for (size_t i = 0; i < 2; ++i)
			{
				bind(pipelines.scout, i, d[i].local, d[i].luma, d[i].scouts);
				groups((regionsW + 3) / 4, (regionsH + 3) / 4, 256);
			}
			barrier();
			for (size_t i = 0; i < 2; ++i)
			{
				bind(pipelines.seeds, i, d[i].scouts, d[i].seeds, nil);
				threads(kHypotheses, 1);
			}
			barrier();
			for (size_t i = 0; i < 2; ++i)
			{
				bind(pipelines.models, i, d[i].seeds, d[i].models, d[i].scouts, d[i].luma);
				groups(kHypotheses, 1, 64);
			}
			barrier();
			bind(pipelines.consensus, 0, d[0].models, d[1].models, d[0].camera, d[1].camera, d[0].luma);
			threads(1, 1);
			barrier();
			for (size_t i = 0; i < 2; ++i)
			{
				bind(pipelines.regularize, i, d[i].scouts, d[i].luma, d[i].dense, d[i].camera);
				groups((cellsW + 1) / 2, cellsH, 64);
			}
			barrier();
			for (size_t i = 0; i < 2; ++i)
			{
				bind(pipelines.wide, i, d[i].dense, d[i].luma, d[i].wide, d[i].camera);
				groups((uint32_t)d[i].wide.width, (uint32_t)d[i].wide.height, 64);
			}
			barrier();
			for (size_t i = 0; i < 2; ++i)
			{
				bind(pipelines.propagate, i, d[i].wide, d[i].luma, d[i].field, d[i].camera, d[i].dense);
				groups((cellsW + 1) / 2, cellsH, 64);
			}
			barrier();
			for (size_t i = 0; i < 2; ++i)
			{
				bind(pipelines.upsample, i, d[i].field, nil, d[i].resolved);
				threads(width, height);
			}
			[encoder endEncoding];
		}

		// Per display slot: splat both directions to time t and build the HUD mask.
		void Project(id<MTLCommandBuffer> command, const Pipelines& pipelines, id<MTLTexture> a, id<MTLTexture> b, float t)
		{
			auto clear = [command blitCommandEncoder];
			for (const auto& d : directions)
				[clear fillBuffer:d.splat range:NSMakeRange(0, d.splat.length) value:0];
			[clear fillBuffer:mask range:NSMakeRange(0, mask.length) value:0];
			[clear endEncoding];

			auto encoder = [command computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent];
			[encoder setComputePipelineState:pipelines.project];
			for (size_t i = 0; i < 2; ++i)
			{
				const Params params{{1.0f / width, 1.0f / height}, i == 0 ? t : 1.0f - t, 0.0f};
				[encoder setTexture:i == 0 ? a : b atIndex:0];
				[encoder setTexture:i == 0 ? b : a atIndex:1];
				[encoder setTexture:directions[i].resolved atIndex:2];
				[encoder setTexture:directions[1 - i].resolved atIndex:3];
				[encoder setTexture:directions[i].camera atIndex:4];
				[encoder setBytes:&params length:sizeof(params) atIndex:0];
				[encoder setBuffer:directions[i].splat offset:0 atIndex:1];
				[encoder dispatchThreads:MTLSizeMake(width, height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
			}
			const MaskSize size{maskWidth, maskHeight};
			[encoder setComputePipelineState:pipelines.hud];
			[encoder setTexture:a atIndex:0];
			[encoder setTexture:b atIndex:1];
			[encoder setBuffer:mask offset:0 atIndex:0];
			[encoder setBytes:&size length:sizeof(size) atIndex:1];
			[encoder dispatchThreads:MTLSizeMake(maskWidth, maskHeight, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
			[encoder endEncoding];
		}

		void Bind(id<MTLRenderCommandEncoder> render, id<MTLTexture> a, id<MTLTexture> b, float t) const
		{
			const Params params{{1.0f / width, 1.0f / height}, t, 0.0f};
			const MaskSize size{maskWidth, maskHeight};
			[render setFragmentTexture:a atIndex:0];
			[render setFragmentTexture:b atIndex:1];
			[render setFragmentTexture:directions[0].resolved atIndex:2];
			[render setFragmentTexture:directions[1].resolved atIndex:3];
			[render setFragmentBytes:&params length:sizeof(params) atIndex:0];
			[render setFragmentBuffer:directions[0].splat offset:0 atIndex:1];
			[render setFragmentBuffer:directions[1].splat offset:0 atIndex:2];
			[render setFragmentBuffer:mask offset:0 atIndex:3];
			[render setFragmentBytes:&size length:sizeof(size) atIndex:4];
		}
	};

	struct DisplayMeter
	{
		std::mutex mutex;
		uint64_t session = 0;
		std::deque<std::pair<double, bool>> presentations;
		std::deque<double> sources;

		uint64_t Reset()
		{
			std::lock_guard lock(mutex);
			presentations.clear();
			return ++session;
		}

		void Record(uint64_t epoch, double time, bool generated)
		{
			if (!(time > 0.0))
				return;
			std::lock_guard lock(mutex);
			if (session != epoch)
				return;
			if (!presentations.empty() && time <= presentations.back().first)
				return;
			while (!presentations.empty() && time - presentations.front().first > 1.0)
				presentations.pop_front();
			presentations.emplace_back(time, generated);
		}

		MetalFrameGen::Rates Read()
		{
			std::lock_guard lock(mutex);
			const double now = CACurrentMediaTime();
			while (!presentations.empty() && now - presentations.front().first > 1.0)
				presentations.pop_front();
			if (presentations.size() < 2 || now - presentations.back().first > kHistoryGap)
				return {};
			const double span = presentations.back().first - presentations.front().first;
			if (span < 0.1)
				return {};
			// What frame generation adds is what the screen shows beyond what the game
			// delivers. Counting the presents that were interpolated instead says "all
			// of them" whenever the game rate does not divide the display rate (27 fps
			// on 60 Hz): no slot then lands exactly on a game frame, though every game
			// frame still reaches the screen inside the blends.
			while (!sources.empty() && now - sources.front() > 1.0)
				sources.pop_front();
			const double output = double(presentations.size() - 1) / span;
			double game = 0.0;
			if (sources.size() >= 2 && sources.back() - sources.front() >= 0.1)
				game = double(sources.size() - 1) / (sources.back() - sources.front());
			game = std::min(game, output);
			return {output, std::max(0.0, output - game), game};
		}

		// A game frame handed to the frame generator.
		void Source(double time)
		{
			std::lock_guard lock(mutex);
			while (!sources.empty() && time - sources.front() > 1.0)
				sources.pop_front();
			sources.push_back(time);
		}
	};

	DisplayMeter& meter()
	{
		static DisplayMeter value;
		return value;
	}


	// One captured TV image. It counts as ready only once the game's command buffer
	// that drew it has finished on the GPU; that is read from the buffer itself on
	// each display tick, never from a completion handler, which runs late when the
	// CPU is saturated (the interpreter).
	struct Image
	{
		id<MTLTexture> texture;
		id<MTLCommandBuffer> producer;
		uint64_t id = 0;
		double time = 0.0;
		bool measured = false;
	};

	// The display timeline the generated pictures are sampled on.
	struct Timeline
	{
		double interval = 0.0, lastSubmit = 0.0, playback = 0.0, phaseOffset = 0.0;
		uint32_t samples = 0;
		std::array<double, 30> readyDelays{};
		size_t nextDelay = 0;

		void Reset()
		{
			*this = {};
		}

		// Returns true when the source timing broke (a hitch or a pause): the
		// history then no longer describes one continuous motion.
		bool Submitted(double time)
		{
			const double delta = time - lastSubmit;
			const bool broken = lastSubmit > 0.0 && (delta <= 0.0 || delta > kHistoryGap);
			if (broken)
				Reset();
			else if (lastSubmit > 0.0 && delta >= 1.0 / 240.0)
			{
				interval = samples ? 0.9 * interval + 0.1 * delta : delta;
				++samples;
			}
			lastSubmit = time;
			return broken;
		}

		void Ready(double delay)
		{
			readyDelays[nextDelay] = std::clamp(delay, 0.0, 0.15);
			nextDelay = (nextDelay + 1) % readyDelays.size();
		}

		// The slowest recent image, not the average: planning with the average
		// leaves every slower than average image late, and each late image costs a
		// generated picture.
		double ReadyDelay() const
		{
			return *std::max_element(readyDelays.begin(), readyDelays.end());
		}

		bool Interpolates(double period) const
		{
			return samples >= 2 && interval > period * 1.15;
		}

		// How many display slots one source frame spans when that is a steady whole
		// number (60 -> 120: 2), else 0.
		unsigned Steps(double period) const
		{
			if (!Interpolates(period))
				return 0;
			const double ratio = interval / period, steps = std::round(ratio);
			return steps >= 2.0 && std::abs(ratio - steps) <= 0.03 * steps ? unsigned(steps) : 0u;
		}

		// The source time shown at this display time. It trails the display by one
		// source interval plus the slowest recent GPU completion, so both images of
		// the pair exist. It never moves backwards: when images arrive later than
		// before, the picture holds until the reserve has grown back.
		double Playback(double displayTime, double period)
		{
			const double desired = displayTime - (interval + std::min(ReadyDelay(), interval) + period + 0.002) + phaseOffset;
			playback = std::max(playback, desired);
			return playback;
		}

		// With a whole number of slots per source frame, slots should land exactly on
		// the originals and the even steps in between. A position halfway between two
		// steps would flip between them and show one original twice, so the timeline
		// drifts slowly onto the grid.
		void Nudge(double seconds)
		{
			phaseOffset = std::clamp(phaseOffset + 0.2 * seconds, -0.5 * interval, 0.5 * interval);
		}
	};


	struct Presenter
	{
		id<MTLDevice> device;
		CAMetalLayer* layer;
		id<MTLCommandQueue> queue;
		Pipelines pipelines;
		// Playback trails the newest image by up to two source intervals, so the pair
		// on screen can be two pairs behind the one the prefetch analyses. With two
		// slots the prefetch then evicted the pair still being shown, and every present
		// re-ran the whole analysis inline.
		std::array<Motion, 3> motions;
		size_t lastMotion = 0;
		std::mutex mutex;
		std::condition_variable wake;
		std::deque<std::shared_ptr<Image>> history;
		Timeline timeline;
		std::atomic<bool> ready{false}, failed{false}, stopped{false};
		std::atomic<unsigned> inFlight{0};
		std::array<id<MTLCommandBuffer>, 4> recent{};
		size_t recentNext = 0;

		// Presents still on the GPU, read from the buffers themselves: completion
		// handlers run late on a saturated CPU (the interpreter) and would make the
		// queue look full.
		unsigned Pending() const
		{
			unsigned pending = 0;
			for (id<MTLCommandBuffer> command : recent)
				if (command && command.status < MTLCommandBufferStatusCompleted)
					++pending;
			return pending;
		}
		uint64_t generation = 0, meterSession = 0, tick = 0;
		double target = 0.0, refresh = 1.0 / 60.0;
		// What the display shows: the original image id, or the pair and step of a
		// generated picture, so the same picture is never sent twice.
		uint64_t shownFirst = 0, shownSecond = 0, shownGeneration = 0;
		double shownPosition = -1.0;
		double lastSlot = 0.0;
		// GPU brake: how busy the game kept the GPU over the last half second.
		double brakeWall = 0.0;
		uint64_t brakeGpuNs = 0;
		bool braking = false;

		void UpdateBrake(double now)
		{
			if (now - brakeWall < 0.5)
				return;
			const uint64_t gpuNs = PerfTelemetry::Get().mtlGpuNs.load(std::memory_order_relaxed);
			if (brakeWall > 0.0 && gpuNs >= brakeGpuNs)
			{
				// The game's command buffers ran for this share of the time. Above ~92 % the GPU is the limit and
				// every generated picture delays the next real frame; the brake lets go again below 80 %.
				const double busy = double(gpuNs - brakeGpuNs) / 1e9 / (now - brakeWall);
				braking = HostTuning::Get().frameGenGpuBrake.load(std::memory_order_relaxed) && (braking ? busy > 0.80 : busy >= 0.92);
			}
			brakeWall = now;
			brakeGpuNs = gpuNs;
		}

		void Submit(const std::shared_ptr<Image>& image)
		{
			std::lock_guard lock(mutex);
			if (stopped.load())
				return;
			if (timeline.Submitted(image->time))
			{
				history.clear();
				++generation;
				meterSession = meter().Reset();
			}
			history.push_back(image);
			// One more than a pair needs plus the newest, which may still be on the GPU.
			while (history.size() > kHistory)
				history.pop_front();
		}

		void Tick(double displayTime, double displayPeriod)
		{
			if (!ready.load() || !std::isfinite(displayTime) || !(displayPeriod > 0.0))
				return;
			{
				std::lock_guard lock(mutex);
				target = displayTime;
				refresh = displayPeriod;
				++tick;
			}
			HostTuning::Count(HostTuning::GetStats().fgTicks);
			wake.notify_one();
		}
	};
}

#if TARGET_OS_IPHONE
@interface EspressUFGDisplayClock : NSObject
- (instancetype)initWithPresenter:(std::weak_ptr<Presenter>)presenter;
- (void)start;
- (void)stop;
@end

@implementation EspressUFGDisplayClock
{
	std::weak_ptr<Presenter> _presenter;
	CADisplayLink* _link;
	NSThread* _thread;
}

- (instancetype)initWithPresenter:(std::weak_ptr<Presenter>)presenter
{
	if ((self = [super init]))
		_presenter = presenter;
	return self;
}

// The display link runs on its own thread: on the main run loop its callbacks wait
// behind UI work, and every late or skipped callback is a lost display slot.
- (void)runClock
{
	@autoreleasepool
	{
		pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
		NSRunLoop* loop = NSRunLoop.currentRunLoop;
		[loop addPort:[NSMachPort port] forMode:NSDefaultRunLoopMode];
		while (!NSThread.currentThread.cancelled)
		{
			@autoreleasepool
			{
				[loop runMode:NSDefaultRunLoopMode beforeDate:NSDate.distantFuture];
			}
		}
	}
}

- (void)attach:(CADisplayLink*)link
{
	if (NSThread.currentThread.cancelled)
	{
		[link invalidate];
		return;
	}
	_link = link;
	[link addToRunLoop:NSRunLoop.currentRunLoop forMode:NSDefaultRunLoopMode];
}

- (void)detach
{
	[_link invalidate];
	_link = nil;
	CFRunLoopStop(CFRunLoopGetCurrent());
}

- (void)start
{
	auto presenter = _presenter.lock();
	if (!presenter || presenter->stopped.load() || _thread)
		return;
	id delegate = presenter->layer.delegate;
	UIView* view = [delegate isKindOfClass:UIView.class] ? (UIView*)delegate : nil;
	UIWindowScene* scene = view.window.windowScene;
	CADisplayLink* link = nil;
	// UIWindowScene's own display link only exists in the iOS 27 SDK; older SDKs (the CI's Xcode 26) use the screen's one
#if defined(__IPHONE_27_0) && __IPHONE_OS_VERSION_MAX_ALLOWED >= __IPHONE_27_0
	if (@available(iOS 27.0, *))
		link = [scene displayLinkWithTarget:self selector:@selector(tick:)];
	else
#endif
		link = [scene.screen displayLinkWithTarget:self selector:@selector(tick:)];
	if (!link)
		link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
	const float maximum = scene ? float(scene.screen.maximumFramesPerSecond) : 120.0f;
	link.preferredFrameRateRange = CAFrameRateRangeMake(std::min(60.0f, maximum), maximum, maximum);
	_thread = [[NSThread alloc] initWithTarget:self selector:@selector(runClock) object:nil];
	_thread.name = @"EspressU frame generation clock";
	_thread.qualityOfService = NSQualityOfServiceUserInteractive;
	[_thread start];
	[self performSelector:@selector(attach:) onThread:_thread withObject:link waitUntilDone:NO];
}

- (void)tick:(CADisplayLink*)link
{
	if (auto presenter = _presenter.lock())
		presenter->Tick(link.targetTimestamp, link.targetTimestamp - link.timestamp);
}

- (void)stop
{
	if (!_thread)
		return;
	[_thread cancel];
	[self performSelector:@selector(detach) onThread:_thread withObject:nil waitUntilDone:NO];
	_thread = nil;
}
@end
#endif

namespace
{
	Motion* MotionFor(Presenter& state, const std::shared_ptr<Image>& a, const std::shared_ptr<Image>& b)
	{
		for (auto& motion : state.motions)
			if (motion.first == a->id && motion.second == b->id)
				return &motion;
		state.lastMotion = (state.lastMotion + 1) % state.motions.size();
		return &state.motions[state.lastMotion];
	}

	// Blocks take the presenter by value: GPU callbacks can outlive the presenter
	// thread, and a captured reference would then point at freed memory.
	void Present(std::shared_ptr<Presenter> state)
	{
		if (state->failed.load())
			return;
		if (state->Pending() >= 2)
		{
			HostTuning::Count(HostTuning::GetStats().fgBacklog);
			return;
		}
		// Take the drawable first and let it pace the presenter. The layer has three:
		// one on screen, one queued, and the third comes free only at a refresh, so
		// nextDrawable returns around a vsync (reports: ~7-9 ms of 8.3). Choosing the
		// picture before that wait made it late by the time it could be drawn; chosen
		// after it, it is meant for a slot that is still ahead.
		const double waitStart = CACurrentMediaTime();
		auto drawable = [state->layer nextDrawable];
		HostTuning::Count(HostTuning::GetStats().fgDrawableWaitUs, uint64_t((CACurrentMediaTime() - waitStart) * 1e6));
		HostTuning::Count(HostTuning::GetStats().fgDrawableCalls);
		if (!drawable)
		{
			HostTuning::Count(HostTuning::GetStats().fgDrawableWaits);
			return;
		}
		if (state->stopped.load() || state->failed.load() || PerfTelemetry::AppInBackground().load() ||
			!(WindowSystem::GetWindowInfo().visible_outputs.load() & 1u))
			return;

		std::shared_ptr<Image> a, b;
		double position = 1.0, target = 0.0, refresh = 0.0;
		uint64_t generation = 0, epoch = 0;
		unsigned steps = 0;
		{
			std::lock_guard lock(state->mutex);
			refresh = state->refresh;
			// The first display slot at least a fifth of a refresh from now (the GPU work
			// takes ~1 ms), and never one that already has a picture.
			const double now = CACurrentMediaTime();
			target = state->target;
			if (target < now + 0.2 * refresh)
				target += std::ceil((now + 0.2 * refresh - target) / refresh) * refresh;
			if (target < state->lastSlot + 0.5 * refresh)
				target = state->lastSlot + refresh;
			generation = state->generation;
			epoch = state->meterSession;
			if (state->shownGeneration != generation)
			{
				state->shownGeneration = generation;
				state->shownFirst = state->shownSecond = 0;
				state->shownPosition = -1.0;
			}

			// Collect the images the GPU has finished, oldest first.
			std::vector<std::shared_ptr<Image>> ready;
			for (const auto& image : state->history)
			{
				const auto status = image->producer.status;
				if (status == MTLCommandBufferStatusError)
					continue;
				if (status != MTLCommandBufferStatusCompleted)
					break;
				if (!image->measured)
				{
					image->measured = true;
					const double end = image->producer.GPUEndTime;
					if (end > 0.0)
						state->timeline.Ready(end - image->time);
				}
				ready.push_back(image);
			}
			if (ready.empty() || CACurrentMediaTime() - ready.back()->time > kHistoryGap)
				return;

			if (!state->timeline.Interpolates(refresh))
			{
				// The game already runs at the display rate: show the newest image.
				a = b = ready.back();
			}
			else
			{
				const double playback = state->timeline.Playback(target, refresh);
				if (playback <= ready.front()->time)
				{
					a = b = ready.front();
					HostTuning::Count(HostTuning::GetStats().fgStarved);
				}
				else
				{
					a = b = ready.back();
					for (size_t i = 1; i < ready.size(); ++i)
					{
						if (playback > ready[i]->time)
							continue;
						a = ready[i - 1];
						b = ready[i];
						const double span = b->time - a->time;
						position = span > 0.0 ? std::clamp((playback - a->time) / span, 0.0, 1.0) : 1.0;
						break;
					}
					if (a == b)
						HostTuning::Count(HostTuning::GetStats().fgStarved);
				}
				steps = state->timeline.Steps(refresh);
				if (steps && a != b)
				{
					const double locked = std::round(position * steps) / steps;
					state->timeline.Nudge((locked - position) * (b->time - a->time));
					position = locked;
				}
			}
			state->UpdateBrake(now);
			if (state->braking && a != b)
			{
				// At most one generated picture per real frame: the one halfway. The other slots repeat a picture
				// that is already on screen, which costs no GPU time.
				const double held = position < 0.25 ? 0.0 : (position < 0.75 ? 0.5 : 1.0);
				if (held != position)
					HostTuning::Count(HostTuning::GetStats().fgBraked);
				position = held;
			}
			if (position <= 0.001)
				b = a;
			if (position >= 0.999 || a == b)
			{
				a = b;
				position = 1.0;
			}
			// The display keeps showing the last picture: sending it again would only
			// hold another drawable from the three the layer has.
			if (a->id == state->shownFirst && b->id == state->shownSecond && std::abs(position - state->shownPosition) < 1e-3)
			{
				HostTuning::Count(HostTuning::GetStats().fgRepeated);
				return;
			}
		}

		auto output = drawable.texture;
		if (output.width != b->texture.width || output.height != b->texture.height ||
			output.pixelFormat != b->texture.pixelFormat)
			return;

		auto command = [state->queue commandBuffer];
		if (!command)
			return;
		const size_t format = output.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB ? 1 : 0;
		bool interpolate = a != b;
		Motion* motion = nullptr;
		if (interpolate)
		{
			motion = MotionFor(*state, a, b);
			interpolate = motion->Prepare(state->device, b->texture);
			if (interpolate)
			{
				motion->Analyze(command, state->pipelines, a->texture, b->texture, a->id, b->id);
				motion->Project(command, state->pipelines, a->texture, b->texture, float(position));
			}
			else
			{
				a = position < 0.5 ? a : b;
				b = a;
				position = 1.0;
			}
		}

		auto pass = [MTLRenderPassDescriptor renderPassDescriptor];
		pass.colorAttachments[0].texture = output;
		pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
		pass.colorAttachments[0].storeAction = MTLStoreActionStore;
		auto render = [command renderCommandEncoderWithDescriptor:pass];
		if (!render)
		{
			state->failed.store(true);
			HostTuning::Count(HostTuning::GetStats().fgFailures);
			return;
		}
		[render setRenderPipelineState:interpolate ? state->pipelines.interpolate[format] : state->pipelines.copy[format]];
		if (interpolate)
		{
			motion->Bind(render, a->texture, b->texture, float(position));
		}
		else
			[render setFragmentTexture:b->texture atIndex:0];
		[render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[render endEncoding];

		// Keep the pool entries leased until this GPU read has finished.
		[command addCompletedHandler:^(id<MTLCommandBuffer> finished) {
			(void)a;
			(void)b;
			state->inFlight.fetch_sub(1);
			if (finished.status == MTLCommandBufferStatusError)
			{
				state->failed.store(true);
				HostTuning::Count(HostTuning::GetStats().fgFailures);
			}
			else if (interpolate && finished.GPUEndTime > finished.GPUStartTime)
			{
				HostTuning::Count(HostTuning::GetStats().fgGenerateUs, uint64_t((finished.GPUEndTime - finished.GPUStartTime) * 1e6));
				HostTuning::Count(HostTuning::GetStats().fgGenerateCount);
			}
		}];
		[drawable addPresentedHandler:^(id<MTLDrawable> shown) {
			const double time = shown.presentedTime;
			if (state->stopped.load())
				return;
			if (!(time > 0.0))
			{
				HostTuning::Count(HostTuning::GetStats().fgNotShown);
				return;
			}
			meter().Record(epoch, time, interpolate);
			PerfTelemetry::Get().tvPresents.fetch_add(1, std::memory_order_relaxed);
			LatteWait::Get().presentedFrames.fetch_add(1, std::memory_order_relaxed);
			if (interpolate)
				HostTuning::Count(HostTuning::GetStats().fgGenerated);
		}];

		{
			std::lock_guard lock(state->mutex);
			if (state->stopped.load() || generation != state->generation)
				return;
			state->shownFirst = a->id;
			state->shownSecond = b->id;
			state->shownPosition = position;
			state->lastSlot = target;
		}
		state->inFlight.fetch_add(1);
		state->recent[state->recentNext] = command;
		state->recentNext = (state->recentNext + 1) % state->recent.size();
		// Present as soon as the GPU is done, i.e. at the next vsync, which is the slot
		// the picture was made for. Scheduling it further out with atTime: only kept
		// more drawables queued: nextDrawable then waited ~11 ms and the output settled
		// at ~90 fps on a 120 Hz display.
		[command presentDrawable:drawable];
		[command commit];
	}

	// Runs the motion analysis of the newest finished pair as soon as it exists, in
	// its own command buffer, so the generated pictures only pay for projecting.
	void Prefetch(std::shared_ptr<Presenter> state)
	{
		std::shared_ptr<Image> a, b;
		{
			std::lock_guard lock(state->mutex);
			if (state->failed.load() || !state->timeline.Interpolates(state->refresh))
				return;
			for (const auto& image : state->history)
			{
				if (image->producer.status != MTLCommandBufferStatusCompleted)
					break;
				a = b;
				b = image;
			}
			if (!a || !b)
				return;
		}
		for (const auto& motion : state->motions)
			if (motion.first == a->id && motion.second == b->id)
				return;
		auto* motion = MotionFor(*state, a, b);
		if (!motion->Prepare(state->device, b->texture))
			return;
		auto command = [state->queue commandBuffer];
		if (!command)
			return;
		motion->Analyze(command, state->pipelines, a->texture, b->texture, a->id, b->id);
		[command addCompletedHandler:^(id<MTLCommandBuffer> finished) {
			(void)a;
			(void)b;
			if (finished.status == MTLCommandBufferStatusError)
			{
				state->failed.store(true);
				HostTuning::Count(HostTuning::GetStats().fgFailures);
			}
			else if (finished.GPUEndTime > finished.GPUStartTime)
			{
				HostTuning::Count(HostTuning::GetStats().fgAnalysisUs, uint64_t((finished.GPUEndTime - finished.GPUStartTime) * 1e6));
				HostTuning::Count(HostTuning::GetStats().fgAnalysisCount);
			}
		}];
		[command commit];
	}

	void RunPresenter(std::shared_ptr<Presenter> state)
	{
		@autoreleasepool
		{
#if TARGET_OS_IPHONE
			pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#endif
			state->queue = [state->device newCommandQueue];
			if (!state->queue || !state->pipelines.Build(state->device))
			{
				state->failed.store(true);
				return;
			}
			state->ready.store(true);
		}
		uint64_t seen = 0;
		std::unique_lock lock(state->mutex);
		for (;;)
		{
			state->wake.wait(lock, [&] { return state->stopped.load() || seen != state->tick; });
			if (state->stopped.load())
				break;
			if (seen != 0 && state->tick > seen + 1)
				HostTuning::GetStats().fgMissedTicks.fetch_add(state->tick - seen - 1, std::memory_order_relaxed);
			seen = state->tick;
			lock.unlock();
			@autoreleasepool
			{
				if (!PerfTelemetry::AppInBackground().load() &&
					(WindowSystem::GetWindowInfo().visible_outputs.load() & 1u))
				{
					Prefetch(state);
					Present(state);
				}
			}
			lock.lock();
		}
	}
}

struct MetalFrameGen::State
{
	std::shared_ptr<Presenter> presenter = std::make_shared<Presenter>();
	std::array<std::shared_ptr<Image>, kCaptureSlots> slots{};
	std::shared_ptr<Image> capture;
	std::thread worker;
#if TARGET_OS_IPHONE
	EspressUFGDisplayClock* clock = nil;
#endif
	uint32_t width = 0, height = 0;
	MTLPixelFormat format = MTLPixelFormatInvalid;
	uint64_t nextID = 0;
	bool active = false;
	double retryAt = 0.0;
};

MetalFrameGen::MetalFrameGen(MTL::Device* device, CA::MetalLayer* layer) : m_state(std::make_unique<State>())
{
#if TARGET_OS_IPHONE
	auto& state = *m_state;
	state.presenter->device = (__bridge id<MTLDevice>)(void*)device;
	state.presenter->layer = (__bridge CAMetalLayer*)(void*)layer;
	state.presenter->meterSession = meter().Reset();
	state.clock = [[EspressUFGDisplayClock alloc] initWithPresenter:state.presenter];
	state.worker = std::thread(RunPresenter, state.presenter);
	EspressUFGDisplayClock* clock = state.clock;
	dispatch_async(dispatch_get_main_queue(), ^{ [clock start]; });
#else
	(void)device;
	(void)layer;
#endif
}

MetalFrameGen::~MetalFrameGen()
{
	auto& state = *m_state;
	{
		std::lock_guard lock(state.presenter->mutex);
		state.presenter->stopped.store(true);
		state.presenter->history.clear();
	}
	state.presenter->wake.notify_one();
#if TARGET_OS_IPHONE
	EspressUFGDisplayClock* clock = state.clock;
	dispatch_async(dispatch_get_main_queue(), ^{ [clock stop]; });
#endif
	if (state.worker.joinable())
		state.worker.join();
	if (state.active)
		meter().Reset();
}

MTL::Texture* MetalFrameGen::BeginCapture(uint32_t width, uint32_t height, bool srgb)
{
	auto& state = *m_state;
	if (!state.presenter->ready.load() || state.presenter->failed.load() || width == 0 || height == 0)
		return nullptr;
	const auto format = srgb ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatBGRA8Unorm;
	if (state.width != width || state.height != height || state.format != format)
	{
		InvalidateHistory();
		state.width = width;
		state.height = height;
		state.format = format;
		state.active = false;
		state.retryAt = 0.0;
	}
	if (state.capture)
		return (MTL::Texture*)(__bridge void*)state.capture->texture;
	const double now = CACurrentMediaTime();
	if (now < state.retryAt)
		return nullptr;
#if TARGET_OS_IPHONE
	if (!state.active)
	{
		const uint64_t needed = (64ull << 20) + 24ull * width * height;
		if (os_proc_available_memory() < needed)
		{
			state.retryAt = now + 1.0;
			return nullptr;
		}
	}
#endif
	for (auto& slot : state.slots)
	{
		if (slot && slot.use_count() != 1)
			continue;
		if (!slot)
		{
			auto texture = makeTexture(state.presenter->device, format, width, height, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
			if (!texture)
			{
				state.retryAt = now + 1.0;
				return nullptr;
			}
			slot = std::make_shared<Image>();
			slot->texture = texture;
		}
		state.capture = slot;
		state.active = true;
		return (MTL::Texture*)(__bridge void*)slot->texture;
	}
	HostTuning::Count(HostTuning::GetStats().fgCaptureFull);
	return nullptr;
}

bool MetalFrameGen::OwnsLayer() const
{
	return m_state->active && !m_state->presenter->failed.load();
}

void MetalFrameGen::SubmitCapture(MTL::CommandBuffer* commandBuffer)
{
	auto& state = *m_state;
	auto image = std::move(state.capture);
	if (!image || !commandBuffer)
		return;
	image->id = ++state.nextID;
	image->time = CACurrentMediaTime();
	image->producer = (__bridge id<MTLCommandBuffer>)(void*)commandBuffer;
	image->measured = false;
	meter().Source(image->time);
	state.presenter->Submit(image);
}

void MetalFrameGen::RelieveMemoryPressure()
{
	InvalidateHistory();
	m_state->active = false;
	m_state->retryAt = CACurrentMediaTime() + 1.0;
}

void MetalFrameGen::InvalidateHistory()
{
	auto& state = *m_state;
	state.capture.reset();
	state.slots = {};
	std::lock_guard lock(state.presenter->mutex);
	++state.presenter->generation;
	state.presenter->history.clear();
	state.presenter->timeline.Reset();
	state.presenter->meterSession = meter().Reset();
}

MetalFrameGen::Rates MetalFrameGen::DisplayRates()
{
	return meter().Read();
}
