// Copyright (c) 2026 EspressU (https://espressu.dev). EspressU Licence: non-commercial use only.
// Anything that contains or is derived from this file must be fully open source, keep this file
// under the EspressU Licence, keep this notice in every copy, and credit EspressU (https://espressu.dev).
// Full text: LICENSES/EspressU-Licence.txt. Not covered by MPL-2.0.

#pragma once

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstddef>
#include <mutex>
#include <thread>

#include "util/helpers/fspinlock.h"

// Lets the GPU command thread sleep while it has nothing to do and wakes it as soon as work arrives
class LatteWorkEvent
{
public:
	std::size_t Snapshot()
	{
		return m_state.load(std::memory_order_acquire) & ~s_waiting;
	}

	void Notify()
	{
		if (m_state.fetch_add(2, std::memory_order_acq_rel) & s_waiting)
		{
			std::lock_guard lock(m_mutex);
			m_condition.notify_one();
		}
	}

	// sleeps until Notify() was called after Snapshot() returned generation, or until the deadline
	void WaitUntil(std::size_t generation, std::chrono::steady_clock::time_point deadline)
	{
		if (Snapshot() != generation)
			return;
		const auto start = std::chrono::steady_clock::now();
		if (start >= deadline)
			return;

		// Short waits are common (the game submits the next commands within microseconds), so spin briefly
		// before paying for a sleep and wake-up. The spin length adapts to how recent waits ended.
		const auto spinDeadline = std::min(deadline, start + s_spinBudget);
		const int spinCount = m_shortWaitScore >= 2 ? 35 : 10;
		for (int i = 0; i < spinCount; ++i)
		{
			if (i < 10)
				cemuSpinlockPause();
			else
			{
				if (std::chrono::steady_clock::now() >= spinDeadline)
					break;
				std::this_thread::yield();
			}
			if (Snapshot() != generation)
			{
				RecordWait(true);
				return;
			}
		}
		RecordWait(false);

		std::unique_lock lock(m_mutex);
		m_state.fetch_or(s_waiting, std::memory_order_acq_rel);
		m_condition.wait_until(lock, deadline, [&]() { return Snapshot() != generation; });
		m_state.fetch_and(~s_waiting, std::memory_order_release);
	}

private:
	void RecordWait(bool shortWait)
	{
		m_shortWaitScore = std::clamp(m_shortWaitScore + (shortWait ? 1 : -1), 0, 4);
	}

	static constexpr auto s_spinBudget = std::chrono::microseconds(50);
	int m_shortWaitScore = 2; // only touched by the single waiting thread
	std::mutex m_mutex;
	std::condition_variable m_condition;
	static constexpr std::size_t s_waiting = 1;
	std::atomic<std::size_t> m_state{};
};

inline LatteWorkEvent& Latte_GetWorkEvent()
{
	static LatteWorkEvent event;
	return event;
}
