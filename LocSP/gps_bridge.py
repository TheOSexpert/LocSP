import importlib
import os
import pkgutil
import platform
import plistlib
import sys
import traceback
import types

# 1. Maschera iOS come macOS ('darwin') per evitare OSNotSupportedError
if sys.platform == "ios":
    sys.platform = "darwin"
platform.system = lambda: "Darwin"

# 2. Stub per moduli POSIX/macOS vietati su iOS
for _missing_mod in ("_posixsubprocess", "termios", "pty", "resource"):
    if _missing_mod not in sys.modules:
        try:
            __import__(_missing_mod)
        except ImportError:
            _stub = types.ModuleType(_missing_mod)
            if _missing_mod == "_posixsubprocess":
                _stub.fork_exec = lambda *a, **kw: (_ for _ in ()).throw(OSError("fork_exec non supportato su iOS"))
            sys.modules[_missing_mod] = _stub

# 3. Stub per pacchetti C desktop di pymobiledevice3 non necessari su tunnel TCP iOS
class _DummyException(Exception):
    pass

def _register_stub_module(name: str, attrs: dict = None):
    if name in sys.modules:
        return
    mod = types.ModuleType(name)
    mod.__path__ = []
    if attrs:
        for k, v in attrs.items():
            setattr(mod, k, v)
    sys.modules[name] = mod

_register_stub_module("psutil", {
    "Process": lambda *a, **kw: None,
    "process_iter": lambda *a, **kw: [],
    "pid_exists": lambda *a, **kw: False,
    "net_if_addrs": lambda *a, **kw: {},
})
_register_stub_module("psutil._psutil_osx")
_register_stub_module("psutil._psutil_posix")
_register_stub_module("sslpsk_pmd3", {"wrap_socket": lambda *a, **kw: a[0] if a else None})
_register_stub_module("pylzss", {"decompress": lambda data, *a, **kw: data, "compress": lambda data, *a, **kw: data})
_register_stub_module("backports")
_register_stub_module("backports.zstd", {
    "ZstdError": _DummyException,
    "ZstdCompressor": object,
    "ZstdDecompressor": object,
    "compress": lambda data, *a, **kw: data,
    "decompress": lambda data, *a, **kw: data,
})
_register_stub_module("qh3")
_register_stub_module("qh3._hazmat", {"Error": _DummyException})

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


def _find_class_in_pmd3(class_name: str):
    import pymobiledevice3
    candidates = [
        "pymobiledevice3.dvt.dvt_secure_socket_proxy",
        "pymobiledevice3.dvt.instruments.location_simulation",
        "pymobiledevice3.services.dvt.dvt_secure_socket_proxy",
        "pymobiledevice3.services.dvt.instruments.location_simulation",
        "pymobiledevice3.services.dvt.instruments.dvt_provider",
        "pymobiledevice3.services.dvt.remote_server",
        "pymobiledevice3.services.remote_server",
        "pymobiledevice3.services.simulate_location",
    ]
    for mod_name in candidates:
        try:
            mod = importlib.import_module(mod_name)
            if hasattr(mod, class_name):
                return getattr(mod, class_name)
        except Exception:
            pass

    for _, mod_name, _ in pkgutil.walk_packages(pymobiledevice3.__path__, "pymobiledevice3."):
        if any(k in mod_name for k in ("dvt", "location", "remote_server", "simulate")):
            try:
                mod = importlib.import_module(mod_name)
                if hasattr(mod, class_name):
                    return getattr(mod, class_name)
            except Exception:
                pass
    return None


def _ensure_connected(pairing_path: str):
    global _active_lockdown, _active_dvt, _active_loc_sim, _active_legacy_sim

    if _active_loc_sim is not None or _active_legacy_sim is not None:
        return

    from pymobiledevice3.lockdown import create_using_tcp

    DvtSecureSocketProxyService = _find_class_in_pmd3("DvtSecureSocketProxyService") or _find_class_in_pmd3("RemoteServer")
    LocationSimulation = _find_class_in_pmd3("LocationSimulation")
    DtSimulateLocation = _find_class_in_pmd3("DtSimulateLocation")

    with open(pairing_path, "rb") as f:
        pair_record = plistlib.load(f)

    last_err = None
    for ip in ("10.7.0.2", "10.7.0.1"):
        try:
            lockdown = create_using_tcp(hostname=ip, pair_record=pair_record)
            _active_lockdown = lockdown

            if DvtSecureSocketProxyService is not None and LocationSimulation is not None:
                try:
                    dvt = DvtSecureSocketProxyService(lockdown=lockdown)
                    if hasattr(dvt, "perform_handshake"):
                        dvt.perform_handshake()
                    loc_sim = LocationSimulation(dvt)
                    _active_dvt = dvt
                    _active_loc_sim = loc_sim
                    return
                except Exception as dvt_err:
                    last_err = f"{ip} DVT: {dvt_err}"

            if DtSimulateLocation is not None:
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