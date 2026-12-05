"""H5: share one GPU between processes and measure what that means, with the CUDA driver API through ctypes.

No CUDA toolkit is needed: the kernels are hand-written PTX, compiled by the driver at load time (H2), and
libcuda.so.1 is the driver library the container toolkit or the device plugin injects.

  python h5_share.py info
      Device name, SM count, total and free memory as this process sees them.
  python h5_share.py spin ITERS LAUNCHES [START_AT]
      Fill the GPU with a compute-bound kernel (a dependent chain of ITERS fused multiply-adds per thread, enough
      blocks for every SM) LAUNCHES times; report each launch's wall time. With START_AT (Unix time), wait until then
      after initialising, so several processes start together.
  python h5_share.py multi N ITERS LAUNCHES
      Start N spin processes at the same moment and report each one's launch times.
  python h5_share.py alloc MIB HOLD_S [START_AT]
      Allocate up to MIB MiB in 256 MiB pieces, report how much succeeded and the free memory seen before and after,
      write every byte once (cuMemsetD8) and report the rate, then hold the memory for HOLD_S seconds.
  python h5_share.py fault DELAY_S
      After DELAY_S seconds, launch a kernel that writes to address 0; report the error at synchronisation and what a
      later call returns.
Prints one JSON object.
"""
import ctypes, json, os, subprocess, sys, time
from ctypes import byref, c_char_p, c_int, c_size_t, c_uint, c_uint64, c_void_p

PTX = b'''.version 8.0
.target sm_80
.address_size 64
.visible .entry spin(.param .u64 out, .param .u32 iters)
{
    .reg .pred %p<2>;
    .reg .f32 %f<3>;
    .reg .b32 %r<6>;
    .reg .b64 %rd<4>;
    ld.param.u64 %rd1, [out];
    ld.param.u32 %r1, [iters];
    cvta.to.global.u64 %rd1, %rd1;
    mov.u32 %r2, %ctaid.x;
    mov.u32 %r3, %ntid.x;
    mov.u32 %r4, %tid.x;
    mad.lo.s32 %r2, %r2, %r3, %r4;
    cvt.rn.f32.u32 %f1, %r2;
    mov.f32 %f2, 0f3F7FFFFF;
    mov.u32 %r5, 0;
LOOP:
    fma.rn.f32 %f1, %f1, %f2, 0f3C23D70A;
    add.u32 %r5, %r5, 1;
    setp.lt.u32 %p1, %r5, %r1;
    @%p1 bra LOOP;
    mul.wide.u32 %rd2, %r2, 4;
    add.u64 %rd3, %rd1, %rd2;
    st.global.f32 [%rd3], %f1;
    ret;
}
.visible .entry fault()
{
    .reg .b64 %rd<2>;
    .reg .f32 %f<2>;
    mov.u64 %rd1, 0;
    mov.f32 %f1, 0f3F800000;
    st.global.f32 [%rd1], %f1;
    ret;
}
\0'''

BLOCK = 256


class Cuda:
    def __init__(self):
        self.cu = ctypes.CDLL('libcuda.so.1')
        self.check(self.cu.cuInit(0), 'cuInit')
        self.dev, self.ctx = c_int(), c_void_p()
        self.check(self.cu.cuDeviceGet(byref(self.dev), 0), 'cuDeviceGet')
        self.check(self.cu.cuDevicePrimaryCtxRetain(byref(self.ctx), self.dev), 'ctx')
        self.check(self.cu.cuCtxSetCurrent(self.ctx), 'cuCtxSetCurrent')

    def name(self, rc):
        s = c_char_p()
        self.cu.cuGetErrorName(rc, byref(s))
        return s.value.decode() if s.value else str(rc)

    def check(self, rc, what):
        if rc != 0:
            raise RuntimeError('%s: %s' % (what, self.name(rc)))

    def attr(self, a):
        v = c_int()
        self.cu.cuDeviceGetAttribute(byref(v), a, self.dev)
        return v.value

    def meminfo(self):
        free, total = c_size_t(), c_size_t()
        self.cu.cuMemGetInfo_v2(byref(free), byref(total))
        return free.value >> 20, total.value >> 20

    def module(self):
        mod = c_void_p()
        self.check(self.cu.cuModuleLoadData(byref(mod), PTX), 'cuModuleLoadData')
        return mod

    def function(self, mod, name):
        f = c_void_p()
        self.check(self.cu.cuModuleGetFunction(byref(f), mod, name), 'cuModuleGetFunction')
        return f

    def launch(self, f, grid, args):
        params = (c_void_p * len(args))(*[ctypes.cast(byref(a), c_void_p) for a in args])
        rc = self.cu.cuLaunchKernel(f, grid, 1, 1, BLOCK, 1, 1, 0, None, params, None)
        if rc:
            return rc
        return self.cu.cuCtxSynchronize()


def info():
    c = Cuda()
    nm = ctypes.create_string_buffer(128)
    c.cu.cuDeviceGetName(nm, 128, c.dev)
    free, total = c.meminfo()
    return {'device': nm.value.decode(), 'sms': c.attr(16), 'total_mib': total, 'free_mib': free, 'pid': os.getpid()}


def wait_until(start_at):
    if start_at:
        time.sleep(max(0.0, start_at - time.time()))


def spin(iters, launches, start_at=None):
    c = Cuda()
    f = c.function(c.module(), b'spin')
    sms = c.attr(16)
    grid = sms * 8                      # 8 blocks of 256 threads per SM: every SM busy
    out = c_uint64()
    c.check(c.cu.cuMemAlloc_v2(byref(out), c_size_t(grid * BLOCK * 4)), 'cuMemAlloc')
    it = c_uint(iters)
    c.check(c.launch(f, grid, [out, c_uint(1000)]), 'warm-up')
    wait_until(start_at)
    t0 = time.time()
    times = []
    for _ in range(launches):
        s = time.perf_counter()
        c.check(c.launch(f, grid, [out, it]), 'spin')
        times.append(round((time.perf_counter() - s) * 1000, 1))
    return {'pid': os.getpid(), 'grid': grid, 'block': BLOCK, 'iters': iters, 'start': round(t0, 3),
            'end': round(time.time(), 3), 'launch_ms': times}


def multi(n, iters, launches):
    start_at = time.time() + 4
    procs = [subprocess.Popen([sys.executable, __file__, 'spin', str(iters), str(launches), str(start_at)],
                              stdout=subprocess.PIPE, text=True) for _ in range(n)]
    res = [json.loads(p.communicate()[0]) for p in procs]
    return {'n': n, 'procs': res}


def alloc(mib, hold, start_at=None):
    c = Cuda()
    wait_until(start_at)
    free0, total = c.meminfo()
    got, err, ptrs = 0, None, []
    while got < mib:
        p = c_uint64()
        rc = c.cu.cuMemAlloc_v2(byref(p), c_size_t(256 << 20))
        if rc:
            err = c.name(rc)
            break
        ptrs.append(p)
        got += 256
    free1, _ = c.meminfo()
    t = time.perf_counter()
    for p in ptrs:
        c.cu.cuMemsetD8_v2(p, ctypes.c_ubyte(1), c_size_t(256 << 20))
    c.check(c.cu.cuCtxSynchronize(), 'memset')
    secs = time.perf_counter() - t
    out = {'pid': os.getpid(), 'asked_mib': mib, 'got_mib': got, 'error': err, 'total_mib': total,
           'free_before_mib': free0, 'free_after_mib': free1, 'memset_s': round(secs, 3),
           'memset_gb_s': round(len(ptrs) * 256 * 2**20 / secs / 1e9, 1) if ptrs else None}
    print(json.dumps(out), flush=True)
    time.sleep(hold)
    return None


def fault(delay):
    c = Cuda()
    f = c.function(c.module(), b'fault')
    time.sleep(delay)
    t = time.time()
    rc = c.launch(f, 1, [])
    p = c_uint64()
    later = c.cu.cuMemAlloc_v2(byref(p), c_size_t(1 << 20))
    return {'pid': os.getpid(), 'at': round(t, 3), 'fault_sync': c.name(rc), 'later_alloc': c.name(later)}


if __name__ == '__main__':
    a = sys.argv[1:]
    if a[0] == 'info':
        r = info()
    elif a[0] == 'spin':
        r = spin(int(a[1]), int(a[2]), float(a[3]) if len(a) > 3 else None)
    elif a[0] == 'multi':
        r = multi(int(a[1]), int(a[2]), int(a[3]))
    elif a[0] == 'alloc':
        r = alloc(int(a[1]), float(a[2]), float(a[3]) if len(a) > 3 else None)
    else:
        r = fault(float(a[1]))
    if r is not None:
        print(json.dumps(r), flush=True)
