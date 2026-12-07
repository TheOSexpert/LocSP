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
typedef struct RemoteServerHandle RemoteServerHandle;
typedef struct LocationSimulationHandle LocationSimulationHandle;

typedef struct {
    int32_t code;
    const char *message;
} IdeviceFfiError;

void locsp_init_tls(void);
void idevice_error_free(IdeviceFfiError *err);

IdeviceFfiError *idevice_pairing_file_read(const char *path, IdevicePairingFile **pairing_file);
void idevice_pairing_file_free(IdevicePairingFile *pairing_file);

IdeviceFfiError *idevice_tcp_provider_new(const struct sockaddr *ip, IdevicePairingFile *pairing_file, const char *label, IdeviceProviderHandle **provider);
void idevice_provider_free(IdeviceProviderHandle *provider);

IdeviceFfiError *core_device_proxy_connect(IdeviceProviderHandle *provider, CoreDeviceProxyHandle **client);
void core_device_proxy_free(CoreDeviceProxyHandle *client);

IdeviceFfiError *core_device_proxy_create_tcp_adapter(CoreDeviceProxyHandle *client, AdapterHandle **adapter);
void adapter_free(AdapterHandle *adapter);

IdeviceFfiError *rsd_handshake_new(AdapterHandle *adapter, RsdHandshakeHandle **handshake);
void rsd_handshake_free(RsdHandshakeHandle *handshake);

IdeviceFfiError *remote_server_connect_rsd(AdapterHandle *adapter, RsdHandshakeHandle *handshake, RemoteServerHandle **client);
void remote_server_free(RemoteServerHandle *client);

typedef struct LockdowndClientHandle LockdowndClientHandle;
IdeviceFfiError *lockdownd_connect(IdeviceProviderHandle *provider, LockdowndClientHandle **client);
IdeviceFfiError *lockdownd_start_session(LockdowndClientHandle *client, IdevicePairingFile *pairing_file);
IdeviceFfiError *lockdownd_start_service(LockdowndClientHandle *client, const char *identifier, uint16_t *port, bool *ssl);
void lockdownd_client_free(LockdowndClientHandle *client);

IdeviceFfiError *location_simulation_new(RemoteServerHandle *server, LocationSimulationHandle **client);
void location_simulation_free(LocationSimulationHandle *client);

IdeviceFfiError *location_simulation_set(LocationSimulationHandle *client, double latitude, double longitude);
IdeviceFfiError *location_simulation_clear(LocationSimulationHandle *client);

#endif /* LocSP_Bridging_Header_h */