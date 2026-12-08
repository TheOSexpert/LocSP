import asyncio
import importlib
import importlib.abc
import importlib.machinery
import inspect
import os
import platform
import plistlib
import re
import socket
import struct
import sys
import sysconfig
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
_active_tunnel_cm = None
_active_tunnel = None
_active_rsd = None
_active_dvt_cm = None
_active_dvt = None
_active_loc_sim = None


def _run(val):
    global _loop
    if inspect.isawaitable(val):
        if _loop is None or _loop.is_closed():
            _loop = asyncio.new_event_loop()
            asyncio.set_event_loop(_loop)
        return _loop.run_until_complete(val)
    return val


def _close_all():
    global _active_lockdown, _active_tunnel_cm, _active_tunnel, _active_rsd, _active_dvt_cm, _active_dvt, _active_loc_sim
    for obj in (_active_loc_sim, _active_dvt_cm, _active_dvt, _active_rsd, _active_tunnel_cm, _active_tunnel, _active_lockdown):
        if obj is not None:
            try:
                if hasattr(obj, "__aexit__"):
                    _run(obj.__aexit__(None, None, None))
                elif hasattr(obj, "close"):
                    _run(obj.close())
            except Exception:
                pass
    _active_loc_sim = None
    _active_dvt = None
    _active_dvt_cm = None
    _active_rsd = None
    _active_tunnel = None
    _active_tunnel_cm = None
    _active_lockdown = None


def _get_local_wifi_ip():
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
        s.close()
        return ip
    except Exception:
        return None


def _trigger_local_network_prompt():
    """Forza la comparsa del popup iOS 'Rete locale' inviando un pacchetto UDP multicast mDNS."""
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.settimeout(0.5)
        s.sendto(b"\x00", ("224.0.0.251", 5353))
        s.close()
    except Exception:
        pass


def _probe_query_type(ip: str, port: int = 62078) -> tuple:
    try:
        with socket.create_connection((ip, port), timeout=2.5) as s:
            payload = plistlib.dumps({"Request": "QueryType"})
            s.sendall(struct.pack(">I", len(payload)) + payload)
            hdr = s.recv(4)
            if len(hdr) < 4:
                return False, "EOF"
            length = struct.unpack(">I", hdr)[0]
            data = b""
            while len(data) < length:
                chunk = s.recv(length - len(data))
                if not chunk:
                    break
                data += chunk
            resp = plistlib.loads(data)
            return True, resp.get("Type", "OK")
    except Exception as e:
        return False, f"{type(e).__name__}: {e}"


def _locate_and_import_class(class_names: tuple):
    """Trova la definizione top-level reale di una classe in pymobiledevice3 e verifica hasattr."""
    import pymobiledevice3
    pkg_root = os.path.dirname(pymobiledevice3.__file__)
    patterns = [(cname, re.compile(rf"^class\s+{re.escape(cname)}\b", re.MULTILINE)) for cname in class_names]
    last_import_err = None

    for root, _, files in os.walk(pkg_root):
        for fname in files:
            if not fname.endswith(".py"):
                continue
            fpath = os.path.join(root, fname)
            try:
                with open(fpath, "r", encoding="utf-8", errors="ignore") as f:
                    src = f.read()
            except Exception:
                continue

            for cname, pat in patterns:
                if pat.search(src):
                    rel = os.path.relpath(fpath, pkg_root)
                    mod_part = rel[:-3].replace(os.sep, ".")
                    if mod_part.endswith(".__init__"):
                        mod_part = mod_part[:-9]
                    mod_name = f"pymobiledevice3.{mod_part}"
                    try:
                        mod = importlib.import_module(mod_name)
                        if hasattr(mod, cname):
                            return getattr(mod, cname)
                    except Exception as e:
                        last_import_err = f"{mod_name}.{cname}: {type(e).__name__}: {e}"

    if last_import_err:
        raise RuntimeError(f"Errore import {class_names}: {last_import_err}")
    raise RuntimeError(f"Classe reale non trovata per {class_names}")


def _start_rsd_over_core_device_proxy(lockdown):
    global _active_tunnel_cm, _active_tunnel, _active_rsd

    CoreDeviceProxy = _locate_and_import_class(("CoreDeviceProxy",))
    RSD = _locate_and_import_class(("RemoteServiceDiscoveryService",))

    if hasattr(CoreDeviceProxy, "create"):
        proxy = _run(CoreDeviceProxy.create(lockdown))
    else:
        proxy = CoreDeviceProxy(lockdown)
        if hasattr(proxy, "connect"):
            _run(proxy.connect())
    _active_tunnel = proxy

    if hasattr(proxy, "start_tcp_tunnel"):
        tunnel_cm = proxy.start_tcp_tunnel()
    elif hasattr(proxy, "create_tcp_tunnel"):
        tunnel_cm = proxy.create_tcp_tunnel()
    else:
        raise RuntimeError("CoreDeviceProxy non supporta start_tcp_tunnel")

    if inspect.isawaitable(tunnel_cm):
        tunnel_cm = _run(tunnel_cm)

    if hasattr(tunnel_cm, "__aenter__"):
        _active_tunnel_cm = tunnel_cm
        tunnel_res = _run(tunnel_cm.__aenter__())
    else:
        tunnel_res = tunnel_cm
    _active_tunnel = tunnel_res

    if isinstance(tunnel_res, tuple) and len(tunnel_res) >= 2:
        rsd_addr, rsd_port = tunnel_res[0], tunnel_res[1]
    else:
        rsd_addr = getattr(tunnel_res, "address", None) or getattr(tunnel_res, "host", None)
        rsd_port = getattr(tunnel_res, "port", None)

    if not rsd_addr or not rsd_port:
        raise RuntimeError(f"Indirizzo RSD non valido: {rsd_addr}:{rsd_port}")

    rsd = RSD((rsd_addr, int(rsd_port)))
    if hasattr(rsd, "__aenter__"):
        _run(rsd.__aenter__())
    elif hasattr(rsd, "connect"):
        _run(rsd.connect())
    _active_rsd = rsd
    return rsd


def _open_dvt_and_sim(DvtCls, LocationSimulation, service_provider):
    global _active_dvt_cm
    dvt_obj = DvtCls(service_provider)
    if hasattr(dvt_obj, "__aenter__"):
        _active_dvt_cm = dvt_obj
        dvt = _run(dvt_obj.__aenter__())
    else:
        dvt = dvt_obj
        if hasattr(dvt, "connect"):
            _run(dvt.connect())
        elif hasattr(dvt, "perform_handshake"):
            _run(dvt.perform_handshake())

    loc_sim = LocationSimulation(dvt)
    if hasattr(loc_sim, "__aenter__"):
        loc_sim = _run(loc_sim.__aenter__())
    return dvt, loc_sim


def _ensure_connected(pairing_path: str):
    global _active_lockdown, _active_dvt, _active_loc_sim

    if _active_loc_sim is not None:
        return

    from pymobiledevice3.lockdown import create_using_tcp

    DvtCls = _locate_and_import_class(("DvtProvider", "DtxServiceProvider", "DvtSecureSocketProxyService", "RemoteServer"))
    LocationSimulation = _locate_and_import_class(("LocationSimulation",))

    with open(pairing_path, "rb") as f:
        pair_record = plistlib.load(f)

    missing_keys = [k for k in ("HostID", "HostCertificate", "HostPrivateKey") if k not in pair_record]
    if missing_keys:
        raise RuntimeError(f"Pairing file incompleto: mancano {missing_keys}")

    candidate_ips = ["10.7.0.1", "10.7.0.2"]
    wifi_ip = _get_local_wifi_ip()
    if wifi_ip and wifi_ip not in candidate_ips:
        candidate_ips.append(wifi_ip)

    _trigger_local_network_prompt()

    probe_errors = []
    working_ip = None
    for ip in candidate_ips:
        ok, info = _probe_query_type(ip)
        if ok:
            working_ip = ip
            break
        probe_errors.append(f"{ip} ({info})")

    if working_ip is None:
        raise RuntimeError("Nessun lockdownd raggiungibile: " + " | ".join(probe_errors))

    try:
        lockdown = _run(create_using_tcp(
            hostname=working_ip,
            pair_record=pair_record,
            autopair=False,
        ))
        _active_lockdown = lockdown
    except Exception as e:
        raise RuntimeError(f"Lockdown {working_ip} fallito: {type(e).__name__}: {e}")

    errors = []

    # Percorso 1 (iOS 17+ / 27.1): CoreDeviceProxy -> RSD -> DVT -> LocationSimulation
    try:
        rsd = _start_rsd_over_core_device_proxy(lockdown)
        dvt, loc_sim = _open_dvt_and_sim(DvtCls, LocationSimulation, rsd)
        _active_dvt = dvt
        _active_loc_sim = loc_sim
        return
    except Exception as rsd_err:
        errors.append(f"RSD: {type(rsd_err).__name__}: {rsd_err}")

    # Percorso 2 (Fallback diretto su lockdown)
    try:
        dvt, loc_sim = _open_dvt_and_sim(DvtCls, LocationSimulation, lockdown)
        _active_dvt = dvt
        _active_loc_sim = loc_sim
        return
    except Exception as dvt_err:
        errors.append(f"DVT: {type(dvt_err).__name__}: {dvt_err}")

    _close_all()
    raise RuntimeError(" | ".join(errors))


def set_location(pairing_path: str, lat: float, lon: float) -> str:
    try:
        _ensure_connected(pairing_path)
        if _active_loc_sim is not None:
            if hasattr(_active_loc_sim, "set"):
                _run(_active_loc_sim.set(lat, lon))
            elif hasattr(_active_loc_sim, "simulate_location"):
                _run(_active_loc_sim.simulate_location(lat, lon))
            else:
                return "ERR: Metodo set/simulate_location non trovato"
            return "OK"
        return "ERR: Nessuna sessione GPS attiva"
    except Exception as e:
        _close_all()
        return f"ERR: {type(e).__name__}: {e}"


def clear_location() -> str:
    try:
        if _active_loc_sim is not None:
            if hasattr(_active_loc_sim, "clear"):
                _run(_active_loc_sim.clear())
            elif hasattr(_active_loc_sim, "stop"):
                _run(_active_loc_sim.stop())
        _close_all()
        return "OK"
    except Exception as e:
        _close_all()
        return f"ERR: {type(e).__name__}: {e}"