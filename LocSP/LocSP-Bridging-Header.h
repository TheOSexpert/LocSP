#ifndef LocSP_Bridging_Header_h
#define LocSP_Bridging_Header_h

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include <sys/socket.h>

typedef struct IdevicePairingFile IdevicePairingFile;
typedef struct IdeviceProviderHandle IdeviceProviderHandle;
typedef struct LocationSimulationServiceHandle LocationSimulationServiceHandle;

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

IdeviceFfiError *lockdown_location_simulation_connect(IdeviceProviderHandle *provider, LocationSimulationServiceHandle **handle);
IdeviceFfiError *lockdown_location_simulation_set(LocationSimulationServiceHandle *handle, const char *latitude, const char *longitude);
IdeviceFfiError *lockdown_location_simulation_clear(LocationSimulationServiceHandle *handle);
void lockdown_location_simulation_free(LocationSimulationServiceHandle *handle);

#endif /* LocSP_Bridging_Header_h */