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

	struct Grid
	{
		uint32_t width, height;
		float phase;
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
		id<MTLComputePipelineState> regions, camera, refine, project;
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
			regions = compute(@"fg_regions");
			camera = compute(@"fg_camera");
			refine = compute(@"fg_refine");
			project = compute(@"fg_project");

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
			return regions && camera && refine && project && copy[0] && copy[1] && interpolate[0] && interpolate[1];
		}
	};

	void dispatchGrid(id<MTLComputeCommandEncoder> encoder, id<MTLComputePipelineState> pipeline, uint32_t width, uint32_t height)
	{
		const NSUInteger x = pipeline.threadExecutionWidth;
		const NSUInteger y = std::min<NSUInteger>(4, pipeline.maxTotalThreadsPerThreadgroup / x);
		[encoder dispatchThreads:MTLSizeMake(width, height, 1) threadsPerThreadgroup:MTLSizeMake(x, y, 1)];
	}

	struct Motion
	{
		struct Direction
		{
			id<MTLTexture> regions, field;
			id<MTLBuffer> model, projection;
		};
		std::array<Direction, 2> directions{};
		Grid grid{};
		uint64_t first = 0, second = 0;

		bool Prepare(id<MTLDevice> device, id<MTLTexture> source)
		{
			const double scale = std::min(1.0, double(kMatchingExtent) / double(std::max(source.width, source.height)));
			const uint32_t width = std::max(1u, uint32_t(source.width * scale));
			const uint32_t height = std::max(1u, uint32_t(source.height * scale));
			if (grid.width == width && grid.height == height && directions[1].projection)
				return true;
			*this = {};
			grid = {width, height, 0.0f};
			for (auto& direction : directions)
			{
				constexpr auto usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
				direction.regions = makeTexture(device, MTLPixelFormatRGBA16Float, (width + 7) / 8, (height + 7) / 8, usage);
				direction.field = makeTexture(device, MTLPixelFormatRGBA16Float, (width + 3) / 4, (height + 3) / 4, usage);
				direction.model = [device newBufferWithLength:24 options:MTLResourceStorageModePrivate];
				direction.projection = [device newBufferWithLength:size_t(width) * height * sizeof(uint32_t) options:MTLResourceStorageModePrivate];
				if (!direction.regions || !direction.field || !direction.model || !direction.projection)
				{
					*this = {};
					return false;
				}
			}
			return true;
		}

		// Both directions run in one concurrent compute pass: they share no
		// resource, so each stage of one overlaps the same stage of the other, and a
		// barrier only separates the stages. One pass instead of six.
		void Analyze(id<MTLCommandBuffer> command, const Pipelines& pipelines, id<MTLTexture> a, id<MTLTexture> b, uint64_t idA, uint64_t idB)
		{
			if (first == idA && second == idB)
				return;
			first = idA;
			second = idB;
			auto encoder = [command computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent];
			const std::array<std::pair<id<MTLTexture>, id<MTLTexture>>, 2> sources{{{a, b}, {b, a}}};
			[encoder setComputePipelineState:pipelines.regions];
			[encoder setBytes:&grid length:sizeof(grid) atIndex:0];
			for (size_t i = 0; i < directions.size(); ++i)
			{
				[encoder setTexture:sources[i].first atIndex:0];
				[encoder setTexture:sources[i].second atIndex:1];
				[encoder setTexture:directions[i].regions atIndex:2];
				dispatchGrid(encoder, pipelines.regions, (uint32_t)directions[i].regions.width, (uint32_t)directions[i].regions.height);
			}
			[encoder memoryBarrierWithScope:MTLBarrierScopeTextures | MTLBarrierScopeBuffers];
			[encoder setComputePipelineState:pipelines.camera];
			for (auto& direction : directions)
			{
				[encoder setTexture:direction.regions atIndex:0];
				[encoder setBuffer:direction.model offset:0 atIndex:0];
				[encoder dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
			}
			[encoder memoryBarrierWithScope:MTLBarrierScopeTextures | MTLBarrierScopeBuffers];
			[encoder setComputePipelineState:pipelines.refine];
			[encoder setBytes:&grid length:sizeof(grid) atIndex:0];
			for (size_t i = 0; i < directions.size(); ++i)
			{
				[encoder setTexture:sources[i].first atIndex:0];
				[encoder setTexture:sources[i].second atIndex:1];
				[encoder setTexture:directions[i].regions atIndex:2];
				[encoder setTexture:directions[i].field atIndex:3];
				[encoder setBuffer:directions[i].model offset:0 atIndex:1];
				dispatchGrid(encoder, pipelines.refine, (uint32_t)directions[i].field.width, (uint32_t)directions[i].field.height);
			}
			[encoder endEncoding];
		}

		void Project(id<MTLCommandBuffer> command, const Pipelines& pipelines, id<MTLTexture> a, id<MTLTexture> b, float phase)
		{
			auto clear = [command blitCommandEncoder];
			for (const auto& direction : directions)
				[clear fillBuffer:direction.projection range:NSMakeRange(0, direction.projection.length) value:0];
			[clear endEncoding];

			// The two projections write separate buffers: one concurrent pass.
			auto encoder = [command computeCommandEncoderWithDispatchType:MTLDispatchTypeConcurrent];
			[encoder setComputePipelineState:pipelines.project];
			Grid params = grid;
			for (size_t i = 0; i < directions.size(); ++i)
			{
				params.phase = i == 0 ? phase : 1.0f - phase;
				[encoder setTexture:i == 0 ? a : b atIndex:0];
				[encoder setTexture:i == 0 ? b : a atIndex:1];
				[encoder setTexture:directions[i].field atIndex:2];
				[encoder setTexture:directions[1 - i].field atIndex:3];
				[encoder setBytes:&params length:sizeof(params) atIndex:0];
				[encoder setBuffer:directions[i].projection offset:0 atIndex:1];
				dispatchGrid(encoder, pipelines.project, grid.width, grid.height);
			}
			[encoder endEncoding];
		}
	};


	struct DisplayMeter
	{
		std::mutex mutex;
		uint64_t session = 0;
		std::deque<std::pair<double, bool>> presentations;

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
			const size_t generated = std::count_if(std::next(presentations.begin()), presentations.end(),
				[](const auto& entry) { return entry.second; });
			return {double(presentations.size() - 1) / span, double(generated) / span};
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
		std::array<Motion, 2> motions;
		size_t lastMotion = 0;
		std::mutex mutex;
		std::condition_variable wake;
		std::deque<std::shared_ptr<Image>> history;
		Timeline timeline;
		std::atomic<bool> ready{false}, failed{false}, stopped{false};
		std::atomic<unsigned> inFlight{0};
		uint64_t generation = 0, meterSession = 0, tick = 0;
		double target = 0.0, refresh = 1.0 / 60.0;
		// What the display shows: the original image id, or the pair and step of a
		// generated picture, so the same picture is never sent twice.
		uint64_t shownFirst = 0, shownSecond = 0, shownGeneration = 0;
		double shownPosition = -1.0;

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
		std::shared_ptr<Image> a, b;
		double position = 1.0, target = 0.0, refresh = 0.0;
		uint64_t generation = 0, epoch = 0;
		unsigned steps = 0;
		{
			std::lock_guard lock(state->mutex);
			if (state->failed.load())
				return;
			target = state->target;
			refresh = state->refresh;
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
			if (position <= 0.001)
				b = a;
			if (position >= 0.999 || a == b)
			{
				a = b;
				position = 1.0;
			}
			// The display keeps showing the last picture: never send it again.
			if (a->id == state->shownFirst && b->id == state->shownSecond && std::abs(position - state->shownPosition) < 1e-3)
				return;
		}

		if (state->inFlight.load() >= 2)
		{
			HostTuning::Count(HostTuning::GetStats().fgBacklog);
			return;
		}
		if (CACurrentMediaTime() > target)
		{
			HostTuning::Count(HostTuning::GetStats().fgLate);
			return;
		}
		auto drawable = [state->layer nextDrawable];
		if (!drawable)
		{
			HostTuning::Count(HostTuning::GetStats().fgDrawableWaits);
			return;
		}
		if (state->stopped.load() || state->failed.load() || PerfTelemetry::AppInBackground().load() ||
			!(WindowSystem::GetWindowInfo().visible_outputs.load() & 1u))
			return;
		// Waiting for the drawable used up the slot: an original still makes the
		// next refresh, a generated picture would not.
		if (a != b && CACurrentMediaTime() > target - 0.25 * refresh)
		{
			a = position < 0.5 ? a : b;
			b = a;
			position = 1.0;
			HostTuning::Count(HostTuning::GetStats().fgLate);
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
			Grid params = motion->grid;
			params.phase = float(position);
			[render setFragmentTexture:a->texture atIndex:0];
			[render setFragmentTexture:b->texture atIndex:1];
			[render setFragmentTexture:motion->directions[0].field atIndex:2];
			[render setFragmentTexture:motion->directions[1].field atIndex:3];
			[render setFragmentBytes:&params length:sizeof(params) atIndex:0];
			[render setFragmentBuffer:motion->directions[0].projection offset:0 atIndex:1];
			[render setFragmentBuffer:motion->directions[1].projection offset:0 atIndex:2];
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
		}
		state->inFlight.fetch_add(1);
		[command presentDrawable:drawable atTime:std::max(target, CACurrentMediaTime())];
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
				HostTuning::GetStats().fgLate.fetch_add(state->tick - seen - 1, std::memory_order_relaxed);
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
