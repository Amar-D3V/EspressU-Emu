#pragma once

// Frame generation shaders. The motion estimation follows the approach of the
// 77U frame generator (https://github.com/77emul/77U-BETA, MPL-2.0): colour patch
// matching on a <=320 px image, a wide scout search, a global camera model fitted
// from random triples, per-cell refinement against camera and local candidates,
// a wide object search, propagation, edge-aware upsampling, forward splatting of
// the source pixels into the in-between image and a validated inverse warp.
inline constexpr const char* kFrameGenShaderSource = R"MSL(
#include <metal_stdlib>
using namespace metal;

constexpr sampler linearClamp(coord::normalized, address::clamp_to_edge, filter::linear);

// ---------------------------------------------------------------- output passes

struct Vertex { float4 position [[position]]; float2 uv; };

vertex Vertex fg_vertex(uint id [[vertex_id]])
{
	const float2 corner = float2(id == 2 ? 3.0 : -1.0, id == 0 ? -3.0 : 1.0);
	return { float4(corner, 0, 1), float2(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5) };
}

fragment float4 fg_copy(Vertex in [[stage_in]], texture2d<float> source [[texture(0)]])
{
	return source.sample(linearClamp, in.uv);
}

// ---------------------------------------------------------------- matching helpers

// Motion costs penalise long vectors a little so flat areas stay still.
constant float kLengthCost = 0.00015;

// Turns a matching residual into a 0..1 confidence.
inline float confidenceOf(float residual) { return 1.0 - smoothstep(0.035, 0.13, residual); }

// A 3x3 colour patch of the source image around a point (in pixels of the
// matching image), sampled with the given spacing.
struct Patch { float3 c[9]; };

inline Patch patchAt(texture2d<float> image, float2 at, float2 texel, float spacing)
{
	Patch patch;
	for (int i = 0; i < 9; ++i)
		patch.c[i] = image.sample(linearClamp, (at + float2(i % 3 - 1, i / 3 - 1) * spacing) * texel).rgb;
	return patch;
}

// Mean absolute colour difference between a patch and the other image displaced by v.
inline float patchError(thread const Patch& patch, texture2d<float> other, float2 at, float2 v, float2 texel, float spacing)
{
	float error = 0;
	for (int i = 0; i < 9; ++i)
		error += dot(abs(patch.c[i] - other.sample(linearClamp, (at + float2(i % 3 - 1, i / 3 - 1) * spacing + v) * texel).rgb), float3(1.0 / 3.0));
	return error / 9.0;
}

// Structure term on a wide (8 px) ring: edges must stay edges. It tells apart
// repeating textures that the small patch alone confuses.
inline float ringError(thread const Patch& ring, texture2d<float> other, float2 at, float2 v, float2 texel)
{
	const float3 anchor = other.sample(linearClamp, (at + v) * texel).rgb;
	float error = 0;
	for (int i = 0; i < 9; ++i)
	{
		const float3 colour = other.sample(linearClamp, (at + float2(i % 3 - 1, i / 3 - 1) * 8.0 + v) * texel).rgb;
		const float edgeA = smoothstep(0.15, 0.4, length(ring.c[i] - ring.c[4]));
		const float edgeB = smoothstep(0.15, 0.4, length(colour - anchor));
		error += 0.08 * abs(edgeA - edgeB) + 0.25 * min(0.025, dot(abs(ring.c[i] - colour), float3(1.0 / 3.0)));
	}
	return error / 9.0;
}

inline float localCost(thread const Patch& detail, thread const Patch& ring, texture2d<float> other, float2 at, float2 v, float2 texel)
{
	return patchError(detail, other, at, v, texel, 2.0) + ringError(ring, other, at, v, texel) + length(v) * kLengthCost;
}

// Lane-parallel argmin over one SIMD group; ties go to the lowest lane, which is
// what a serial scan in lane order would pick.
inline void simdPick(float cost, float2 v, thread float& best, thread float2& motion)
{
	const float m = simd_min(cost);
	if (m < best)
	{
		const uint lane = ctz(uint(static_cast<simd_vote::vote_t>(simd_ballot(cost == m))));
		best = m;
		motion = simd_shuffle(v, ushort(lane));
	}
}

// The same within each 16-lane half, so two searches advance side by side.
inline void halfPick(float cost, float2 v, uint lane, thread float& best, thread float2& motion)
{
	float m = cost;
	uint index = lane;
	for (ushort offset = 8; offset > 0; offset >>= 1)
	{
		const float otherCost = simd_shuffle_xor(m, offset);
		const uint otherIndex = simd_shuffle_xor(index, offset);
		if (otherCost < m || (otherCost == m && otherIndex < index))
		{
			m = otherCost;
			index = otherIndex;
		}
	}
	if (m < best)
	{
		best = m;
		motion = simd_shuffle(v, ushort(index));
	}
}

// The four lowest (cost, id) entries, sorted.
struct Best4 { float cost[4]; float2 v[4]; uint id[4]; };

inline Best4 best4() { return { {INFINITY, INFINITY, INFINITY, INFINITY}, {0, 0, 0, 0}, {~0u, ~0u, ~0u, ~0u} }; }

inline void keep(thread Best4& b, float cost, float2 v, uint id)
{
	for (uint i = 0; i < 4; ++i)
	{
		if (cost < b.cost[i] || (cost == b.cost[i] && id < b.id[i]))
		{
			for (uint j = 3; j > i; --j)
			{
				b.cost[j] = b.cost[j - 1];
				b.v[j] = b.v[j - 1];
				b.id[j] = b.id[j - 1];
			}
			b.cost[i] = cost;
			b.v[i] = v;
			b.id[i] = id;
			return;
		}
	}
}

// Tree-merges every thread's four into the group's four at index 0..3.
inline void mergeBest4(thread const Best4& own, threadgroup float* costs, threadgroup float2* vectors, threadgroup uint* ids, uint tid, uint threads)
{
	for (uint i = 0; i < 4; ++i)
	{
		costs[tid * 4 + i] = own.cost[i];
		vectors[tid * 4 + i] = own.v[i];
		ids[tid * 4 + i] = own.id[i];
	}
	for (uint stride = threads / 2; stride > 0; stride /= 2)
	{
		threadgroup_barrier(mem_flags::mem_threadgroup);
		if (tid >= stride)
			continue;
		float ca[4], cb[4];
		float2 va[4], vb[4];
		uint ia[4], ib[4];
		for (uint i = 0; i < 4; ++i)
		{
			ca[i] = costs[tid * 4 + i]; va[i] = vectors[tid * 4 + i]; ia[i] = ids[tid * 4 + i];
			cb[i] = costs[(tid + stride) * 4 + i]; vb[i] = vectors[(tid + stride) * 4 + i]; ib[i] = ids[(tid + stride) * 4 + i];
		}
		uint x = 0, y = 0;
		for (uint k = 0; k < 4; ++k)
		{
			const bool second = cb[y] < ca[x] || (cb[y] == ca[x] && ib[y] < ia[x]);
			costs[tid * 4 + k] = second ? cb[y] : ca[x];
			vectors[tid * 4 + k] = second ? vb[y] : va[x];
			ids[tid * 4 + k] = second ? ib[y] : ia[x];
			if (second) ++y; else ++x;
		}
	}
	threadgroup_barrier(mem_flags::mem_threadgroup);
}

// The camera model (an affine motion field) stored in a 3x1 texture.
inline float2 cameraAt(texture2d<float, access::read> camera, float2 uv)
{
	const float2 at = uv - 0.5;
	return camera.read(uint2(0, 0)).xy + camera.read(uint2(1, 0)).xy * at.x + camera.read(uint2(2, 0)).xy * at.y;
}

// ---------------------------------------------------------------- analysis passes

// Downscaled luma; its size defines the matching image.
kernel void fg_luma(texture2d<float> image [[texture(0)]], texture2d<float, access::write> luma [[texture(1)]],
	uint2 p [[thread_position_in_grid]])
{
	const uint2 size = uint2(luma.get_width(), luma.get_height());
	if (any(p >= size))
		return;
	const float2 uv = (float2(p) + 0.5) / float2(size), d = 0.25 / float2(size);
	const float3 c = (image.sample(linearClamp, uv + d).rgb + image.sample(linearClamp, uv - d).rgb +
		image.sample(linearClamp, uv + float2(d.x, -d.y)).rgb + image.sample(linearClamp, uv + float2(-d.x, d.y)).rgb) * 0.25;
	luma.write(float4(dot(c, float3(0.299, 0.587, 0.114))), p);
}

// Local motion per 8x8 region: a 5x5 integer search, then sub-pixel steps.
// One SIMD group per region, two regions per 64-thread group.
kernel void fg_match(texture2d<float> luma [[texture(0)]], texture2d<float, access::write> field [[texture(2)]],
	texture2d<float> from [[texture(5)]], texture2d<float> to [[texture(6)]],
	uint2 group [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]])
{
	const uint lane = tid % 32;
	const uint2 p = uint2(group.x * 2 + tid / 32, group.y);
	if (any(p >= uint2(field.get_width(), field.get_height())))
		return;
	const float2 size = float2(luma.get_width(), luma.get_height()), texel = 1.0 / size;
	const float2 at = (float2(p) + 0.5) * size / float2(field.get_width(), field.get_height());
	const Patch patch = patchAt(from, at, texel, 4.0);
	float best = patchError(patch, to, at, 0, texel, 4.0);
	float2 motion = 0;
	if (best == 0)
	{
		if (lane == 0)
			field.write(float4(0, 0, 0, 0), p);
		return;
	}
	{
		const float2 v = float2(int(lane % 5) - 2, int(lane / 5) - 2);
		simdPick(lane < 25 ? patchError(patch, to, at, v, texel, 4.0) + length(v) * kLengthCost : INFINITY, v, best, motion);
	}
	for (uint pass = 0; pass < 2; ++pass)
	{
		// Scouts (every 4th region) that still match badly get the wide search
		// next, so their second refinement is wasted.
		if (pass == 1 && best > 0.002 && p.x % 4 == 0 && p.y % 4 == 0)
			break;
		for (float step = 0.5; step >= 0.125; step *= 0.5)
		{
			const float2 v = motion + float2(int(lane % 3) - 1, int(lane / 3) - 1) * step;
			simdPick(lane < 9 ? patchError(patch, to, at, v, texel, 4.0) + length(v) * kLengthCost : INFINITY, v, best, motion);
		}
	}
	if (lane == 0)
		field.write(float4(motion, best, patchError(patch, to, at, motion, texel, 4.0)), p);
}

// Refines a sorted Best4 (shared[0..3]) with a 5x5 integer step and three halving
// 3x3 steps per seed, in parallel. Result: shared costs/vectors[0..3]. cost(v) is
// the caller's cost function, given as a macro body using `trial`.
#define FG_REFINE_FOUR(THREADS, COST) \
	threadgroup float trialCosts[100]; \
	threadgroup float2 trialVectors[100]; \
	for (uint c = tid; c < 100; c += THREADS) \
	{ \
		const uint k = c % 25; \
		const float2 trial = vectors[c / 25] + float2(int(k % 5) - 2, int(k / 5) - 2); \
		trialCosts[c] = COST; \
		trialVectors[c] = trial; \
	} \
	threadgroup_barrier(mem_flags::mem_threadgroup); \
	if (tid < 4) \
	{ \
		float seedBest = startFromSeed ? costs[tid] : INFINITY; \
		float2 v = vectors[tid]; \
		for (uint k = 0; k < 25; ++k) \
			if (trialCosts[tid * 25 + k] < seedBest) { seedBest = trialCosts[tid * 25 + k]; v = trialVectors[tid * 25 + k]; } \
		costs[tid] = seedBest; \
		vectors[tid] = v; \
	} \
	for (float step = 0.5; step >= 0.125; step *= 0.5) \
	{ \
		threadgroup_barrier(mem_flags::mem_threadgroup); \
		if (tid < 36) \
		{ \
			const uint k = tid % 9; \
			const float2 trial = vectors[tid / 9] + float2(int(k % 3) - 1, int(k / 3) - 1) * step; \
			trialCosts[tid] = COST; \
			trialVectors[tid] = trial; \
		} \
		threadgroup_barrier(mem_flags::mem_threadgroup); \
		if (tid < 4) \
		{ \
			float seedBest = costs[tid]; \
			float2 v = vectors[tid]; \
			for (uint k = 0; k < 9; ++k) \
				if (trialCosts[tid * 9 + k] < seedBest) { seedBest = trialCosts[tid * 9 + k]; v = trialVectors[tid * 9 + k]; } \
			costs[tid] = seedBest; \
			vectors[tid] = v; \
		} \
	} \
	threadgroup_barrier(mem_flags::mem_threadgroup);

constant uint kScoutThreads = 256;
constant uint kWideThreads = 64;

// Wide search (+-32 px) at one scout region per 4x4 block. The other regions of
// the block pass their local result through. One group per block.
kernel void fg_scout(texture2d<float, access::read> local [[texture(0)]], texture2d<float> luma [[texture(1)]],
	texture2d<float, access::write> result [[texture(2)]],
	texture2d<float> from [[texture(5)]], texture2d<float> to [[texture(6)]],
	uint2 group [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]])
{
	const uint2 p = group * 4, size = uint2(result.get_width(), result.get_height());
	if (any(p >= size))
		return;
	if (tid > 0 && tid < 16)
	{
		const uint2 q = p + uint2(tid % 4, tid / 4);
		if (all(q < size))
		{
			const float4 cell = local.read(q);
			result.write(float4(cell.xy, confidenceOf(cell.w), cell.w), q);
		}
	}
	const float4 own = local.read(p);
	if (own.z <= 0.002)
	{
		if (tid == 0)
			result.write(float4(own.xy, confidenceOf(own.w), own.w), p);
		return;
	}
	const float2 lumaSize = float2(luma.get_width(), luma.get_height()), texel = 1.0 / lumaSize;
	const float2 at = (float2(p) + 0.5) * lumaSize / float2(size);
	const Patch patch = patchAt(from, at, texel, 4.0);
	Best4 mine = best4();
	for (uint c = tid; c < 33 * 33; c += kScoutThreads)
	{
		const float2 v = (float2(c % 33, c / 33) - 16.0) * 2.0;
		keep(mine, patchError(patch, to, at, v, texel, 4.0) + length(v) * kLengthCost, v, c);
	}
	threadgroup float costs[kScoutThreads * 4];
	threadgroup float2 vectors[kScoutThreads * 4];
	threadgroup uint ids[kScoutThreads * 4];
	mergeBest4(mine, costs, vectors, ids, tid, kScoutThreads);
	const bool startFromSeed = false;
	FG_REFINE_FOUR(kScoutThreads, patchError(patch, to, at, trial, texel, 4.0) + length(trial) * kLengthCost)
	float best = own.z;
	float2 motion = own.xy;
	for (uint i = 0; i < 4; ++i)
		if (costs[i] < best) { best = costs[i]; motion = vectors[i]; }
	for (float step = 0.5; step >= 0.125; step *= 0.5)
	{
		threadgroup_barrier(mem_flags::mem_threadgroup);
		if (tid < 9)
		{
			const float2 trial = motion + float2(int(tid % 3) - 1, int(tid / 3) - 1) * step;
			trialCosts[tid] = patchError(patch, to, at, trial, texel, 4.0) + length(trial) * kLengthCost;
			trialVectors[tid] = trial;
		}
		threadgroup_barrier(mem_flags::mem_threadgroup);
		for (uint k = 0; k < 9; ++k)
			if (trialCosts[k] < best) { best = trialCosts[k]; motion = trialVectors[k]; }
	}
	if (tid == 0)
	{
		const float residual = patchError(patch, to, at, motion, texel, 4.0);
		result.write(float4(motion, confidenceOf(residual), residual), p);
	}
}

inline uint hash(uint x)
{
	x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu;
	return x ^ (x >> 16);
}

// 384 camera hypotheses: each is the affine field through three random scouts.
// Rows: x = origin(xy) valid(z), dx, dy.
kernel void fg_seeds(texture2d<float, access::read> scouts [[texture(0)]], texture2d<float, access::write> seeds [[texture(1)]],
	uint2 p [[thread_position_in_grid]])
{
	if (p.x >= seeds.get_height() || p.y != 0)
		return;
	const uint trial = p.x;
	const uint2 size = uint2(scouts.get_width(), scouts.get_height()), lattice = (size + 3) / 4;
	float2 at[3], value[3];
	for (uint i = 0; i < 3; ++i)
	{
		const uint h = hash(trial * 3 + i + 1);
		const uint2 q = min(uint2(h % lattice.x, (h / lattice.x) % lattice.y) * 4, size - 1);
		at[i] = (float2(q) + 0.5) / float2(size) - 0.5;
		value[i] = scouts.read(q).xy;
	}
	const float2 u = at[1] - at[0], v = at[2] - at[0];
	const float det = u.x * v.y - u.y * v.x;
	float2 origin = 0, dx = 0, dy = 0;
	float valid = 0;
	if (abs(det) >= 0.04)
	{
		const float2 du = value[1] - value[0], dv = value[2] - value[0];
		dx = (du * v.y - dv * u.y) / det;
		dy = (dv * u.x - du * v.x) / det;
		origin = value[0] - dx * at[0].x - dy * at[0].y;
		valid = length(dx) <= 80 && length(dy) <= 80 && all(isfinite(origin)) ? 1 : 0;
	}
	seeds.write(float4(origin, valid, 0), uint2(0, trial));
	seeds.write(float4(dx, 0, 0), uint2(1, trial));
	seeds.write(float4(dy, 0, 0), uint2(2, trial));
}

// One of the 7x7 colour samples that score a camera hypothesis.
inline float modelSample(texture2d<float> a, texture2d<float> b, float2 fine, uint2 size, float2 origin, float2 dx, float2 dy, uint index)
{
	const uint2 q = min(uint2((float2(index % 7, index / 7) + 0.5) * float2(size) / 7.0), size - 1);
	const float2 uv = (float2(q) + 0.5) / float2(size), at = uv - 0.5;
	const float2 dest = uv + (origin + dx * at.x + dy * at.y) / fine;
	if (any(dest < 0.0) || any(dest > 1.0))
		return 0.2;
	return min(0.2, dot(abs(a.sample(linearClamp, uv).rgb - b.sample(linearClamp, dest).rgb), float3(1.0 / 3.0)));
}

inline float modelScore(threadgroup const float* samples, float2 origin)
{
	float error = 0;
	for (uint i = 0; i < 49; ++i)
		error += samples[i];
	return error / 49.0 + length(origin) * 0.00001;
}

// Scores and refines each distinct hypothesis (one group of 64 per hypothesis).
// Output weight (z) is 1 / (0.001 + error); 0 for invalid or repeated ones.
kernel void fg_models(texture2d<float, access::read> seeds [[texture(0)]], texture2d<float, access::write> models [[texture(1)]],
	texture2d<float, access::read> scouts [[texture(2)]], texture2d<float> luma [[texture(3)]],
	texture2d<float> from [[texture(5)]], texture2d<float> to [[texture(6)]],
	uint2 group [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]])
{
	threadgroup float samples[98];
	threadgroup float2 shared[3];
	threadgroup float sharedError;
	threadgroup uint repeated;
	const uint trial = group.x;
	if (trial >= models.get_height() || group.y != 0)
		return;
	const float4 seed = seeds.read(uint2(0, trial));
	float2 origin = seed.xy, dx = seeds.read(uint2(1, trial)).xy, dy = seeds.read(uint2(2, trial)).xy;
	if (tid == 0)
		repeated = 0;
	threadgroup_barrier(mem_flags::mem_threadgroup);
	if (seed.z > 0)
		for (uint i = tid; i < trial; i += 64)
		{
			const float4 earlier = seeds.read(uint2(0, i));
			if (earlier.z > 0 && all(earlier.xy == origin) && all(seeds.read(uint2(1, i)).xy == dx) && all(seeds.read(uint2(2, i)).xy == dy))
				repeated = 1;
		}
	threadgroup_barrier(mem_flags::mem_threadgroup);
	if (seed.z <= 0 || repeated)
	{
		if (tid == 0)
			for (uint r = 0; r < 3; ++r)
				models.write(float4(0), uint2(r, trial));
		return;
	}
	const uint2 size = uint2(scouts.get_width(), scouts.get_height());
	const float2 fine = float2(luma.get_width(), luma.get_height());
	if (tid < 49)
		samples[tid] = modelSample(from, to, fine, size, origin, dx, dy, tid);
	threadgroup_barrier(mem_flags::mem_threadgroup);
	if (tid == 0)
		sharedError = modelScore(samples, origin);
	threadgroup_barrier(mem_flags::mem_threadgroup);
	float error = sharedError;
	// Coordinate descent over the six parameters, both signs at once.
	if (error > 0 && error < 0.06)
		for (float step = 0.5; step >= 0.125; step *= 0.5)
			for (uint parameter = 0; parameter < 6; ++parameter)
			{
				float2 o[2], x[2], y[2];
				for (int k = 0; k < 2; ++k)
				{
					o[k] = origin; x[k] = dx; y[k] = dy;
					const float delta = step * (k ? 1 : -1) * (parameter < 2 ? 1.0 : 2.0);
					if (parameter < 2) o[k][parameter] += delta;
					else if (parameter < 4) x[k][parameter - 2] += delta;
					else y[k][parameter - 4] += delta;
				}
				for (uint c = tid; c < 98; c += 64)
					samples[c] = modelSample(from, to, fine, size, o[c / 49], x[c / 49], y[c / 49], c % 49);
				threadgroup_barrier(mem_flags::mem_threadgroup);
				if (tid == 0)
				{
					float2 bo = origin, bx = dx, by = dy;
					for (uint k = 0; k < 2; ++k)
					{
						const float candidate = modelScore(samples + 49 * k, o[k]);
						if (candidate < error) { error = candidate; bo = o[k]; bx = x[k]; by = y[k]; }
					}
					shared[0] = bo; shared[1] = bx; shared[2] = by; sharedError = error;
				}
				threadgroup_barrier(mem_flags::mem_threadgroup);
				origin = shared[0]; dx = shared[1]; dy = shared[2]; error = sharedError;
			}
	if (tid != 0)
		return;
	models.write(float4(origin, 1.0 / (0.001 + error), 0), uint2(0, trial));
	models.write(float4(dx, 0, 0), uint2(1, trial));
	models.write(float4(dy, 0, 0), uint2(2, trial));
}

inline bool invertModel(float2 origin, float2 dx, float2 dy, float2 size, thread float2& ro, thread float2& rx, thread float2& ry)
{
	const float a = 1.0 + dx.x / size.x, b = dy.x / size.x, c = dx.y / size.y, d = 1.0 + dy.y / size.y;
	const float det = a * d - b * c;
	if (abs(det) < 0.1)
		return false;
	const float2 n = origin / size;
	ro = float2(-d * n.x + b * n.y, c * n.x - a * n.y) / det * size;
	rx = float2(d / det - 1.0, -c / det) * size;
	ry = float2(-b / det, a / det - 1.0) * size;
	return true;
}

// Picks the single best camera of both directions and writes it, and its inverse,
// as the camera of each direction. z = confidence.
kernel void fg_consensus(texture2d<float, access::read> forward [[texture(0)]], texture2d<float, access::read> backward [[texture(1)]],
	texture2d<float, access::write> cameraForward [[texture(2)]], texture2d<float, access::write> cameraBackward [[texture(3)]],
	texture2d<float> luma [[texture(4)]], uint2 p [[thread_position_in_grid]])
{
	if (any(p != uint2(0)))
		return;
	float best = 0;
	uint chosen = 0;
	bool reversed = false;
	for (uint i = 0; i < forward.get_height(); ++i)
	{
		const float f = forward.read(uint2(0, i)).z, b = backward.read(uint2(0, i)).z;
		if (f > best) { best = f; chosen = i; reversed = false; }
		if (b > best) { best = b; chosen = i; reversed = true; }
	}
	float2 m[3];
	for (uint r = 0; r < 3; ++r)
		m[r] = reversed ? backward.read(uint2(r, chosen)).xy : forward.read(uint2(r, chosen)).xy;
	const float2 origin = m[0], dx = m[1], dy = m[2];
	float2 ro = 0, rx = 0, ry = 0;
	const bool invertible = invertModel(origin, dx, dy, float2(luma.get_width(), luma.get_height()), ro, rx, ry);
	if (!invertible)
		ro = rx = ry = 0;
	const float confidence = best > 0 && invertible ? 1.0 - smoothstep(0.025, 0.12, 1.0 / best - 0.001) : 0;
	cameraForward.write(float4(reversed ? ro : origin, confidence, 0), uint2(0, 0));
	cameraForward.write(float4(reversed ? rx : dx, 0, 0), uint2(1, 0));
	cameraForward.write(float4(reversed ? ry : dy, 0, 0), uint2(2, 0));
	cameraBackward.write(float4(reversed ? origin : ro, confidence, 0), uint2(0, 0));
	cameraBackward.write(float4(reversed ? dx : rx, 0, 0), uint2(1, 0));
	cameraBackward.write(float4(reversed ? dy : ry, 0, 0), uint2(2, 0));
}

// Dense field (one cell per 4 matching pixels). Takes the camera where it fits;
// else the best of the four surrounding scout results, then refines the local
// start and the camera start side by side. w < 0 marks a final, checked cell.
kernel void fg_regularize(texture2d<float> scouts [[texture(0)]], texture2d<float> luma [[texture(1)]],
	texture2d<float, access::write> result [[texture(2)]], texture2d<float, access::read> camera [[texture(3)]],
	texture2d<float> from [[texture(5)]], texture2d<float> to [[texture(6)]],
	uint2 group [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]])
{
	const uint lane = tid % 32;
	const uint2 p = uint2(group.x * 2 + tid / 32, group.y);
	if (any(p >= uint2(result.get_width(), result.get_height())))
		return;
	const float2 size = float2(luma.get_width(), luma.get_height()), texel = 1.0 / size;
	const float2 uv = (float2(p) + 0.5) / float2(result.get_width(), result.get_height()), at = uv * size;
	const Patch detail = patchAt(from, at, texel, 2.0);
	const float still = patchError(detail, to, at, 0, texel, 2.0);
	if (still < 0.002)
	{
		if (lane == 0)
			result.write(float4(0, 0, 1, still), p);
		return;
	}
	const Patch ring = patchAt(from, at, texel, 8.0);
	const float cameraConfidence = camera.read(uint2(0, 0)).z;
	const float2 model = cameraAt(camera, uv);
	float2 cameraMotion = model;
	float cameraResidual = patchError(detail, to, at, cameraMotion, texel, 2.0);
	const float2 offset = float2(int(lane % 3) - 1, int(lane / 3) - 1);
	if (cameraConfidence > 0.65)
	{
		if (cameraResidual >= 0.01)
			for (float step = 0.25; step >= 0.125; step *= 0.5)
			{
				const float2 v = cameraMotion + offset * step;
				simdPick(lane < 9 ? patchError(detail, to, at, v, texel, 2.0) : INFINITY, v, cameraResidual, cameraMotion);
			}
		if (cameraResidual < 0.015 && ringError(ring, to, at, cameraMotion, texel) < 0.006)
		{
			if (lane == 0)
				result.write(float4(cameraMotion, 1.0, -max(cameraResidual, 0.0001)), p);
			return;
		}
	}
	float2 motion = 0;
	float best = localCost(detail, ring, to, at, 0, texel);
	{
		const int2 base = int2(floor(uv * float2(scouts.get_width(), scouts.get_height()) - 0.5));
		const uint2 q = uint2(clamp(base + int2(lane % 2, (lane / 2) % 2), int2(0), int2(scouts.get_width() - 1, scouts.get_height() - 1)));
		const float4 proposal = scouts.read(q);
		const float scoutConfidence = max(0.0, simd_max(lane < 4 ? proposal.z : -INFINITY));
		simdPick(lane < 4 ? localCost(detail, ring, to, at, proposal.xy, texel) : INFINITY, proposal.xy, best, motion);
		// A scene cut: nothing matches anywhere. Keep the originals.
		if (still > 0.25 && cameraConfidence < 0.12 && scoutConfidence < 0.1)
		{
			if (lane == 0)
				result.write(float4(0, 0, 0, -1), p);
			return;
		}
	}
	// Lanes 0-15 refine the local start, lanes 16-31 the camera start.
	const uint side = lane / 16, sub = lane % 16;
	const bool active = side == 0 || cameraConfidence >= 0.12;
	float2 v = side ? model : motion;
	float halfBest = localCost(detail, ring, to, at, v, texel);
	const float2 step3 = float2(int(sub % 3) - 1, int(sub / 3) - 1);
	for (float step = 1.0; step >= 0.125; step *= 0.5)
	{
		const float2 trial = v + step3 * step;
		halfPick(active && sub < 9 ? localCost(detail, ring, to, at, trial, texel) : INFINITY, trial, lane, halfBest, v);
	}
	for (ushort h = 0; h < 2; ++h)
	{
		const float candidateBest = simd_shuffle(halfBest, ushort(h * 16));
		const float2 candidate = simd_shuffle(v, ushort(h * 16));
		if (h == 1 && cameraConfidence < 0.12)
			continue;
		if (candidateBest < best) { best = candidateBest; motion = candidate; }
	}
	if (lane == 0)
		result.write(float4(motion, confidenceOf(patchError(detail, to, at, motion, texel, 2.0)), best), p);
}

// One wide object search (+-16 px, around zero and around the camera) per 4x4
// dense block, at its worst-matching cell, so narrow moving characters are found.
kernel void fg_wide(texture2d<float, access::read> dense [[texture(0)]], texture2d<float> luma [[texture(1)]],
	texture2d<float, access::write> result [[texture(2)]], texture2d<float, access::read> camera [[texture(3)]],
	texture2d<float> from [[texture(5)]], texture2d<float> to [[texture(6)]],
	uint2 p [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]])
{
	if (any(p >= uint2(result.get_width(), result.get_height())))
		return;
	const uint2 denseSize = uint2(dense.get_width(), dense.get_height());
	const uint cells = max(1u, uint(round(float(denseSize.x) / float(result.get_width()))));
	uint2 selected = min(p * cells, denseSize - 1);
	float worst = 0;
	for (uint y = 0; y < cells; ++y)
		for (uint x = 0; x < cells; ++x)
		{
			const uint2 q = p * cells + uint2(x, y);
			if (any(q >= denseSize))
				continue;
			const float score = dense.read(q).w;
			if (score > worst) { worst = score; selected = q; }
		}
	if (worst < 0.006)
	{
		if (tid == 0)
			result.write(float4(0, 0, 0, -1), p);
		return;
	}
	const float4 own = dense.read(selected);
	const float2 size = float2(luma.get_width(), luma.get_height()), texel = 1.0 / size;
	const float2 uv = (float2(selected) + 0.5) / float2(denseSize), at = uv * size;
	const Patch detail = patchAt(from, at, texel, 2.0);
	const Patch ring = patchAt(from, at, texel, 8.0);
	const float cameraConfidence = camera.read(uint2(0, 0)).z;
	const float2 model = cameraAt(camera, uv);
	float2 motion = own.xy;
	float best = localCost(detail, ring, to, at, motion, texel);
	float residual = patchError(detail, to, at, motion, texel, 2.0);
	if (residual <= 0.025 && ringError(ring, to, at, motion, texel) <= 0.008)
	{
		if (tid == 0)
			result.write(float4(motion, confidenceOf(residual), residual), p);
		return;
	}
	Best4 mine = best4();
	const uint rows = cameraConfidence >= 0.12 && length(model) >= 4.0 ? 34 : 17;
	for (uint c = tid; c < rows * 17; c += kWideThreads)
	{
		const uint line = c / 17;
		const float2 v = (line / 17 ? model : float2(0)) + (float2(c % 17, line % 17) - 8.0) * 2.0;
		const float patch = patchError(detail, to, at, v, texel, 2.0), lengthCost = length(v) * kLengthCost;
		if (patch + lengthCost > mine.cost[3])
			continue;
		keep(mine, patch + ringError(ring, to, at, v, texel) + lengthCost, v, c);
	}
	threadgroup float costs[kWideThreads * 4];
	threadgroup float2 vectors[kWideThreads * 4];
	threadgroup uint ids[kWideThreads * 4];
	mergeBest4(mine, costs, vectors, ids, tid, kWideThreads);
	const bool startFromSeed = true;
	FG_REFINE_FOUR(kWideThreads, localCost(detail, ring, to, at, trial, texel))
	if (tid == 0)
	{
		for (uint i = 0; i < 4; ++i)
			if (costs[i] < best) { best = costs[i]; motion = vectors[i]; }
		residual = patchError(detail, to, at, motion, texel, 2.0);
		result.write(float4(motion, confidenceOf(residual), residual), p);
	}
}

// Offers each dense cell the wide results of the surrounding 3x3 blocks; a
// candidate is taken only if it matches better here (never averaged).
kernel void fg_propagate(texture2d<float, access::read> wide [[texture(0)]], texture2d<float> luma [[texture(1)]],
	texture2d<float, access::write> result [[texture(2)]], texture2d<float, access::read> camera [[texture(3)]],
	texture2d<float, access::read> dense [[texture(4)]],
	texture2d<float> from [[texture(5)]], texture2d<float> to [[texture(6)]],
	uint2 group [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]])
{
	const uint lane = tid % 32;
	const uint2 p = uint2(group.x * 2 + tid / 32, group.y);
	if (any(p >= uint2(result.get_width(), result.get_height())))
		return;
	const float4 own = dense.read(p);
	if (own.w < 0 || (own.z > 0.9 && own.w < 0.002 && length(own.xy) < 0.05))
	{
		if (lane == 0)
			result.write(own, p);
		return;
	}
	const float2 size = float2(luma.get_width(), luma.get_height()), texel = 1.0 / size;
	const float2 uv = (float2(p) + 0.5) / float2(result.get_width(), result.get_height()), at = uv * size;
	const Patch detail = patchAt(from, at, texel, 2.0);
	const Patch ring = patchAt(from, at, texel, 8.0);
	float best = localCost(detail, ring, to, at, own.xy, texel);
	const float2 model = cameraAt(camera, uv);
	if ((best < 0.006 && length(own.xy) < 0.05) || (best < 0.025 && camera.read(uint2(0, 0)).z > 0.65 && length(own.xy - model) < 0.75))
	{
		if (lane == 0)
			result.write(own, p);
		return;
	}
	float2 motion = own.xy;
	const int2 last = int2(wide.get_width() - 1, wide.get_height() - 1);
	const int2 block = int2(p / max(1u, uint(round(float(result.get_width()) / float(wide.get_width())))));
	const float4 candidate = wide.read(uint2(clamp(block + int2(int(lane % 3) - 1, int((lane / 3) % 3) - 1), int2(0), last)));
	simdPick(lane < 9 && candidate.w >= 0 ? localCost(detail, ring, to, at, candidate.xy, texel) : INFINITY, candidate.xy, best, motion);
	if (lane == 0)
		result.write(float4(motion, confidenceOf(patchError(detail, to, at, motion, texel, 2.0)), patchError(detail, to, at, motion, texel, 2.0)), p);
}

// Full matching resolution field. Smooth areas interpolate bilinearly; where the
// neighbouring cells disagree (a silhouette), the cell whose motion matches the
// colours at this pixel wins instead of an invented in-between vector.
kernel void fg_upsample(texture2d<float> coarse [[texture(0)]], texture2d<float, access::write> result [[texture(2)]],
	texture2d<float> from [[texture(5)]], texture2d<float> to [[texture(6)]],
	uint2 p [[thread_position_in_grid]])
{
	const uint2 size = uint2(result.get_width(), result.get_height());
	if (any(p >= size))
		return;
	const float2 uv = (float2(p) + 0.5) / float2(size), texel = 1.0 / float2(size);
	float4 own = coarse.sample(linearClamp, uv), around[4];
	const int2 base = int2(floor(uv * float2(coarse.get_width(), coarse.get_height()) - 0.5));
	float spread = 0;
	for (uint i = 0; i < 4; ++i)
	{
		const uint2 q = uint2(clamp(base + int2(i % 2, i / 2), int2(0), int2(coarse.get_width() - 1, coarse.get_height() - 1)));
		around[i] = coarse.read(q);
		spread = max(spread, length(around[i].xy - own.xy));
	}
	if (spread < 1.5)
	{
		result.write(own, p);
		return;
	}
	const float2 at = float2(p) + 0.5;
	const Patch detail = patchAt(from, at, texel, 0.5);
	float best = patchError(detail, to, at, own.xy, texel, 0.5);
	for (uint i = 0; i < 4; ++i)
	{
		if (around[i].z < 0.4)
			continue;
		const float cost = patchError(detail, to, at, around[i].xy, texel, 0.5);
		if (cost < best) { best = cost; own = around[i]; }
	}
	own.z = min(own.z, confidenceOf(best));
	result.write(own, p);
}

// ---------------------------------------------------------------- synthesis

struct Params { float2 texel; float t; float unused; };

// Splats every trusted source pixel to where it lands at time t. The key packs a
// 15-bit quality over a 17-bit pixel index; atomic max keeps the best surface.
kernel void fg_project(texture2d<float> from [[texture(0)]], texture2d<float> to [[texture(1)]],
	texture2d<float> forward [[texture(2)]], texture2d<float> backward [[texture(3)]],
	texture2d<float, access::read> camera [[texture(4)]],
	constant Params& params [[buffer(0)]], device atomic_uint* splat [[buffer(1)]],
	uint2 p [[thread_position_in_grid]])
{
	const uint2 size = uint2(round(1.0 / params.texel));
	if (any(p >= size))
		return;
	const float2 uv = (float2(p) + 0.5) / float2(size);
	const float4 motion = forward.sample(linearClamp, uv);
	const float2 end = uv + motion.xy * params.texel;
	if (any(end < 0.0) || any(end > 1.0) || motion.z < 0.65)
		return;
	const float4 back = backward.sample(linearClamp, end);
	const float trust = min(motion.z, back.z) * (1.0 - smoothstep(0.75, 2.0, length(motion.xy + back.xy)));
	const float error = length(from.sample(linearClamp, uv).rgb - to.sample(linearClamp, end).rgb);
	if (trust < 0.65 || error > 0.22)
		return;
	// A surface moving on its own wins collisions against the camera plane.
	const float importance = camera.read(uint2(0, 0)).z > 0.65 ? mix(0.8, 1.0, smoothstep(1.0, 2.0, length(motion.xy - cameraAt(camera, uv)))) : 0.8;
	const float2 at = float2(p) + params.t * motion.xy;
	const int2 base = int2(floor(at));
	const float2 part = fract(at);
	const uint index = p.y * size.x + p.x + 1;
	for (uint i = 0; i < 4; ++i)
	{
		const int2 q = base + int2(i % 2, i / 2);
		if (any(q < 0) || any(q >= int2(size)))
			continue;
		const float coverage = (i % 2 ? part.x : 1.0 - part.x) * (i / 2 ? part.y : 1.0 - part.y);
		const uint quality = uint(clamp(importance * trust * (1.0 - error / 0.3) * coverage, 0.0, 1.0) * 32767.0);
		if (quality)
			atomic_fetch_max_explicit(&splat[q.y * size.x + q.x], (quality << 17) | index, memory_order_relaxed);
	}
}

// Where the splat put a surface at uv: the source position, refined along that
// surface's own flow for zoom and perspective.
inline bool splatSource(float2 uv, texture2d<float> field, constant Params& params, const device uint* splat, float fraction, thread float2& source)
{
	const uint2 size = uint2(round(1.0 / params.texel));
	const uint2 at = min(uint2(uv * float2(size)), size - 1);
	uint index = splat[at.y * size.x + at.x] & 131071u;
	if (index == 0)
		return false;
	--index;
	const float2 origin = (float2(index % size.x, index / size.x) + 0.5) / float2(size);
	source = uv - fraction * field.sample(linearClamp, origin).xy * params.texel;
	for (uint i = 0; i < 3; ++i)
		source = uv - fraction * field.sample(linearClamp, source).xy * params.texel;
	return true;
}

// A pair of source positions is usable when both flows agree, it maps back to
// uv and the two colours match.
inline bool pairHolds(float2 uv, float2 a, float2 b, texture2d<float> from, texture2d<float> to,
	texture2d<float> forward, texture2d<float> backward, constant Params& params)
{
	if (any(a < 0.0) || any(a > 1.0) || any(b < 0.0) || any(b > 1.0))
		return false;
	const float4 f = forward.sample(linearClamp, a), r = backward.sample(linearClamp, b);
	if (min(f.z, r.z) * (1.0 - smoothstep(0.75, 2.0, length(f.xy + r.xy))) < 0.65)
		return false;
	if (length((mix(a, b, params.t) - uv) / params.texel) > 0.25)
		return false;
	return length(from.sample(linearClamp, a).rgb - to.sample(linearClamp, b).rgb) <= 0.22;
}

// mode 0: from(a), 1: to(b), 2: blend of both at t.
struct Warp { float2 a, b; uint mode; };

inline float4 sampleWarp(Warp w, texture2d<float> from, texture2d<float> to, float t)
{
	if (w.mode == 0)
		return from.sample(linearClamp, w.a);
	if (w.mode == 1)
		return to.sample(linearClamp, w.b);
	return mix(from.sample(linearClamp, w.a), to.sample(linearClamp, w.b), t);
}

inline Warp resolveWarp(float2 uv, texture2d<float> from, texture2d<float> to, texture2d<float> forward, texture2d<float> backward,
	constant Params& params, const device uint* splatA, const device uint* splatB)
{
	const float t = clamp(params.t, 0.0, 1.0);
	if (t < 0.001)
		return {uv, uv, 0};
	if (t > 0.999)
		return {uv, uv, 1};
	if (length(from.sample(linearClamp, uv).rgb - to.sample(linearClamp, uv).rgb) < 0.006)
		return {uv, uv, 1};
	// 1. Surfaces the splat placed here, from either side.
	float2 sa, sb;
	const bool hasA = splatSource(uv, forward, params, splatA, t, sa);
	const bool hasB = splatSource(uv, backward, params, splatB, 1.0 - t, sb);
	if (hasA && hasB && pairHolds(uv, sa, sb, from, to, forward, backward, params))
		return {sa, sb, 2};
	if (hasA)
	{
		const float2 end = sa + forward.sample(linearClamp, sa).xy * params.texel;
		if (pairHolds(uv, sa, end, from, to, forward, backward, params))
			return {sa, end, 2};
	}
	if (hasB)
	{
		const float2 end = sb + backward.sample(linearClamp, sb).xy * params.texel;
		if (pairHolds(uv, end, sb, from, to, forward, backward, params))
			return {end, sb, 2};
	}
	// 2. Inverse warp, each side solved at its own source position.
	float2 a = uv, b = uv;
	for (uint i = 0; i < 4; ++i)
	{
		a = uv - t * forward.sample(linearClamp, a).xy * params.texel;
		b = uv - (1.0 - t) * backward.sample(linearClamp, b).xy * params.texel;
	}
	const float4 f = forward.sample(linearClamp, a), r = backward.sample(linearClamp, b);
	const bool insideA = all(a >= 0.0) && all(a <= 1.0), insideB = all(b >= 0.0) && all(b <= 1.0);
	if (!insideA || !insideB)
	{
		// Only one side sees this pixel (image edge): use that side alone.
		if (insideA && f.z > 0.9) return {a, b, 0};
		if (insideB && r.z > 0.9) return {a, b, 1};
		if (insideA && (t < 0.5 || !insideB)) return {a, b, 0};
		if (insideB) return {a, b, 1};
		return {uv, uv, t < 0.5 ? 0u : 1u};
	}
	const float trust = min(f.z, r.z) * (1.0 - smoothstep(0.75, 2.0, length(f.xy + r.xy)));
	if (trust < 0.65 || length(from.sample(linearClamp, a).rgb - to.sample(linearClamp, b).rgb) > 0.22)
	{
		// 3. Follow one side's flow to the other, nearer source first.
		const float2 fromA = a + f.xy * params.texel, fromB = b + r.xy * params.texel;
		for (uint k = 0; k < 2; ++k)
		{
			const bool aFirst = (params.t < 0.5) == (k == 0);
			if (aFirst && pairHolds(uv, a, fromA, from, to, forward, backward, params)) return {a, fromA, 2};
			if (!aFirst && pairHolds(uv, fromB, b, from, to, forward, backward, params)) return {fromB, b, 2};
		}
		return {a, b, t < 0.5 ? 0u : 1u};
	}
	return {a, b, 2};
}

// A static overlay (HUD) looks the same in both images. A moving surface whose
// warp lands on such pixels would drag the overlay along; take the colour from
// the other side, or the plain pixel when both sides land on it.
inline bool onStatic(float2 at, float2 uv, texture2d<float> from, texture2d<float> to, constant Params& params)
{
	return length((at - uv) / params.texel) > 0.1 && length(from.sample(linearClamp, at).rgb - to.sample(linearClamp, at).rgb) < 0.006;
}

inline Warp avoidStatic(Warp w, float2 uv, texture2d<float> from, texture2d<float> to, constant Params& params)
{
	if (w.mode == 1 && all(w.b == uv))
		return w;
	const bool staticA = w.mode != 1 && onStatic(w.a, uv, from, to, params);
	const bool staticB = w.mode != 0 && onStatic(w.b, uv, from, to, params);
	if (!staticA && !staticB)
		return w;
	if (staticA && !staticB && w.mode == 2)
		return {w.a, w.b, 1};
	if (staticB && !staticA && w.mode == 2)
		return {w.a, w.b, 0};
	return {uv, uv, 1};
}

struct MaskSize { uint width, height; };

// HUD mask: bright, near-white pixels identical in both images that stand out
// from their surroundings mark their 5x5 neighbourhood (soft edges, shadows).
kernel void fg_hud(texture2d<float> from [[texture(0)]], texture2d<float> to [[texture(1)]],
	device uchar* mask [[buffer(0)]], constant MaskSize& size [[buffer(1)]], uint2 p [[thread_position_in_grid]])
{
	if (p.x >= size.width || p.y >= size.height)
		return;
	const float2 uv = (float2(p) + 0.5) / float2(size.width, size.height), texel = 1.0 / float2(size.width, size.height);
	const float3 a = from.sample(linearClamp, uv).rgb, b = to.sample(linearClamp, uv).rgb;
	if (length(a - b) >= 0.006 || min(a.r, min(a.g, a.b)) <= 0.75)
		return;
	float contrast = 0;
	for (int i = 0; i < 4; ++i)
	{
		const float2 d = float2(i == 0 ? 2 : i == 1 ? -2 : 0, i == 2 ? 2 : i == 3 ? -2 : 0) * texel;
		contrast = max(contrast, dot(a - from.sample(linearClamp, uv + d).rgb, float3(0.299, 0.587, 0.114)));
	}
	if (contrast <= 0.2)
		return;
	for (int y = -2; y <= 2; ++y)
		for (int x = -2; x <= 2; ++x)
		{
			const int2 q = int2(p) + int2(x, y);
			if (all(q >= 0) && q.x < int(size.width) && q.y < int(size.height))
				mask[q.y * size.width + q.x] = 1;
		}
}

fragment float4 fg_present(Vertex in [[stage_in]],
	texture2d<float> from [[texture(0)]], texture2d<float> to [[texture(1)]],
	texture2d<float> forward [[texture(2)]], texture2d<float> backward [[texture(3)]],
	constant Params& params [[buffer(0)]], const device uint* splatA [[buffer(1)]], const device uint* splatB [[buffer(2)]],
	const device uchar* mask [[buffer(3)]], constant MaskSize& maskSize [[buffer(4)]])
{
	const float t = clamp(params.t, 0.0, 1.0);
	const uint2 at = min(uint2(in.uv * float2(maskSize.width, maskSize.height)), uint2(maskSize.width - 1, maskSize.height - 1));
	if (mask[at.y * maskSize.width + at.x])
		return sampleWarp({in.uv, in.uv, t < 0.5 ? 0u : 1u}, from, to, t);
	const Warp w = avoidStatic(resolveWarp(in.uv, from, to, forward, backward, params, splatA, splatB), in.uv, from, to, params);
	return sampleWarp(w, from, to, t);
}
)MSL";
