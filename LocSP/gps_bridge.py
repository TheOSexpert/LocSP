import asyncio
import importlib
import importlib.abc
import importlib.machinery
import inspect
import os
import pkgutil
import platform
import plistlib
import socket
import struct
import sys
import sysconfig
import traceback
import types

# 1. Pre-inizializza sysconfig PRIMA di cambiare sys.platform in 'darwin'
_orig_platform = sys.platform
_multiarch = getattr(sys.implementation, "_multiarch", "arm64-iphoneos")
_abiflags = getattr(sys, "abiflags", "")
_real_sysconfig_name = f"_sysconfigdata_{_abiflags}_{_orig_platform}_{_multiarch}"
_darwin_sysconfig_name = f"_sysconfigdata_{_abiflags}_darwin_{_multiarch}"

try:
    sysconfig.get_config_vars()
except Exception:
    pass

try:
    _real_sc_mod = importlib.import_module(_real_sysconfig_name)
    sys.modules[_darwin_sysconfig_name] = _real_sc_mod
except Exception:
    _fallback_sc = types.ModuleType(_darwin_sysconfig_name)
    _fallback_sc.build_time_vars = {}
    sys.modules[_darwin_sysconfig_name] = _fallback_sc

# 2. Maschera iOS come macOS ('darwin')
if sys.platform == "ios":
    sys.platform = "darwin"
platform.system = lambda: "Darwin"


class _DummyException(Exception):
    pass


def _make_dummy_module(name: str, attrs: dict = None) -> types.ModuleType:
    mod = types.ModuleType(name)
    mod.__path__ = []
    mod.__file__ = f"<ios-stub:{name}>"
    mod.__version__ = "1.0.0"
    if attrs:
        for k, v in attrs.items():
            setattr(mod, k, v)
    return mod


def _register_stub(name: str, attrs: dict = None):
    if name in sys.modules:
        return
    sys.modules[name] = _make_dummy_module(name, attrs)


# 3. Stub per moduli stdlib POSIX/macOS assenti su iOS
for _std_mod in (
    "_posixsubprocess",
    "_scproxy",
    "termios",
    "tty",
    "pty",
    "resource",
    "grp",
    "pwd",
    "readline",
    "_multiprocessing",
):
    if _std_mod not in sys.modules:
        try:
            __import__(_std_mod)
        except ImportError:
            attrs = {}
            if _std_mod == "_posixsubprocess":
                attrs["fork_exec"] = lambda *a, **kw: (_ for _ in ()).throw(OSError("fork_exec non supportato su iOS"))
            elif _std_mod == "_scproxy":
                attrs["_get_proxy_settings"] = lambda: {}
                attrs["_get_proxies"] = lambda: {}
            elif _std_mod == "termios":
                attrs["tcgetattr"] = lambda fd: [0, 0, 0, 0, 0, 0, []]
                attrs["tcsetattr"] = lambda *a, **kw: None
                attrs["TCSANOW"] = 0
                attrs["ECHO"] = 8
                attrs["ICANON"] = 2
            elif _std_mod == "pwd":
                attrs["getpwuid"] = lambda uid: ("mobile", "x", uid, uid, "", "/var/mobile", "/bin/sh")
                attrs["getpwnam"] = lambda name: ("mobile", "x", 501, 501, "", "/var/mobile", "/bin/sh")
            elif _std_mod == "grp":
                attrs["getgrgid"] = lambda gid: ("mobile", "x", gid, [])
                attrs["getgrnam"] = lambda name: ("mobile", "x", 501, [])
            _register_stub(_std_mod, attrs)

# 4. Stub per pacchetti C desktop rimossi dal bundle iOS
_register_stub("psutil", {
    "__version__": "5.9.8",
    "Process": lambda *a, **kw: None,
    "process_iter": lambda *a, **kw: [],
    "pid_exists": lambda *a, **kw: False,
    "net_if_addrs": lambda *a, **kw: {},
})
_register_stub("psutil._psutil_osx")
_register_stub("psutil._psutil_posix")
_register_stub("sslpsk_pmd3", {"__version__": "1.2.2", "wrap_socket": lambda *a, **kw: a[0] if a else None})
_register_stub("pylzss", {"__version__": "0.3.9", "decompress": lambda data, *a, **kw: data, "compress": lambda data, *a, **kw: data})
_register_stub("backports")
_register_stub("backports.zstd", {
    "__version__": "1.8.1",
    "ZstdError": _DummyException,
    "ZstdCompressor": object,
    "ZstdDecompressor": object,
    "compress": lambda data, *a, **kw: data,
    "decompress": lambda data, *a, **kw: data,
})
_register_stub("qh3", {"__version__": "1.9.4"})
_register_stub("qh3._hazmat", {"Error": _DummyException})
_register_stub("PIL", {"__version__": "10.4.0"})
_register_stub("PIL.Image", {"Image": object, "open": lambda *a, **kw: None})
_register_stub("Crypto", {"__version__": "3.20.0"})
_register_stub("Crypto.Cipher")
_register_stub("Crypto.Hash")
_register_stub("Crypto.Util")
_register_stub("pydantic_core", {"__version__": "2.20.0", "SchemaValidator": object, "ValidationError": _DummyException})
_register_stub("chardet", {
    "__version__": "5.2.0",
    "VERSION": "5.2.0",
    "detect": lambda b: {"encoding": "utf-8", "confidence": 1.0},
})
_register_stub("wcwidth", {"__version__": "0.2.13", "wcwidth": lambda c: 1, "wcswidth": lambda s: len(s)})


class _IOSOptionalCExtFallback(importlib.abc.MetaPathFinder, importlib.abc.Loader):
    _BLOCKED_PREFIXES = (
        "PIL.",
        "Crypto.",
        "qh3.",
        "pylzss.",
        "psutil.",
        "pydantic_core.",
        "chardet.",
        "sslpsk_pmd3.",
    )

    def find_spec(self, fullname, path, target=None):
        if fullname.endswith(".__version__"):
            return None
        if fullname.startswith(self._BLOCKED_PREFIXES):
            return importlib.machinery.ModuleSpec(fullname, self)
        return None

    def create_module(self, spec):
        return _make_dummy_module(spec.name, {"Error": _DummyException})

    def exec_module(self, module):
        pass


if not any(isinstance(f, _IOSOptionalCExtFallback) for f in sys.meta_path):
    sys.meta_path.append(_IOSOptionalCExtFallback())


_loop = None
_active_lockdown = None
_active_dvt = None
_active_loc_sim = None
_active_legacy_sim = None


def _run(val):
    global _loop
    if inspect.isawaitable(val):
        if _loop is None or _loop.is_closed():
            _loop = asyncio.new_event_loop()
            asyncio.set_event_loop(_loop)
        return _loop.run_until_complete(val)
    return val


def _close_all():
    global _active_lockdown, _active_dvt, _active_loc_sim, _active_legacy_sim
    for obj in (_active_loc_sim, _active_dvt, _active_legacy_sim, _active_lockdown):
        if obj is not None:
            try:
                if hasattr(obj, "close"):
                    _run(obj.close())
            except Exception:
                pass
    _active_loc_sim = None
    _active_dvt = None
    _active_legacy_sim = None
    _active_lockdown = None


def _probe_query_type(ip: str, port: int = 62078) -> str:
    """Test rapido diretto su lockdownd per distinguere blocco VPN da errore pairing/TLS."""
    try:
        with socket.create_connection((ip, port), timeout=3.0) as s:
            payload = plistlib.dumps({"Request": "QueryType"})
            s.sendall(struct.pack(">I", len(payload)) + payload)
            hdr = s.recv(4)
            if len(hdr) < 4:
                return f"EOF su QueryType (ricevuti {len(hdr)} byte)"
            length = struct.unpack(">I", hdr)[0]
            data = b""
            while len(data) < length:
                chunk = s.recv(length - len(data))
                if not chunk:
                    break
                data += chunk
            resp = plistlib.loads(data)
            return f"QueryType OK ({resp.get('Type', resp)})"
    except Exception as e:
        return f"QueryType ERR ({type(e).__name__}: {e})"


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

    missing_keys = [k for k in ("HostID", "HostCertificate", "HostPrivateKey") if k not in pair_record]
    if missing_keys:
        raise RuntimeError(f"Pairing file incompleto, chiavi mancanti: {missing_keys}")

    ip = "10.7.0.2"
    try:
        lockdown = _run(create_using_tcp(
            hostname=ip,
            pair_record=pair_record,
            autopair=False,
        ))
        _active_lockdown = lockdown
    except Exception as e:
        frames = traceback.extract_tb(e.__traceback__)
        chain = " -> ".join(f"{os.path.basename(f.filename)}:{f.name}" for f in frames[-4:])
        probe = _probe_query_type(ip)
        raise RuntimeError(f"Lockdown {ip}: {type(e).__name__} | {chain} | {probe}")

    errors = []
    if DvtSecureSocketProxyService is not None and LocationSimulation is not None:
        try:
            dvt = DvtSecureSocketProxyService(lockdown=lockdown)
            if hasattr(dvt, "__aenter__"):
                _run(dvt.__aenter__())
            elif hasattr(dvt, "perform_handshake"):
                _run(dvt.perform_handshake())
            loc_sim = LocationSimulation(dvt)
            _active_dvt = dvt
            _active_loc_sim = loc_sim
            return
        except Exception as dvt_err:
            errors.append(f"DVT: {type(dvt_err).__name__}: {dvt_err}")

    if DtSimulateLocation is not None:
        try:
            leg = DtSimulateLocation(lockdown=lockdown)
            _active_legacy_sim = leg
            return
        except Exception as leg_err:
            errors.append(f"Legacy: {type(leg_err).__name__}: {leg_err}")

    _close_all()
    raise RuntimeError(" | ".join(errors) if errors else "Nessun servizio GPS avviato")


def _format_error(e: Exception) -> str:
    return f"ERR: {type(e).__name__}: {e}"


def set_location(pairing_path: str, lat: float, lon: float) -> str:
    try:
        _ensure_connected(pairing_path)
        if _active_loc_sim is not None:
            _run(_active_loc_sim.set(lat, lon))
            return "OK"
        if _active_legacy_sim is not None:
            _run(_active_legacy_sim.set(lat, lon))
            return "OK"
        return "ERR: Nessuna sessione attiva"
    except Exception as e:
        _close_all()
        return _format_error(e)


def clear_location() -> str:
    try:
        if _active_loc_sim is not None:
            _run(_active_loc_sim.clear())
        if _active_legacy_sim is not None:
            _run(_active_legacy_sim.clear())
        _close_all()
        return "OK"
    except Exception as e:
        _close_all()
        return _format_error(e)