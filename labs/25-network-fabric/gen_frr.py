"""Generate FRR configurations for a small leaf-spine fabric (standard library only).

  python gen_frr.py OUT_DIR SPINES LEAVES [bgp|ospf] [bfd]
Addressing (also used by fabric.sh):
  leaf L <-> spine S link   10.255.<L><S>.0/29   leaf .2, spine .3 (Docker takes .1 for its bridge)
  leaf L host LAN           172.16.<L>.0/24      leaf .2, hosts .10 and up
  loopbacks                 leaf 10.0.0.<L>/32, spine 10.0.1.<S>/32
BGP follows RFC 7938: spines share AS 65000, each leaf has its own AS (65000 + L), eBGP on every link,
multipath across spines. OSPF puts every link and LAN in area 0 (broadcast network type: the interface names are
only known once Docker has attached the networks).
"""
import os, sys

out, spines, leaves = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
proto = sys.argv[4] if len(sys.argv) > 4 else 'bgp'
bfd = len(sys.argv) > 5 and sys.argv[5] == 'bfd'

DAEMONS = """zebra=yes
bgpd={bgp}
ospfd={ospf}
bfdd={bfd}
vtysh_enable=yes
zebra_options="  -A 127.0.0.1 -s 90000000"
bgpd_options="   -A 127.0.0.1"
ospfd_options="  -A 127.0.0.1"
bfdd_options="   -A 127.0.0.1"
"""


def write(node, conf):
    d = os.path.join(out, node)
    os.makedirs(d, exist_ok=True)
    open(os.path.join(d, 'frr.conf'), 'w', newline='\n').write(conf)
    open(os.path.join(d, 'daemons'), 'w', newline='\n').write(DAEMONS.format(
        bgp='yes' if proto == 'bgp' else 'no', ospf='yes' if proto == 'ospf' else 'no', bfd='yes' if bfd else 'no'))
    open(os.path.join(d, 'vtysh.conf'), 'w', newline='\n').write('service integrated-vtysh-config\n')


def links_of(node):
    """(local ip, peer ip, peer AS, peer name) for every fabric link of node."""
    res = []
    kind, n = node[:-1], int(node[-1])
    for l in range(1, leaves + 1):
        for s in range(1, spines + 1):
            net = '10.255.%d%d' % (l, s)
            if kind == 'leaf' and l == n:
                res.append((net + '.2', net + '.3', 65000, 'spine%d' % s))
            if kind == 'spine' and s == n:
                res.append((net + '.3', net + '.2', 65000 + l, 'leaf%d' % l))
    return res


for kind, count in (('leaf', leaves), ('spine', spines)):
    for n in range(1, count + 1):
        node = '%s%d' % (kind, n)
        lo = '10.0.0.%d' % n if kind == 'leaf' else '10.0.1.%d' % n
        c = ['frr defaults datacenter', 'hostname ' + node, 'log stdout informational', '!',
             'interface lo', ' ip address %s/32' % lo, '!']
        if proto == 'bgp':
            asn = 65000 + n if kind == 'leaf' else 65000
            c += ['router bgp %d' % asn, ' bgp router-id ' + lo, ' bgp bestpath as-path multipath-relax',
                  ' no bgp ebgp-requires-policy', ' neighbor FABRIC peer-group']
            if bfd:
                c.append(' neighbor FABRIC bfd')
            for local, peer, pas, name in links_of(node):
                c += [' neighbor %s remote-as %d' % (peer, pas), ' neighbor %s peer-group FABRIC' % peer,
                      ' neighbor %s description %s' % (peer, name)]
            c += [' address-family ipv4 unicast', '  network %s/32' % lo]
            if kind == 'leaf':
                c.append('  network 172.16.%d.0/24' % n)
            c += ['  maximum-paths 64', ' exit-address-family', '!']
        else:
            c += ['router ospf', ' ospf router-id ' + lo, ' maximum-paths 64', ' network %s/32 area 0' % lo]
            for local, peer, pas, name in links_of(node):
                c.append(' network %s.0/29 area 0' % local.rsplit('.', 1)[0])
            if kind == 'leaf':
                c.append(' network 172.16.%d.0/24 area 0' % n)
            c.append('!')
        write(node, '\n'.join(c) + '\n')
print('generated %d spines, %d leaves (%s%s) in %s' % (spines, leaves, proto, ', bfd' if bfd else '', out))
