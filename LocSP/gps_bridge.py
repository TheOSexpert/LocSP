import os
import plistlib
import sys
import traceback

_active_lockdown = None
_active_dvt = None
_active_loc_sim = None
_active_legacy_sim = None


def _close_all():
    global _active_lockdown, _active_dvt, _active_loc_sim, _active_legacy_sim
    for obj in (_active_loc_sim, _active_dvt, _active_legacy_sim, _active_lockdown):
        if obj is not None:
            try:
                if hasattr(obj, "close"):
                    obj.close()
            except Exception:
                pass
    _active_loc_sim = None
    _active_dvt = None
    _active_legacy_sim = None
    _active_lockdown = None


def _import_dvt_classes():
    try:
        from pymobiledevice3.dvt.dvt_secure_socket_proxy import DvtSecureSocketProxyService
        from pymobiledevice3.dvt.instruments.location_simulation import LocationSimulation
        return DvtSecureSocketProxyService, LocationSimulation
    except ImportError:
        from pymobiledevice3.services.dvt.dvt_secure_socket_proxy import DvtSecureSocketProxyService
        from pymobiledevice3.services.dvt.instruments.location_simulation import LocationSimulation
        return DvtSecureSocketProxyService, LocationSimulation


def _ensure_connected(pairing_path: str):
    global _active_lockdown, _active_dvt, _active_loc_sim, _active_legacy_sim

    if _active_loc_sim is not None or _active_legacy_sim is not None:
        return

    from pymobiledevice3.lockdown import create_using_tcp
    from pymobiledevice3.services.simulate_location import DtSimulateLocation
    DvtSecureSocketProxyService, LocationSimulation = _import_dvt_classes()

    with open(pairing_path, "rb") as f:
        pair_record = plistlib.load(f)

    last_err = None
    for ip in ("10.7.0.2", "10.7.0.1"):
        try:
            lockdown = create_using_tcp(hostname=ip, pair_record=pair_record)
            _active_lockdown = lockdown

            try:
                dvt = DvtSecureSocketProxyService(lockdown=lockdown)
                dvt.perform_handshake()
                loc_sim = LocationSimulation(dvt)
                _active_dvt = dvt
                _active_loc_sim = loc_sim
                return
            except Exception as dvt_err:
                last_err = f"{ip} DVT: {dvt_err}"

            try:
                leg = DtSimulateLocation(lockdown=lockdown)
                _active_legacy_sim = leg
                return
            except Exception as leg_err:
                last_err = f"{ip} Legacy: {leg_err}"

        except Exception as e:
            last_err = f"{ip}: {e}"

    _close_all()
    raise RuntimeError(last_err or "Impossibile connettersi a LocalDevVPN")


def set_location(pairing_path: str, lat: float, lon: float) -> str:
    try:
        _ensure_connected(pairing_path)
        if _active_loc_sim is not None:
            _active_loc_sim.set(lat, lon)
            return "OK"
        if _active_legacy_sim is not None:
            _active_legacy_sim.set(lat, lon)
            return "OK"
        return "ERR: Nessuna sessione attiva"
    except Exception as e:
        _close_all()
        return f"ERR: {type(e).__name__}: {e}"


def clear_location() -> str:
    try:
        if _active_loc_sim is not None:
            _active_loc_sim.clear()
        if _active_legacy_sim is not None:
            _active_legacy_sim.clear()
        _close_all()
        return "OK"
    except Exception as e:
        _close_all()
        return f"ERR: {type(e).__name__}: {e}"