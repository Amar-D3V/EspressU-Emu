// Copyright (c) 2026 EspressU (https://espressu.dev). EspressU Licence: non-commercial use only.
// Anything that contains or is derived from this file must be fully open source, keep this file
// under the EspressU Licence, keep this notice in every copy, and credit EspressU (https://espressu.dev).
// Full text: LICENSES/EspressU-Licence.txt. Not covered by MPL-2.0.

#pragma once

#ifdef __APPLE__
#include <pthread.h>
#include <pthread/qos.h>
#endif

// Raises the calling thread to user-interactive QoS for the lifetime of the object.
// Uses a QoS override, so the thread's own QoS class is restored afterwards. This avoids
// priority inversion when a high priority thread waits on work done by a lower QoS thread.
class ScopedThreadQoS
{
public:
	explicit ScopedThreadQoS(bool enabled = true)
	{
		SetEnabled(enabled);
	}

	~ScopedThreadQoS()
	{
		SetEnabled(false);
	}

	ScopedThreadQoS(const ScopedThreadQoS&) = delete;
	ScopedThreadQoS& operator=(const ScopedThreadQoS&) = delete;

	void SetEnabled(bool enabled)
	{
#ifdef __APPLE__
		if (enabled && !m_override)
			m_override = pthread_override_qos_class_start_np(pthread_self(), QOS_CLASS_USER_INTERACTIVE, 0);
		else if (!enabled && m_override)
		{
			pthread_override_qos_class_end_np(m_override);
			m_override = nullptr;
		}
#else
		(void)enabled;
#endif
	}

private:
#ifdef __APPLE__
	pthread_override_t m_override = nullptr;
#endif
};
