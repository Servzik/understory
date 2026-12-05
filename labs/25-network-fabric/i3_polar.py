"""I3: ECMP hash polarisation in a two-stage fabric. A simulation; every figure it prints is computed, not measured.

  python i3_polar.py
10,000 random flows (5-tuples) leave a leaf over 4 uplinks to 4 spines; each spine then picks one of 4 uplinks to a
super-spine layer, so 16 spine uplinks could carry them. Each device hashes the 5-tuple and takes the result mod 4.
  same CRC everywhere     every device uses the same function: a spine only receives flows whose hash is k mod 4, so
                          it sends them all up one link (polarisation)
  CRC with device seed    each device appends its own seed to the hashed bytes. CRC is linear, so a fixed seed only
                          XORs the result with a constant: the buckets are permuted, the correlation stays
  keyed hash per device   each device uses a keyed non-linear hash (BLAKE2b with its seed as the key)
Prints how many of the 16 spine uplinks carry traffic and the busiest one's share (ideal 6.25%).
"""
import hashlib, random, struct, zlib

random.seed(7)
flows = [struct.pack('>IIHHB', random.getrandbits(32), random.getrandbits(32), random.randrange(1024, 65536), 443, 6)
         for _ in range(10000)]
HASHES = {
    'same CRC everywhere': lambda f, dev: zlib.crc32(f),
    'CRC with device seed': lambda f, dev: zlib.crc32(f + struct.pack('>I', 1000003 * dev + 17)),
    'keyed hash per device': lambda f, dev: int.from_bytes(hashlib.blake2b(f, key=b'dev%d' % dev, digest_size=4).digest(), 'big'),
}
for name, h in HASHES.items():
    load = {}
    for f in flows:
        spine = h(f, 0) % 4                 # the leaf is device 0
        up = h(f, 1 + spine) % 4            # spines are devices 1 to 4
        load[(spine, up)] = load.get((spine, up), 0) + 1
    print('%-22s spine uplinks used: %2d of 16; busiest %.1f%% (ideal 6.25%%)' % (name, len(load), 100 * max(load.values()) / len(flows)))
