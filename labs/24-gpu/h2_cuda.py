"""H2: talk to the CUDA runtime and driver directly with ctypes, no CUDA toolkit needed.

  python h2_cuda.py runtime /path/to/libcudart.so.N
      Load one CUDA runtime library and ask it for the driver's and its own version, the device count, and a 1 MiB
      allocation. Shows which runtime versions this driver accepts.
  python h2_cuda.py ptx
      Load three hand-written PTX modules through the driver API (libcuda.so.1, injected by the container toolkit):
      one the driver can compile, one with a PTX ISA version newer than the driver knows, one for a newer GPU
      architecture than the device has. Shows the driver's own error names for a toolkit/driver mismatch.
Prints one JSON object.
"""
import ctypes, json, sys
from ctypes import byref, c_char_p, c_int, c_void_p, c_size_t


def runtime(path):
    rt = ctypes.CDLL(path)
    rt.cudaGetErrorName.restype = c_char_p
    name = lambda e: rt.cudaGetErrorName(e).decode()
    drv, run, n = c_int(), c_int(), c_int()
    out = {'library': path.rsplit('/', 1)[-1]}
    out['driver_version_rc'] = name(rt.cudaDriverGetVersion(byref(drv)))
    out['runtime_version_rc'] = name(rt.cudaRuntimeGetVersion(byref(run)))
    out['driver_version'], out['runtime_version'] = drv.value, run.value
    out['device_count_rc'] = name(rt.cudaGetDeviceCount(byref(n)))
    out['device_count'] = n.value
    p = c_void_p()
    out['malloc_1mib'] = name(rt.cudaMalloc(byref(p), c_size_t(1 << 20)))
    if out['malloc_1mib'] == 'cudaSuccess':
        rt.cudaFree(p)
    return out


KERNEL = '''.version {ver}
.target {target}
.address_size 64
.visible .entry noop()
{{
    ret;
}}
'''


def ptx():
    cu = ctypes.CDLL('libcuda.so.1')
    def name(rc):
        s = c_char_p()
        cu.cuGetErrorName(rc, byref(s))
        return s.value.decode() if s.value else str(rc)
    out = {'cuInit': name(cu.cuInit(0))}
    v, dev, ctx = c_int(), c_int(), c_void_p()
    cu.cuDriverGetVersion(byref(v)); out['driver_version'] = v.value
    cu.cuDeviceGet(byref(dev), 0)
    major, minor = c_int(), c_int()
    cu.cuDeviceGetAttribute(byref(major), 75, dev)   # CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MAJOR
    cu.cuDeviceGetAttribute(byref(minor), 76, dev)   # ..._MINOR
    out['device_capability'] = 'sm_%d%d' % (major.value, minor.value)
    out['retain_ctx'] = name(cu.cuDevicePrimaryCtxRetain(byref(ctx), dev))
    cu.cuCtxSetCurrent(ctx)
    cases = {'ptx_8.0_sm_80 (older ISA and architecture: JIT-compiled for this GPU)': ('8.0', 'sm_80'),
             'ptx_99.9_sm_80 (ISA newer than this driver knows)': ('99.9', 'sm_80'),
             'ptx_8.0_sm_90 (architecture newer than this GPU)': ('8.0', 'sm_90')}
    res = {}
    for label, (ver, target) in cases.items():
        mod = c_void_p()
        rc = cu.cuModuleLoadData(byref(mod), KERNEL.format(ver=ver, target=target).encode() + b'\0')
        res[label] = name(rc)
        if rc == 0:
            cu.cuModuleUnload(mod)
    out['module_load'] = res
    return out


if __name__ == '__main__':
    r = runtime(sys.argv[2]) if sys.argv[1] == 'runtime' else ptx()
    print(json.dumps(r))
