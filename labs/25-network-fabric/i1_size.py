"""I1: size a leaf-spine (Clos) fabric. Arithmetic only; every figure it prints is computed, not measured.

  python i1_size.py
Prints, for a few common designs: oversubscription at the leaf, the number of spines, the largest fabric the spine
radix allows (three-stage), the capacity lost when one spine fails, and a five-stage (super-spine) extension.
"""


def three_stage(name, down_ports, down_gbps, up_ports, up_gbps, spine_ports):
    down = down_ports * down_gbps
    up = up_ports * up_gbps
    spines = up_ports                     # one uplink from every leaf to every spine
    leaves = spine_ports                  # each spine port connects one leaf
    servers = leaves * down_ports
    return {'design': name, 'leaf down Gb/s': down, 'leaf up Gb/s': up, 'oversubscription': down / up,
            'spines': spines, 'max leaves': leaves, 'max server ports': servers,
            'capacity left after 1 spine fails': 1 - 1 / spines,
            'all leaf uplinks Tb/s': leaves * up / 1000}


def five_stage(pod, pods_per_superspine_port, superspine_ports, spine_up_ports):
    """Pods of three-stage fabrics joined by super-spines. Each spine splits its ports half down, half up."""
    leaves_per_pod = pod['max leaves'] // 2          # half of each spine's ports now face leaves
    servers_per_pod = leaves_per_pod * (pod['max server ports'] // pod['max leaves'])
    pods = superspine_ports // pods_per_superspine_port
    return {'leaves per pod': leaves_per_pod, 'servers per pod': servers_per_pod, 'pods': pods,
            'max server ports': pods * servers_per_pod}


designs = [
    three_stage('48x25G down, 8x100G up, 64-port spines', 48, 25, 8, 100, 64),
    three_stage('48x25G down, 6x100G up, 64-port spines', 48, 25, 6, 100, 64),
    three_stage('32x100G down, 8x400G up, 64-port spines', 32, 100, 8, 400, 64),
    three_stage('32x400G down, 32x400G up (AI fabric, 1:1)', 32, 400, 32, 400, 64),
    three_stage('lab: 1 host x 300M down, 2x100M up', 1, 0.3, 2, 0.1, 4),
]
for d in designs:
    print(d['design'])
    for k, v in d.items():
        if k != 'design':
            print('  %-36s %s' % (k, ('%.3g' % v) if isinstance(v, float) else v))
print('five-stage from the first design (32 of 64 spine ports down, 32 up; 64-port super-spines, one port per pod):')
for k, v in five_stage(designs[0], 1, 64, 32).items():
    print('  %-36s %s' % (k, v))
