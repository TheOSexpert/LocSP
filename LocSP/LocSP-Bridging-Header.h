#ifndef LocSP_Bridging_Header_h
#define LocSP_Bridging_Header_h

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include <sys/socket.h>

typedef struct IdevicePairingFile IdevicePairingFile;
typedef struct IdeviceProviderHandle IdeviceProviderHandle;
typedef struct CoreDeviceProxyHandle CoreDeviceProxyHandle;
typedef struct AdapterHandle AdapterHandle;
typedef struct RsdHandshakeHandle RsdHandshakeHandle;
typedef struct LocationSimulationHandle LocationSimulationHandle;

typedef struct {
    int32_t code;
    const char *message;
} IdeviceFfiError;

void idevice_error_free(IdeviceFfiError *err);

IdeviceFfiError *idevice_pairing_file_read(const char *path, IdevicePairingFile **pairing_file);
void idevice_pairing_file_free(IdevicePairingFile *pairing_file);

IdeviceFfiError *idevice_tcp_provider_new(const struct sockaddr *addr, IdevicePairingFile *pairing_file, const char *label, IdeviceProviderHandle **provider);
void idevice_provider_free(IdeviceProviderHandle *provider);

IdeviceFfiError *core_device_proxy_connect(IdeviceProviderHandle *provider, CoreDeviceProxyHandle **client);
void core_device_proxy_free(CoreDeviceProxyHandle *client);

IdeviceFfiError *core_device_proxy_create_tcp_adapter(CoreDeviceProxyHandle *client, AdapterHandle **adapter);
void adapter_free(AdapterHandle *adapter);

IdeviceFfiError *rsd_handshake_new(AdapterHandle *adapter, RsdHandshakeHandle **handshake);
void rsd_handshake_free(RsdHandshakeHandle *handshake);

IdeviceFfiError *location_simulation_connect_rsd(AdapterHandle *adapter, RsdHandshakeHandle *handshake, LocationSimulationHandle **client);
void location_simulation_free(LocationSimulationHandle *client);

IdeviceFfiError *location_simulation_set(LocationSimulationHandle *client, double latitude, double longitude);
IdeviceFfiError *location_simulation_clear(LocationSimulationHandle *client);

#endif /* LocSP_Bridging_Header_h */