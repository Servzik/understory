"""Back-of-the-envelope helper for Part K (Python standard library only). Every result is computed, not measured.
Units are decimal (1 KB = 1,000 bytes, 1 TB = 10^12 bytes), as in most published estimates.

  estimate.py rate DAILY_EVENTS [PEAK_FACTOR]
      average and peak events a second from a daily count (a day is 86,400 s)
  estimate.py storage RATE BYTES [DAYS] [COPIES]
      bytes a day and in total for RATE records a second of BYTES each, kept DAYS days, COPIES copies
  estimate.py servers PEAK_RATE CPU_SECONDS CORES [UTILISATION] [AZS]
      cores busy at peak, cores and servers at a target utilisation, and servers to lose one of AZS zones
  estimate.py inflight RATE LATENCY_SECONDS
      Little's law: requests in flight
  estimate.py bandwidth RATE BYTES
      bits a second on the wire for RATE messages of BYTES (payload only)
  estimate.py devices TOTAL PER_DEVICE
      how many devices (disks, machines) to cover a total, rounded up
  estimate.py headroom REGIONS ZONES
      capacity as a multiple of the load to survive losing one Region and one zone: R/(R-1) x Z/(Z-1)
  estimate.py serial_writes RTT_MS [LOCAL_MS]
      writes a second to one key when each waits a synchronous cross-Region round trip
"""
import json, math, sys

DAY = 86400


def rate(daily, peak=3.0):
    avg = daily / DAY
    return {"average_per_s": avg, "peak_per_s": avg * peak, "peak_factor": peak}


def storage(r, size, days=1, copies=1):
    per_day = r * DAY * size
    return {"bytes_per_day": per_day, "tb_per_day": per_day / 1e12, "total_bytes": per_day * days * copies,
            "total_tb": per_day * days * copies / 1e12}


def servers(peak, cpu_s, cores, util=0.6, azs=3):
    busy = peak * cpu_s
    need = busy / util
    n = math.ceil(need / cores)
    # static stability: the remaining azs - 1 zones carry the whole load (D10)
    zonal = math.ceil(need * azs / (azs - 1) / cores) if azs > 1 else n
    per_az = math.ceil(zonal / azs) if azs > 1 else n
    return {"cores_busy": busy, "cores_at_target": need, "servers": n, "servers_to_lose_one_az": per_az * azs,
            "per_az": per_az, "azs": azs, "utilisation_target": util}


def inflight(r, latency):
    return {"in_flight": r * latency}


def bandwidth(r, size):
    bps = r * size * 8
    return {"bits_per_s": bps, "gbit_per_s": bps / 1e9}


def devices(total, per):
    return {"exact": total / per, "devices": math.ceil(total / per)}


def headroom(regions, zones):
    # capacity to provision, as a multiple of the load, so that losing one Region and then one zone in each remaining
    # Region still leaves enough: R/(R-1) for the Regions (1 if there is only one), Z/(Z-1) for the zones (D10)
    r = regions / (regions - 1) if regions > 1 else 1.0
    z = zones / (zones - 1) if zones > 1 else 1.0
    return {"regions": regions, "zones": zones, "region_factor": r, "zone_factor": z, "total_factor": r * z}


def serial_writes(rtt_ms, local_ms=1.0):
    # one key updated by a synchronous cross-Region commit at a time: each write waits local work plus one round trip
    per = local_ms + rtt_ms
    return {"ms_per_write": per, "writes_per_s_per_key": 1000.0 / per}


if __name__ == "__main__":
    cmd, args = sys.argv[1], [float(a) for a in sys.argv[2:]]
    f = {"rate": rate, "storage": storage, "servers": servers, "inflight": inflight, "bandwidth": bandwidth,
         "devices": devices, "headroom": headroom, "serial_writes": serial_writes}[cmd]
    if cmd == "servers" and len(args) >= 5:
        args[4] = int(args[4])
    print(json.dumps(f(*args)))
