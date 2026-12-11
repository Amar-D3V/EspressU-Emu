#include "nsyshid.h"
#include "Backend.h"
#ifdef HAS_LIBUSB
#include "BackendLibusb.h"
#endif

namespace nsyshid::backend
{
	void AttachDefaultBackends()
	{
	#ifdef HAS_LIBUSB
		{
			auto backendLibusb = std::make_shared<backend::libusb::BackendLibusb>();
			if (backendLibusb->IsInitialisedOk())
			{
				AttachBackend(backendLibusb);
			}
		}
	#endif
	}
}
